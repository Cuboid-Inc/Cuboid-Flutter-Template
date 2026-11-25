import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:cuboid/src/bootstrap/bootstrap.dart';
import 'package:cuboid/src/edit/generated_edits.dart';
import 'package:cuboid/src/generate/artifact_reconciler.dart';
import 'package:cuboid/src/generate/dart_ast.dart';
import 'package:cuboid/src/generate/managed_call.dart';
import 'package:cuboid/src/generate/type_sourcing.dart';
import 'package:cuboid/src/route/register_route.dart';

/// Reconciles `lib/app/app.router.dart` against the *current* constructor of
/// each registered View, so a hand-edited View constructor (a parameter
/// added, removed, or retyped since `cuboid create view`/`cuboid create
/// feature` ran) no longer leaves the project failing to compile.
///
/// This mirrors `builder_map_reconciler.dart`'s algorithm and safety rules
/// (structural discovery, CLI-managed-shape classification, the same
/// locator-or-runtime-args parameter sourcing, hand-customized entries
/// skipped and reported, two-phase staged writes), but `appRoutes` is keyed
/// by `Routes.<name>` (a route constant reference), not a bare `Type`
/// literal, and there is no showing-service bump: `onGenerateRoute` already
/// threads `RouteSettings` through to the builder unmodified, so the
/// runtime-args cast reads `ModalRoute.of(context)!.settings.arguments!`
/// directly with no infrastructure change needed first.
class ReconcileViewInput {
  const ReconcileViewInput({this.name, this.projectRoot, this.dryRun = false});

  /// When null, every registered route is reconciled.
  final String? name;
  final Directory? projectRoot;
  final bool dryRun;
}

class ViewReconcileOutcome {
  const ViewReconcileOutcome({
    required this.routeConstantName,
    required this.viewClassName,
    required this.oldText,
    required this.newText,
    this.skippedReason,
  });

  final String routeConstantName;
  final String viewClassName;
  final String oldText;
  final String newText;

  /// Non-null when this entry's registration call isn't one of the two
  /// CLI-managed shapes and was left completely untouched.
  final String? skippedReason;

  bool get isSkipped => skippedReason != null;

  bool get hasChanges =>
      !isSkipped &&
      _normalizeWhitespace(oldText) != _normalizeWhitespace(newText);
}

String _normalizeWhitespace(String text) =>
    text.replaceAll(RegExp(r'\s+'), '').replaceAll(RegExp(r',(?=[)\]}])'), '');

class ReconcileViewResult {
  const ReconcileViewResult({required this.outcomes, required this.dryRun});

  final List<ViewReconcileOutcome> outcomes;
  final bool dryRun;

  List<ViewReconcileOutcome> get changed =>
      outcomes.where((outcome) => outcome.hasChanges).toList();
  List<ViewReconcileOutcome> get unchanged => outcomes
      .where((outcome) => !outcome.isSkipped && !outcome.hasChanges)
      .toList();
  List<ViewReconcileOutcome> get skipped =>
      outcomes.where((outcome) => outcome.isSkipped).toList();
}

class ReconcileViewException implements Exception {
  const ReconcileViewException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ViewReconcilerService {
  Future<ReconcileViewResult> reconcile(ReconcileViewInput input) async {
    final projectRoot = (input.projectRoot ?? Directory.current).absolute;
    const routerPath = 'lib/app/app.router.dart';
    final routerFile = _file(projectRoot, routerPath);

    if (!routerFile.existsSync()) {
      if (input.name != null) {
        throw ReconcileViewException('View not found: ${input.name}');
      }
      return const ReconcileViewResult(outcomes: [], dryRun: false);
    }

    final packageName = _readPackageName(projectRoot);
    final originalContents = _readFile(routerFile, routerPath);
    final CompilationUnit unit;
    try {
      unit = parseDartSource(originalContents, path: routerFile.path);
    } on DartParseException catch (error) {
      throw ReconcileViewException(error.message);
    }

    final entries = _findRouteEntries(unit);
    if (entries.isEmpty && input.name != null) {
      throw ReconcileViewException('View not found: ${input.name}');
    }

    String? wantedRouteConstantName;
    if (input.name != null) {
      final viewName = _normalizeViewName(input.name!);
      wantedRouteConstantName = routeIdentityFor(viewName).routeConstantName;
    }

    final unitCache = <String, CompilationUnit>{routerFile.path: unit};
    final LocatorGraph locator;
    try {
      locator = LocatorGraph.load(projectRoot);
    } on DartParseException catch (error) {
      throw ReconcileViewException(error.message);
    }

    final outcomes = <ViewReconcileOutcome>[];
    final errors = <String>[];
    final replacements = <_Replacement>[];
    var matchedWantedEntry = false;

    for (final entry in entries) {
      if (wantedRouteConstantName != null &&
          entry.routeConstantName != wantedRouteConstantName) {
        continue;
      }
      matchedWantedEntry = true;

      final managed = classifyBuilderValue(entry.value);
      final oldText = entry.value.toSource();
      if (managed == null) {
        outcomes.add(
          ViewReconcileOutcome(
            routeConstantName: entry.routeConstantName,
            viewClassName: '(unknown)',
            oldText: oldText,
            newText: oldText,
            skippedReason:
                'Route Routes.${entry.routeConstantName} is not a '
                'CLI-managed shape; left untouched.',
          ),
        );
        continue;
      }

      final importPath = resolveClassImportPath(
        unit: unit,
        className: managed.className,
        projectRoot: projectRoot,
        packageName: packageName,
      );
      if (importPath == null || !File(importPath).existsSync()) {
        errors.add(
          'View source file not found for ${managed.className} '
          '(registered as Routes.${entry.routeConstantName}).',
        );
        continue;
      }

      final CompilationUnit viewUnit;
      try {
        viewUnit = unitCache.putIfAbsent(
          importPath,
          () => parseDartFile(importPath),
        );
      } on DartParseException catch (error) {
        errors.add(error.message);
        continue;
      }

      final signature = findConstructorSignature(
        viewUnit,
        className: managed.className,
        constructorName: managed.constructorName,
      );
      if (signature == null) {
        final ctorLabel = managed.constructorName == null
            ? '${managed.className}()'
            : '${managed.className}.${managed.constructorName}()';
        errors.add(
          'The route for Routes.${entry.routeConstantName} calls '
          '$ctorLabel, which no longer exists. Cannot reconcile '
          'automatically -- update $routerPath by hand.',
        );
        continue;
      }

      final plan = _planCall(
        viewClassName: managed.className,
        signature: signature,
        viewUnit: viewUnit,
        viewPath: importPath,
        projectRoot: projectRoot,
        packageName: packageName,
        locator: locator,
        unitCache: unitCache,
        entryLabel: 'Routes.${entry.routeConstantName}',
      );

      if (plan.errors.isNotEmpty) {
        errors.addAll(plan.errors);
        continue;
      }

      outcomes.add(
        ViewReconcileOutcome(
          routeConstantName: entry.routeConstantName,
          viewClassName: managed.className,
          oldText: oldText,
          newText: plan.text,
        ),
      );
      if (_normalizeWhitespace(plan.text) != _normalizeWhitespace(oldText)) {
        replacements.add(
          _Replacement(
            offset: entry.value.offset,
            length: entry.value.length,
            text: plan.text,
          ),
        );
      }
    }

    if (wantedRouteConstantName != null && !matchedWantedEntry) {
      throw ReconcileViewException('View not found: ${input.name}');
    }

    if (errors.isNotEmpty) {
      throw ReconcileViewException(errors.join('\n'));
    }

    if (replacements.isEmpty) {
      return ReconcileViewResult(outcomes: outcomes, dryRun: input.dryRun);
    }

    if (input.dryRun) {
      return ReconcileViewResult(outcomes: outcomes, dryRun: true);
    }

    var newContents = _applyReplacements(originalContents, replacements);
    newContents = _reconcileLocatorImport(
      contents: newContents,
      packageName: packageName,
    );

    final transaction = GenerateTransaction();
    if (newContents != originalContents) {
      transaction.stage(routerFile, newContents);
    }
    transaction.commit();

    if (newContents != originalContents) {
      _formatFile(routerFile);
    }

    return ReconcileViewResult(outcomes: outcomes, dryRun: false);
  }
}

// ---------------------------------------------------------------------------
// Discovery: finding `appRoutes` entries keyed by `Routes.<name>`.
// ---------------------------------------------------------------------------

class _RouteEntry {
  const _RouteEntry({required this.routeConstantName, required this.value});

  final String routeConstantName;
  final FunctionExpression value;
}

List<_RouteEntry> _findRouteEntries(CompilationUnit unit) {
  for (final declaration in unit.declarations) {
    if (declaration is! TopLevelVariableDeclaration) continue;
    for (final variable in declaration.variables.variables) {
      if (variable.name.lexeme != 'appRoutes') continue;
      final initializer = variable.initializer;
      if (initializer is! SetOrMapLiteral) continue;
      final entries = <_RouteEntry>[];
      for (final element in initializer.elements) {
        if (element is! MapLiteralEntry) continue;
        final key = element.key;
        final value = element.value;
        if (key is PrefixedIdentifier &&
            key.prefix.name == 'Routes' &&
            value is FunctionExpression) {
          entries.add(
            _RouteEntry(routeConstantName: key.identifier.name, value: value),
          );
        }
      }
      return entries;
    }
  }
  return const [];
}

// ---------------------------------------------------------------------------
// Planning: deciding how to source each required parameter.
// ---------------------------------------------------------------------------

class _CallPlan {
  const _CallPlan({required this.text, this.errors = const []});

  final String text;
  final List<String> errors;
}

_CallPlan _planCall({
  required String viewClassName,
  required CtorSignature signature,
  required CompilationUnit viewUnit,
  required String viewPath,
  required Directory projectRoot,
  required String packageName,
  required LocatorGraph locator,
  required Map<String, CompilationUnit> unitCache,
  required String entryLabel,
}) {
  final required = signature.params.where((param) => param.isRequired).toList();
  final errors = <String>[];
  final sourcing = <CtorParam, ParamSourcing>{};

  for (final param in required) {
    final outcome = resolveParamSourcing(
      param: param,
      paramUnit: viewUnit,
      paramUnitPath: viewPath,
      projectRoot: projectRoot,
      packageName: packageName,
      unitCache: unitCache,
      locator: locator,
      contextLabel: '$viewClassName (registered as $entryLabel)',
    );
    if (outcome.isError) {
      errors.add(outcome.error!);
      continue;
    }
    sourcing[param] = outcome.sourcing!;
  }

  if (errors.isNotEmpty) {
    return _CallPlan(text: '', errors: errors);
  }

  final contextParams = required
      .where((param) => !(sourcing[param]?.isLocator ?? true))
      .toList();
  final usesContext = contextParams.isNotEmpty;

  String renderArg(CtorParam param, {required bool viaArgsField}) {
    final source = sourcing[param]!;
    final prefix = param.isNamed ? '${param.name}: ' : '';
    if (source.locatorType != null) {
      return '$prefix${'locator<${source.locatorType}>()'}';
    }
    if (viaArgsField) {
      return '$prefix${'args.${param.name}'}';
    }
    return '$prefix${'ModalRoute.of(context)!.settings.arguments! as ${source.argsType}'}';
  }

  final positional = <String>[];
  final named = <String>[];
  final viaArgsField = contextParams.length >= 2;
  for (final param in required) {
    final text = renderArg(param, viaArgsField: viaArgsField);
    if (param.isNamed) {
      named.add(text);
    } else {
      positional.add(text);
    }
  }
  final allArgs = [...positional, ...named];

  final constructorSuffix = signature.constructorName == null
      ? ''
      : '.${signature.constructorName}';
  final constPrefix = allArgs.isEmpty && signature.isConst ? 'const ' : '';
  final call =
      '$constPrefix$viewClassName$constructorSuffix(${allArgs.join(', ')})';

  if (!usesContext) {
    return _CallPlan(text: '(_) => $call');
  }
  if (contextParams.length == 1) {
    return _CallPlan(text: '(context) => $call');
  }

  final recordFields = contextParams
      .map((param) => '${param.typeSource} ${param.name}')
      .join(', ');
  final text =
      '(context) {\n'
      '  final args = ModalRoute.of(context)!.settings.arguments! '
      'as ({$recordFields});\n'
      '  return $call;\n'
      '}';
  return _CallPlan(text: text);
}

// ---------------------------------------------------------------------------
// Apply: splicing edited call text back into app.router.dart.
// ---------------------------------------------------------------------------

class _Replacement {
  const _Replacement({
    required this.offset,
    required this.length,
    required this.text,
  });

  final int offset;
  final int length;
  final String text;
}

String _applyReplacements(String contents, List<_Replacement> replacements) {
  final sorted = [...replacements]
    ..sort((a, b) => b.offset.compareTo(a.offset));
  var result = contents;
  for (final replacement in sorted) {
    result = result.replaceRange(
      replacement.offset,
      replacement.offset + replacement.length,
      replacement.text,
    );
  }
  return result;
}

const _locatorImportLine = "import 'package:{{package}}/app/app.locator.dart';";
const _importProvenanceMarker = '// @cuboid-generate-import';

String _reconcileLocatorImport({
  required String contents,
  required String packageName,
}) {
  final bareImportLine = _locatorImportLine.replaceAll(
    '{{package}}',
    packageName,
  );
  final markedImportLine = '$bareImportLine $_importProvenanceMarker';
  final needsImport = contents.contains('locator<');
  final hasAnyImport = contents.contains(bareImportLine);

  if (needsImport && !hasAnyImport) {
    if (!contents.contains('// @cuboid-import')) {
      throw const ReconcileViewException(
        'Missing marker: // @cuboid-import in lib/app/app.router.dart',
      );
    }
    final lineEnding = contents.contains('\r\n') ? '\r\n' : '\n';
    return contents.replaceFirst(
      RegExp(r'^[ \t]*// @cuboid-import', multiLine: true),
      '$markedImportLine$lineEnding// @cuboid-import',
    );
  }
  if (!needsImport) {
    return removeExactLine(contents, markedImportLine) ?? contents;
  }
  return contents;
}

// ---------------------------------------------------------------------------
// Small shared helpers (file access, package name, formatting, naming).
// ---------------------------------------------------------------------------

File _file(Directory projectRoot, String relativePath) {
  return File(
    '${projectRoot.path}${Platform.pathSeparator}'
    '${relativePath.replaceAll('/', Platform.pathSeparator)}',
  );
}

String _readFile(File file, String label) {
  try {
    return file.readAsStringSync();
  } on FileSystemException catch (error) {
    throw ReconcileViewException('Unable to read $label: ${error.message}');
  }
}

void _formatFile(File file) {
  try {
    Process.runSync('dart', ['format', file.path]);
  } on ProcessException {
    // Best-effort formatting; never fail the reconciliation over it.
  }
}

String _readPackageName(Directory projectRoot) {
  final pubspecPath =
      '${projectRoot.path}${Platform.pathSeparator}pubspec.yaml';
  final file = File(pubspecPath);
  if (!file.existsSync()) {
    throw const ReconcileViewException('pubspec.yaml was not found.');
  }
  final contents = _readFile(file, 'pubspec.yaml');
  final match = RegExp(
    r'''^\s*name:\s*(?:"([A-Za-z_][A-Za-z0-9_]*)"|'([A-Za-z_][A-Za-z0-9_]*)'|([A-Za-z_][A-Za-z0-9_]*))\s*(?:#.*)?$''',
    multiLine: true,
  ).firstMatch(contents);
  if (match == null) {
    throw const ReconcileViewException(
      'pubspec.yaml must contain a valid Dart package name.',
    );
  }
  final packageName = match.group(1) ?? match.group(2) ?? match.group(3)!;
  if (dartKeywords.contains(packageName)) {
    throw const ReconcileViewException(
      'pubspec.yaml package name must not be a Dart keyword.',
    );
  }
  return packageName;
}

String _normalizeViewName(String input) {
  final value = input.trim();
  if (value.isEmpty) {
    throw const ReconcileViewException('View name must not be empty.');
  }
  if (!RegExp(
    r'^[A-Za-z][A-Za-z0-9]*([_-][A-Za-z][A-Za-z0-9]*)*$',
  ).hasMatch(value)) {
    throw const ReconcileViewException(
      'View name must use letters and numbers separated by _ or -.',
    );
  }
  return value.replaceAll('-', '_').toLowerCase();
}

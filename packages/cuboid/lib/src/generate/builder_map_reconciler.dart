/// Shared engine behind every `cuboid generate` reconciler that targets a
/// `Map<Type, WidgetBuilder>` registry -- today `app.bottomsheets.dart`
/// (`cuboidBottomSheetBuilders`) and `app.dialogs.dart`
/// (`cuboidDialogBuilders`). Both registries, and the one-time optional-args
/// bump their showing service needs, are structurally identical; only names
/// and a handful of literal strings differ, so that difference is captured
/// in [BuilderMapReconcilerConfig] rather than copy-pasting the whole
/// algorithm per artifact kind. `bottomsheet_reconciler.dart` and
/// `dialog_reconciler.dart` are thin, type-preserving wrappers around this
/// engine -- each keeps its own public exception/result types (tests and the
/// CLI already depend on those exact names), but delegates every actual
/// decision to [BuilderMapReconciler].
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:cuboid/src/bootstrap/bootstrap.dart';
import 'package:cuboid/src/edit/generated_edits.dart';
import 'package:cuboid/src/generate/artifact_reconciler.dart';
import 'package:cuboid/src/generate/dart_ast.dart';
import 'package:cuboid/src/generate/managed_call.dart';
import 'package:cuboid/src/generate/type_sourcing.dart';

/// Everything that differs between one `Map<Type, WidgetBuilder>` registry
/// reconciler and another.
class BuilderMapReconcilerConfig {
  const BuilderMapReconcilerConfig({
    required this.artifactLabel,
    required this.registryRelativePath,
    required this.mapVariableName,
    required this.modelSuffix,
    required this.serviceRelativePath,
    required this.serviceClassName,
    required this.showInvocation,
  });

  /// Lowercase, singular, for prose ("bottom sheet", "dialog").
  final String artifactLabel;

  /// e.g. `lib/app/app.bottomsheets.dart`.
  final String registryRelativePath;

  /// e.g. `cuboidBottomSheetBuilders`.
  final String mapVariableName;

  /// Appended to a Pascal-cased `--name` to compute the model class to look
  /// for, e.g. `SheetModel` -> `ItemDetailSheetModel`.
  final String modelSuffix;

  /// e.g. `lib/core/services/bottom_sheet_service.dart`.
  final String serviceRelativePath;

  /// e.g. `BottomSheetService`.
  final String serviceClassName;

  /// The Flutter function the service's `show` method calls, e.g.
  /// `showModalBottomSheet` or `showDialog`.
  final String showInvocation;

  String get artifactLabelCapitalized =>
      artifactLabel[0].toUpperCase() + artifactLabel.substring(1);
}

class BuilderMapEntryOutcome {
  const BuilderMapEntryOutcome({
    required this.modelClassName,
    required this.artifactClassName,
    required this.oldText,
    required this.newText,
    this.skippedReason,
  });

  final String modelClassName;
  final String artifactClassName;
  final String oldText;
  final String newText;

  /// Non-null when this entry's registration call isn't one of the two
  /// CLI-managed shapes and was left completely untouched.
  final String? skippedReason;

  bool get isSkipped => skippedReason != null;

  /// Whitespace-insensitive: the AST's own `.toSource()` (used for
  /// [oldText]) never matches `dart format`'s layout (used, after a write,
  /// for what the next run will see as [oldText]), so a byte-for-byte
  /// comparison would report a change forever even once nothing semantic is
  /// left to reconcile.
  bool get hasChanges =>
      !isSkipped &&
      _normalizeWhitespace(oldText) != _normalizeWhitespace(newText);
}

/// Strips whitespace and trailing commas before a closing delimiter -- both
/// are pure formatting, never semantic, and `.toSource()` never emits a
/// trailing comma that a hand-written canonical template or `dart format`'s
/// own multi-line style otherwise would.
String _normalizeWhitespace(String text) =>
    text.replaceAll(RegExp(r'\s+'), '').replaceAll(RegExp(r',(?=[)\]}])'), '');

class BuilderMapReconcileResult {
  const BuilderMapReconcileResult({
    required this.outcomes,
    required this.serviceBumped,
    required this.dryRun,
  });

  final List<BuilderMapEntryOutcome> outcomes;

  /// Whether the service's `show` method was (or, on a dry run, would be)
  /// rewritten to accept an optional `args` parameter.
  final bool serviceBumped;
  final bool dryRun;

  List<BuilderMapEntryOutcome> get changed =>
      outcomes.where((outcome) => outcome.hasChanges).toList();
  List<BuilderMapEntryOutcome> get unchanged => outcomes
      .where((outcome) => !outcome.isSkipped && !outcome.hasChanges)
      .toList();
  List<BuilderMapEntryOutcome> get skipped =>
      outcomes.where((outcome) => outcome.isSkipped).toList();
}

class BuilderMapReconcileException implements Exception {
  const BuilderMapReconcileException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Reconciles one `Map<Type, WidgetBuilder>` registry file (and, when
/// needed, its showing service's `show` signature) against the *current*
/// constructor of each registered class, so a hand-edited constructor (a
/// parameter added, removed, or retyped since `cuboid create` ran) no longer
/// leaves the project failing to compile.
///
/// This is detection-and-reconciliation, never code generation of the
/// artifact itself: only the one registration call per entry (and, once,
/// the shared service's `show` signature) is ever rewritten.
class BuilderMapReconciler {
  const BuilderMapReconciler(this.config);

  final BuilderMapReconcilerConfig config;

  Future<BuilderMapReconcileResult> reconcile({
    String? name,
    Directory? projectRoot,
    bool dryRun = false,
  }) async {
    final root = (projectRoot ?? Directory.current).absolute;
    final registryFile = _file(root, config.registryRelativePath);

    if (!registryFile.existsSync()) {
      if (name != null) {
        throw BuilderMapReconcileException(
          '${config.artifactLabelCapitalized} not found: $name',
        );
      }
      return const BuilderMapReconcileResult(
        outcomes: [],
        serviceBumped: false,
        dryRun: false,
      );
    }

    final packageName = _readPackageName(root);
    final originalContents = _readFile(
      registryFile,
      config.registryRelativePath,
    );
    final CompilationUnit unit;
    try {
      unit = parseDartSource(originalContents, path: registryFile.path);
    } on DartParseException catch (error) {
      throw BuilderMapReconcileException(error.message);
    }

    final entries = _findBuilderEntries(unit, config.mapVariableName);
    if (entries.isEmpty && name != null) {
      throw BuilderMapReconcileException(
        '${config.artifactLabelCapitalized} not found: $name',
      );
    }

    String? wantedModelClassName;
    if (name != null) {
      final words = _normalizeArtifactName(name, config).split('_');
      wantedModelClassName = '${_pascalCase(words)}${config.modelSuffix}';
    }

    final unitCache = <String, CompilationUnit>{registryFile.path: unit};
    final LocatorGraph locator;
    try {
      locator = LocatorGraph.load(root);
    } on DartParseException catch (error) {
      throw BuilderMapReconcileException(error.message);
    }

    final outcomes = <BuilderMapEntryOutcome>[];
    final errors = <String>[];
    final replacements = <_Replacement>[];
    var needsContextArgs = false;
    var matchedWantedEntry = false;

    for (final entry in entries) {
      if (wantedModelClassName != null &&
          entry.modelClassName != wantedModelClassName) {
        continue;
      }
      matchedWantedEntry = true;

      final managed = classifyBuilderValue(entry.value);
      final oldText = entry.value.toSource();
      if (managed == null) {
        outcomes.add(
          BuilderMapEntryOutcome(
            modelClassName: entry.modelClassName,
            artifactClassName: '(unknown)',
            oldText: oldText,
            newText: oldText,
            skippedReason:
                'Registration for ${entry.modelClassName} is not a '
                'CLI-managed shape; left untouched.',
          ),
        );
        continue;
      }

      final importPath = resolveClassImportPath(
        unit: unit,
        className: managed.className,
        projectRoot: root,
        packageName: packageName,
      );
      if (importPath == null || !File(importPath).existsSync()) {
        errors.add(
          '${config.artifactLabelCapitalized} source file not found for '
          '${managed.className} (registered as ${entry.modelClassName}).',
        );
        continue;
      }

      final CompilationUnit artifactUnit;
      try {
        artifactUnit = unitCache.putIfAbsent(
          importPath,
          () => parseDartFile(importPath),
        );
      } on DartParseException catch (error) {
        errors.add(error.message);
        continue;
      }

      final signature = findConstructorSignature(
        artifactUnit,
        className: managed.className,
        constructorName: managed.constructorName,
      );
      if (signature == null) {
        final ctorLabel = managed.constructorName == null
            ? '${managed.className}()'
            : '${managed.className}.${managed.constructorName}()';
        errors.add(
          'The registration for ${entry.modelClassName} calls $ctorLabel, '
          'which no longer exists. Cannot reconcile automatically -- '
          'update ${config.registryRelativePath} by hand.',
        );
        continue;
      }

      final plan = _planCall(
        config: config,
        artifactClassName: managed.className,
        signature: signature,
        artifactUnit: artifactUnit,
        artifactPath: importPath,
        projectRoot: root,
        packageName: packageName,
        locator: locator,
        unitCache: unitCache,
        entryLabel: entry.modelClassName,
      );

      if (plan.errors.isNotEmpty) {
        errors.addAll(plan.errors);
        continue;
      }

      if (plan.usesContextArgs) {
        needsContextArgs = true;
      }

      outcomes.add(
        BuilderMapEntryOutcome(
          modelClassName: entry.modelClassName,
          artifactClassName: managed.className,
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

    if (wantedModelClassName != null && !matchedWantedEntry) {
      throw BuilderMapReconcileException(
        '${config.artifactLabelCapitalized} not found: $name',
      );
    }

    if (errors.isNotEmpty) {
      throw BuilderMapReconcileException(errors.join('\n'));
    }

    final serviceFile = _file(root, config.serviceRelativePath);
    final serviceShape = needsContextArgs
        ? _classifyServiceShowShape(serviceFile, config)
        : _ServiceShowShape.other;
    final serviceBumpNeeded =
        needsContextArgs && serviceShape != _ServiceShowShape.bumped;
    if (serviceBumpNeeded && !serviceFile.existsSync()) {
      throw BuilderMapReconcileException(
        '${config.serviceRelativePath} was not found, but a reconciled '
        '${config.artifactLabel} needs its {Object? args} parameter.',
      );
    }
    if (serviceBumpNeeded && serviceShape != _ServiceShowShape.original) {
      throw BuilderMapReconcileException(
        '${config.serviceRelativePath} has a customized show<TModel, '
        'TResult>() body. Cannot add the {Object? args} parameter '
        'automatically -- add it by hand, forwarding it as routeSettings: '
        'args == null ? null : RouteSettings(arguments: args).',
      );
    }

    if (replacements.isEmpty && !serviceBumpNeeded) {
      return BuilderMapReconcileResult(
        outcomes: outcomes,
        serviceBumped: false,
        dryRun: dryRun,
      );
    }

    if (dryRun) {
      return BuilderMapReconcileResult(
        outcomes: outcomes,
        serviceBumped: serviceBumpNeeded,
        dryRun: true,
      );
    }

    var newContents = _applyReplacements(originalContents, replacements);
    newContents = _reconcileLocatorImport(
      contents: newContents,
      packageName: packageName,
      config: config,
    );

    final transaction = GenerateTransaction();
    if (newContents != originalContents) {
      transaction.stage(registryFile, newContents);
    }
    if (serviceBumpNeeded) {
      transaction.stage(
        serviceFile,
        _bumpedServiceContents(packageName, config),
      );
    }
    transaction.commit();

    if (newContents != originalContents) {
      _formatFile(registryFile);
    }
    if (serviceBumpNeeded) {
      _formatFile(serviceFile);
    }

    return BuilderMapReconcileResult(
      outcomes: outcomes,
      serviceBumped: serviceBumpNeeded,
      dryRun: false,
    );
  }
}

// ---------------------------------------------------------------------------
// Discovery: finding and classifying `<mapVariableName>` entries.
// ---------------------------------------------------------------------------

class _BuilderEntry {
  const _BuilderEntry({required this.modelClassName, required this.value});

  final String modelClassName;
  final FunctionExpression value;
}

List<_BuilderEntry> _findBuilderEntries(
  CompilationUnit unit,
  String mapVariableName,
) {
  for (final declaration in unit.declarations) {
    if (declaration is! TopLevelVariableDeclaration) continue;
    for (final variable in declaration.variables.variables) {
      if (variable.name.lexeme != mapVariableName) continue;
      final initializer = variable.initializer;
      if (initializer is! SetOrMapLiteral) continue;
      final entries = <_BuilderEntry>[];
      for (final element in initializer.elements) {
        if (element is! MapLiteralEntry) continue;
        final key = element.key;
        final value = element.value;
        if (key is SimpleIdentifier && value is FunctionExpression) {
          entries.add(_BuilderEntry(modelClassName: key.name, value: value));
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
  const _CallPlan({
    required this.text,
    required this.usesContextArgs,
    this.errors = const [],
  });

  final String text;
  final bool usesContextArgs;
  final List<String> errors;
}

_CallPlan _planCall({
  required BuilderMapReconcilerConfig config,
  required String artifactClassName,
  required CtorSignature signature,
  required CompilationUnit artifactUnit,
  required String artifactPath,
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
      paramUnit: artifactUnit,
      paramUnitPath: artifactPath,
      projectRoot: projectRoot,
      packageName: packageName,
      unitCache: unitCache,
      locator: locator,
      contextLabel: '$artifactClassName (registered as $entryLabel)',
    );
    if (outcome.isError) {
      errors.add(outcome.error!);
      continue;
    }
    sourcing[param] = outcome.sourcing!;
  }

  if (errors.isNotEmpty) {
    return _CallPlan(text: '', usesContextArgs: false, errors: errors);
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
      '$constPrefix$artifactClassName$constructorSuffix'
      '(${allArgs.join(', ')})';

  if (!usesContext) {
    return _CallPlan(text: '(_) => $call', usesContextArgs: false);
  }
  if (contextParams.length == 1) {
    return _CallPlan(text: '(context) => $call', usesContextArgs: true);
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
  return _CallPlan(text: text, usesContextArgs: true);
}

// ---------------------------------------------------------------------------
// Apply: splicing edited call text back into the registration file.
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

/// Appended to the `app.locator.dart` import line *only* when this
/// reconciler is the one inserting it. There is no persistent state file
/// across runs, so a later run cannot otherwise tell "an import I added
/// previously" apart from "an import a developer added by hand for their
/// own reasons" -- the marker is what makes that provable. An import line
/// without this exact marker is never removed, no matter how unused it
/// looks.
const _importProvenanceMarker = '// @cuboid-generate-import';

String _reconcileLocatorImport({
  required String contents,
  required String packageName,
  required BuilderMapReconcilerConfig config,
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
      throw BuilderMapReconcileException(
        'Missing marker: // @cuboid-import in ${config.registryRelativePath}',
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
// Service one-time infra bump.
// ---------------------------------------------------------------------------

/// The exact `show` method body `cuboid create <artifact>` generates, before
/// any reconciler has ever touched it.
String _originalShowMethodSource(BuilderMapReconcilerConfig config) =>
    '''
Future<TResult?> show<TModel, TResult>() {
    final builder = ${config.mapVariableName}[TModel];
    if (builder == null) {
      throw StateError('No ${config.artifactLabel} registered for \$TModel.');
    }
    final context = NavigationService.navigatorKey.currentContext;
    if (context == null) {
      throw StateError('${config.serviceClassName} used before a Navigator exists.');
    }
    return ${config.showInvocation}<TResult>(context: context, builder: builder);
  }
''';

/// The exact `show` method body this reconciler writes once a bump is
/// needed.
String _bumpedShowMethodSource(BuilderMapReconcilerConfig config) =>
    '''
Future<TResult?> show<TModel, TResult>({Object? args}) {
    final builder = ${config.mapVariableName}[TModel];
    if (builder == null) {
      throw StateError('No ${config.artifactLabel} registered for \$TModel.');
    }
    final context = NavigationService.navigatorKey.currentContext;
    if (context == null) {
      throw StateError('${config.serviceClassName} used before a Navigator exists.');
    }
    return ${config.showInvocation}<TResult>(
      context: context,
      builder: builder,
      routeSettings: args == null ? null : RouteSettings(arguments: args),
    );
  }
''';

enum _ServiceShowShape { original, bumped, other }

/// Classifies the service's `show`'s *entire body*, not just its signature
/// -- a hand-customization that keeps the original zero-arg signature but
/// changes what the body does must never be mistaken for the original shape
/// and blindly overwritten. Comparison is whitespace-insensitive (same
/// reasoning as [BuilderMapEntryOutcome.hasChanges]) but otherwise exact:
/// any other difference, including a renamed local variable, counts as
/// [_ServiceShowShape.other].
_ServiceShowShape _classifyServiceShowShape(
  File serviceFile,
  BuilderMapReconcilerConfig config,
) {
  if (!serviceFile.existsSync()) return _ServiceShowShape.other;
  final CompilationUnit unit;
  try {
    unit = parseDartFile(serviceFile.path);
  } on DartParseException {
    return _ServiceShowShape.other;
  }
  final methodSource = extractMethodSource(unit, 'show');
  if (methodSource == null) return _ServiceShowShape.other;
  final normalized = _normalizeWhitespace(methodSource);
  if (normalized == _normalizeWhitespace(_bumpedShowMethodSource(config))) {
    return _ServiceShowShape.bumped;
  }
  if (normalized == _normalizeWhitespace(_originalShowMethodSource(config))) {
    return _ServiceShowShape.original;
  }
  return _ServiceShowShape.other;
}

String _bumpedServiceContents(
  String packageName,
  BuilderMapReconcilerConfig config,
) {
  return '''
import 'package:$packageName/${config.registryRelativePath.substring('lib/'.length)}';
import 'package:$packageName/core/services/navigation_service.dart';
import 'package:flutter/material.dart';

/// Shows a registered ${config.artifactLabel} by its view model type, looked
/// up in [${config.mapVariableName}] (${config.registryRelativePath}).
class ${config.serviceClassName} {
  Future<TResult?> show<TModel, TResult>({Object? args}) {
    final builder = ${config.mapVariableName}[TModel];
    if (builder == null) {
      throw StateError('No ${config.artifactLabel} registered for \$TModel.');
    }
    final context = NavigationService.navigatorKey.currentContext;
    if (context == null) {
      throw StateError('${config.serviceClassName} used before a Navigator exists.');
    }
    return ${config.showInvocation}<TResult>(
      context: context,
      builder: builder,
      routeSettings: args == null ? null : RouteSettings(arguments: args),
    );
  }
}
''';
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
    throw BuilderMapReconcileException(
      'Unable to read $label: ${error.message}',
    );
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
    throw const BuilderMapReconcileException('pubspec.yaml was not found.');
  }
  final contents = _readFile(file, 'pubspec.yaml');
  final match = RegExp(
    r'''^\s*name:\s*(?:"([A-Za-z_][A-Za-z0-9_]*)"|'([A-Za-z_][A-Za-z0-9_]*)'|([A-Za-z_][A-Za-z0-9_]*))\s*(?:#.*)?$''',
    multiLine: true,
  ).firstMatch(contents);
  if (match == null) {
    throw const BuilderMapReconcileException(
      'pubspec.yaml must contain a valid Dart package name.',
    );
  }
  final packageName = match.group(1) ?? match.group(2) ?? match.group(3)!;
  if (dartKeywords.contains(packageName)) {
    throw const BuilderMapReconcileException(
      'pubspec.yaml package name must not be a Dart keyword.',
    );
  }
  return packageName;
}

String _normalizeArtifactName(String input, BuilderMapReconcilerConfig config) {
  final value = input.trim();
  if (value.isEmpty) {
    throw BuilderMapReconcileException(
      '${config.artifactLabelCapitalized} name must not be empty.',
    );
  }
  if (!RegExp(
    r'^[A-Za-z][A-Za-z0-9]*([_-][A-Za-z][A-Za-z0-9]*)*$',
  ).hasMatch(value)) {
    throw BuilderMapReconcileException(
      '${config.artifactLabelCapitalized} name must use letters and numbers '
      'separated by _ or -.',
    );
  }
  return value.replaceAll('-', '_').toLowerCase();
}

String _pascalCase(List<String> words) {
  return words.map((word) => word[0].toUpperCase() + word.substring(1)).join();
}

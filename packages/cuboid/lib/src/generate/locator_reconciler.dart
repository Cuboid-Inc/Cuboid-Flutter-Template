import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:cuboid/src/bootstrap/bootstrap.dart';
import 'package:cuboid/src/generate/artifact_reconciler.dart';
import 'package:cuboid/src/generate/dart_ast.dart';
import 'package:cuboid/src/generate/managed_call.dart';
import 'package:cuboid/src/generate/type_sourcing.dart';

/// Reconciles `lib/app/app.locator.dart` against the *current* constructor
/// of each registered service/repository, so a hand-edited constructor (a
/// parameter added, removed, or retyped since `cuboid create
/// service`/`cuboid create feature` ran) no longer leaves the project
/// failing to compile.
///
/// Every required parameter is sourced via `locator<T>()` only -- there is
/// no runtime-args fallback here (a service/repository is constructed once,
/// at locator-setup time, with no `BuildContext`/route arguments ever in
/// scope) -- so a parameter that can't be matched to exactly one other
/// registration is always a hard error, never a silent fallback.
///
/// This is the shared engine behind both `cuboid generate service` (which
/// reconciles every/one registration by its own class name) and `cuboid
/// generate feature` (which additionally reconciles a feature's View/route
/// via `route_reconciler.dart` -- see `service_reconciler.dart` and
/// `cuboid_command_runner.dart`'s `GenerateCommand` for that composition).
class ReconcileLocatorInput {
  const ReconcileLocatorInput({
    this.typeName,
    this.projectRoot,
    this.dryRun = false,
  });

  /// The exact registered type name to reconcile (e.g. `FooService`,
  /// `FooRepository`). When null, every registration is reconciled.
  final String? typeName;
  final Directory? projectRoot;
  final bool dryRun;
}

class LocatorEntryOutcome {
  const LocatorEntryOutcome({
    required this.typeName,
    required this.oldText,
    required this.newText,
    this.skippedReason,
  });

  final String typeName;
  final String oldText;
  final String newText;

  /// Non-null when this entry's registration call isn't one of the two
  /// CLI-managed shapes (zero-arg, or every argument `locator<T>()`) and was
  /// left completely untouched.
  final String? skippedReason;

  bool get isSkipped => skippedReason != null;

  bool get hasChanges =>
      !isSkipped &&
      _normalizeWhitespace(oldText) != _normalizeWhitespace(newText);
}

String _normalizeWhitespace(String text) =>
    text.replaceAll(RegExp(r'\s+'), '').replaceAll(RegExp(r',(?=[)\]}])'), '');

class ReconcileLocatorResult {
  const ReconcileLocatorResult({required this.outcomes, required this.dryRun});

  final List<LocatorEntryOutcome> outcomes;
  final bool dryRun;

  List<LocatorEntryOutcome> get changed =>
      outcomes.where((outcome) => outcome.hasChanges).toList();
  List<LocatorEntryOutcome> get unchanged => outcomes
      .where((outcome) => !outcome.isSkipped && !outcome.hasChanges)
      .toList();
  List<LocatorEntryOutcome> get skipped =>
      outcomes.where((outcome) => outcome.isSkipped).toList();
}

class ReconcileLocatorException implements Exception {
  const ReconcileLocatorException(this.message);

  final String message;

  @override
  String toString() => message;
}

class LocatorReconcilerService {
  Future<ReconcileLocatorResult> reconcile(ReconcileLocatorInput input) async {
    final projectRoot = (input.projectRoot ?? Directory.current).absolute;
    const locatorPath = 'lib/app/app.locator.dart';
    final locatorFile = _file(projectRoot, locatorPath);

    if (!locatorFile.existsSync()) {
      if (input.typeName != null) {
        throw ReconcileLocatorException(
          'Registration not found: ${input.typeName}',
        );
      }
      return const ReconcileLocatorResult(outcomes: [], dryRun: false);
    }

    final packageName = _readPackageName(projectRoot);
    final originalContents = _readFile(locatorFile, locatorPath);
    final CompilationUnit unit;
    try {
      unit = parseDartSource(originalContents, path: locatorFile.path);
    } on DartParseException catch (error) {
      throw ReconcileLocatorException(error.message);
    }

    final registrations = findLocatorRegistrations(unit);
    if (registrations.isEmpty && input.typeName != null) {
      throw ReconcileLocatorException(
        'Registration not found: ${input.typeName}',
      );
    }
    if (input.typeName != null &&
        !registrations.any((r) => r.typeName == input.typeName)) {
      throw ReconcileLocatorException(
        'Registration not found: ${input.typeName}',
      );
    }

    // The *original* dependency graph -- used both as the baseline every
    // untouched registration's edges keep, and as the first-pass input to
    // each in-scope entry's per-parameter cycle check.
    final originalEdges = <String, List<String>>{
      for (final registration in registrations)
        registration.typeName: locatorCallsWithin(registration.factory),
    };
    final unitCache = <String, CompilationUnit>{locatorFile.path: unit};
    final locator = LocatorGraph(
      unit: unit,
      path: locatorFile.path,
      registrations: registrations,
      dependencyEdges: originalEdges,
    );

    final outcomes = <LocatorEntryOutcome>[];
    final errors = <String>[];
    final replacements = <_Replacement>[];
    // Only entries actually being rewritten can have edges that differ from
    // originalEdges; this starts as a copy and is overridden per rewritten
    // entry below, so the final whole-graph cycle check sees the *resulting*
    // graph rather than a stale snapshot.
    final newEdges = Map<String, List<String>>.from(originalEdges);
    final plannedTypeNames = <String>[];

    for (final registration in registrations) {
      if (input.typeName != null && registration.typeName != input.typeName) {
        continue;
      }

      final call = asConstructorCall(registration.factory);
      final oldText = registration.factory.toSource();
      if (call == null || !argumentsAreManaged(call.argumentList)) {
        outcomes.add(
          LocatorEntryOutcome(
            typeName: registration.typeName,
            oldText: oldText,
            newText: oldText,
            skippedReason:
                'Registration for ${registration.typeName} is not a '
                'CLI-managed shape; left untouched.',
          ),
        );
        continue;
      }

      final classPath = resolveClassImportPath(
        unit: unit,
        className: registration.typeName,
        projectRoot: projectRoot,
        packageName: packageName,
      );
      if (classPath == null || !File(classPath).existsSync()) {
        // Not a project-local class (e.g. a third-party type registered
        // directly, with no `lib/...` source this tool could ever read a
        // constructor from) -- nothing to compare against, so this entry is
        // left untouched rather than guessed at or treated as an error.
        outcomes.add(
          LocatorEntryOutcome(
            typeName: registration.typeName,
            oldText: oldText,
            newText: oldText,
            skippedReason:
                'No project-local source file found for '
                '${registration.typeName}; cannot inspect its constructor. '
                'Left untouched.',
          ),
        );
        continue;
      }

      final CompilationUnit classUnit;
      try {
        classUnit = unitCache.putIfAbsent(
          classPath,
          () => parseDartFile(classPath),
        );
      } on DartParseException catch (error) {
        errors.add(error.message);
        continue;
      }

      final signature = findConstructorSignature(
        classUnit,
        className: registration.typeName,
        constructorName: call.constructorName,
      );
      if (signature == null) {
        final ctorLabel = call.constructorName == null
            ? '${registration.typeName}()'
            : '${registration.typeName}.${call.constructorName}()';
        errors.add(
          'The registration for ${registration.typeName} calls $ctorLabel, '
          'which no longer exists. Cannot reconcile automatically -- '
          'update $locatorPath by hand.',
        );
        continue;
      }

      final plan = _planCall(
        typeName: registration.typeName,
        signature: signature,
        classUnit: classUnit,
        classPath: classPath,
        projectRoot: projectRoot,
        packageName: packageName,
        locator: locator,
        unitCache: unitCache,
        originalText: oldText,
        originalWasZeroArg: call.argumentList.arguments.isEmpty,
      );

      if (plan.errors.isNotEmpty) {
        errors.addAll(plan.errors);
        continue;
      }

      outcomes.add(
        LocatorEntryOutcome(
          typeName: registration.typeName,
          oldText: oldText,
          newText: plan.text,
        ),
      );
      newEdges[registration.typeName] = plan.locatorDeps;
      plannedTypeNames.add(registration.typeName);
      if (_normalizeWhitespace(plan.text) != _normalizeWhitespace(oldText)) {
        replacements.add(
          _Replacement(
            offset: registration.factory.offset,
            length: registration.factory.length,
            text: plan.text,
          ),
        );
      }
    }

    if (errors.isEmpty) {
      // Whole-graph cycle check against the *resulting* graph (original
      // edges for untouched entries, newly-planned edges for every entry
      // this run actually rewrites) -- a param-level check alone (done
      // inside resolveParamSourcing, against the graph as it stood *before*
      // this run) can't see a cycle created by two sibling entries being
      // reconciled in the same run.
      for (final typeName in plannedTypeNames) {
        final cycle = findCycleThrough(typeName, newEdges);
        if (cycle != null) {
          errors.add(
            'Cannot reconcile $typeName: it participates in a circular '
            'dependency in app.locator.dart (${cycle.join(' -> ')}).',
          );
        }
      }
    }

    if (errors.isNotEmpty) {
      throw ReconcileLocatorException(errors.join('\n'));
    }

    if (replacements.isEmpty) {
      return ReconcileLocatorResult(outcomes: outcomes, dryRun: input.dryRun);
    }

    if (input.dryRun) {
      return ReconcileLocatorResult(outcomes: outcomes, dryRun: true);
    }

    final newContents = _applyReplacements(originalContents, replacements);

    final transaction = GenerateTransaction();
    if (newContents != originalContents) {
      transaction.stage(locatorFile, newContents);
    }
    transaction.commit();

    if (newContents != originalContents) {
      _formatFile(locatorFile);
    }

    return ReconcileLocatorResult(outcomes: outcomes, dryRun: false);
  }
}

// ---------------------------------------------------------------------------
// Planning: deciding how to source each required parameter.
// ---------------------------------------------------------------------------

class _CallPlan {
  const _CallPlan({
    required this.text,
    this.locatorDeps = const [],
    this.errors = const [],
  });

  final String text;

  /// Every type sourced via `locator<T>()` in this rebuilt call -- the new
  /// outgoing edges for this registration's node in the dependency graph.
  final List<String> locatorDeps;
  final List<String> errors;
}

_CallPlan _planCall({
  required String typeName,
  required CtorSignature signature,
  required CompilationUnit classUnit,
  required String classPath,
  required Directory projectRoot,
  required String packageName,
  required LocatorGraph locator,
  required Map<String, CompilationUnit> unitCache,
  required String originalText,
  required bool originalWasZeroArg,
}) {
  final required = signature.params.where((param) => param.isRequired).toList();
  final errors = <String>[];
  final sourcing = <CtorParam, ParamSourcing>{};

  for (final param in required) {
    final outcome = resolveParamSourcing(
      param: param,
      paramUnit: classUnit,
      paramUnitPath: classPath,
      projectRoot: projectRoot,
      packageName: packageName,
      unitCache: unitCache,
      locator: locator,
      contextLabel: '$typeName (registered in app.locator.dart)',
      allowRuntimeArgs: false,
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

  final positional = <String>[];
  final named = <String>[];
  final locatorDeps = <String>[];
  for (final param in required) {
    final source = sourcing[param]!;
    final prefix = param.isNamed ? '${param.name}: ' : '';
    final text = '$prefix${'locator<${source.locatorType}>()'}';
    locatorDeps.add(source.locatorType!);
    if (param.isNamed) {
      named.add(text);
    } else {
      positional.add(text);
    }
  }
  final allArgs = [...positional, ...named];

  if (allArgs.isEmpty) {
    // Whether a zero-arg call should say `const` can't be recovered from an
    // *implicit* constructor alone (there's no declaration to read a
    // `const` keyword off) -- and the two CLI templates that emit a
    // zero-arg registration today disagree (`cuboid create service` never
    // uses `const`; `cuboid create feature`'s repository always does).
    // Rather than guess and risk flipping either convention on every run,
    // an already-zero-arg call is left completely untouched, and a call
    // that newly becomes zero-arg (every required parameter removed) is
    // rendered without `const` -- always valid Dart, never a compile error,
    // even for a class whose implicit constructor isn't actually
    // const-invocable.
    if (originalWasZeroArg) {
      return _CallPlan(text: originalText, locatorDeps: locatorDeps);
    }
    final constructorSuffix = signature.constructorName == null
        ? ''
        : '.${signature.constructorName}';
    return _CallPlan(
      text: '$typeName$constructorSuffix()',
      locatorDeps: locatorDeps,
    );
  }

  final constructorSuffix = signature.constructorName == null
      ? ''
      : '.${signature.constructorName}';
  final constPrefix = signature.isConst ? 'const ' : '';
  final call = '$constPrefix$typeName$constructorSuffix(${allArgs.join(', ')})';

  return _CallPlan(text: call, locatorDeps: locatorDeps);
}

// ---------------------------------------------------------------------------
// Apply: splicing edited call text back into app.locator.dart.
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

// ---------------------------------------------------------------------------
// Small shared helpers (file access, package name, formatting).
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
    throw ReconcileLocatorException('Unable to read $label: ${error.message}');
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
    throw const ReconcileLocatorException('pubspec.yaml was not found.');
  }
  final contents = _readFile(file, 'pubspec.yaml');
  final match = RegExp(
    r'''^\s*name:\s*(?:"([A-Za-z_][A-Za-z0-9_]*)"|'([A-Za-z_][A-Za-z0-9_]*)'|([A-Za-z_][A-Za-z0-9_]*))\s*(?:#.*)?$''',
    multiLine: true,
  ).firstMatch(contents);
  if (match == null) {
    throw const ReconcileLocatorException(
      'pubspec.yaml must contain a valid Dart package name.',
    );
  }
  final packageName = match.group(1) ?? match.group(2) ?? match.group(3)!;
  if (dartKeywords.contains(packageName)) {
    throw const ReconcileLocatorException(
      'pubspec.yaml package name must not be a Dart keyword.',
    );
  }
  return packageName;
}

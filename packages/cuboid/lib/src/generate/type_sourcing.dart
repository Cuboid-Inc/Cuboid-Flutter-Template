/// Shared type-sourcing engine for every `cuboid generate` reconciler.
///
/// Given one required constructor parameter (on a bottom sheet, dialog,
/// view, or service/repository), this answers a single question: should the
/// regenerated registration call supply it via `locator<T>()`, or does it
/// have to fall back to the runtime-args mechanism (reading it back from
/// `ModalRoute.of(context)!.settings.arguments!`)? Every reconciler must
/// reach the same answer for the same parameter, so this logic lives in
/// exactly one place rather than being copy-pasted per artifact kind.
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:cuboid/src/generate/artifact_reconciler.dart';
import 'package:cuboid/src/generate/dart_ast.dart';

/// How a required constructor parameter with no default should be supplied
/// in a regenerated registration call.
class ParamSourcing {
  const ParamSourcing.locator(this.locatorType) : argsType = null;
  const ParamSourcing.runtimeArgs(this.argsType) : locatorType = null;

  /// Set when sourced via `locator<T>()`; this is `T`.
  final String? locatorType;

  /// Set when sourced via the runtime-args fallback; this is the
  /// parameter's declared type (e.g. `String`, `FooService?`), used to cast
  /// it back out of `ModalRoute.of(context)!.settings.arguments!`.
  final String? argsType;

  bool get isLocator => locatorType != null;
}

/// Either a resolved [ParamSourcing], or a human-readable [error] naming the
/// parameter and why it couldn't be sourced. Reconcilers must aggregate
/// every entry's errors before failing, never abort at the first one.
class SourcingOutcome {
  const SourcingOutcome.sourced(this.sourcing) : error = null;
  const SourcingOutcome.error(this.error) : sourcing = null;

  final ParamSourcing? sourcing;
  final String? error;

  bool get isError => error != null;
}

/// The `app.locator.dart`-derived state every reconciler needs in order to
/// source a parameter via `locator<T>()`: its parsed unit (`null` when the
/// file doesn't exist yet), the registrations it currently declares, and the
/// dependency graph those registrations' own factories form (for cycle
/// detection). Loaded once per `cuboid generate` invocation and shared
/// across every entry being reconciled, so cycle detection always sees the
/// project's true current locator graph, not just the entries a reconciler
/// would otherwise touch.
class LocatorGraph {
  const LocatorGraph({
    required this.unit,
    required this.path,
    required this.registrations,
    required this.dependencyEdges,
  });

  final CompilationUnit? unit;
  final String? path;
  final List<LocatorRegistration> registrations;
  final Map<String, List<String>> dependencyEdges;

  /// Parses `lib/app/app.locator.dart` under [projectRoot], or returns an
  /// empty graph if it doesn't exist. Throws [DartParseException] if it
  /// exists but doesn't parse.
  factory LocatorGraph.load(Directory projectRoot) {
    final path =
        '${projectRoot.path}${Platform.pathSeparator}lib'
        '${Platform.pathSeparator}app${Platform.pathSeparator}'
        'app.locator.dart';
    if (!File(path).existsSync()) {
      return const LocatorGraph(
        unit: null,
        path: null,
        registrations: [],
        dependencyEdges: {},
      );
    }
    final unit = parseDartFile(path);
    final registrations = findLocatorRegistrations(unit);
    final dependencyEdges = <String, List<String>>{
      for (final registration in registrations)
        registration.typeName: locatorCallsWithin(registration.factory),
    };
    return LocatorGraph(
      unit: unit,
      path: path,
      registrations: registrations,
      dependencyEdges: dependencyEdges,
    );
  }
}

/// Resolves how [param] (declared on a class parsed into [paramUnit], at
/// [paramUnitPath]) should be supplied in a regenerated registration call.
///
/// The algorithm, shared by every `cuboid generate` reconciler:
///
/// 1. A parameter with no statically-known type (an untyped field-formal
///    parameter whose field type couldn't be found) is always an error.
/// 2. A callback/function-typed parameter can never be sourced via
///    `locator<T>()` (there is no sensible registration to match) -- an
///    error when [allowRuntimeArgs] is `false` (service/repository
///    reconciliation, which never falls back to runtime data), or the
///    runtime-args fallback otherwise, matching how bottom sheets and
///    dialogs already treat any other unregistered type.
/// 3. A generic parameter type (`List<Foo>`, `Map<String, Foo>`, ...) is
///    deliberately never matched against a locator registration -- out of
///    scope for now -- so it goes straight to the same fallback.
/// 4. Otherwise the parameter's base type (nullability stripped) is
///    resolved to a single declaring file via [resolveProjectDeclaringPath].
///    [TypeResolutionOutcome.ambiguous] is always a hard error. A
///    [TypeResolutionOutcome.resolved] project-local type is matched against
///    [locator]'s registrations by declaring file identity.
///    [TypeResolutionOutcome.external] either goes straight to the fallback
///    (an SDK type) or -- for a genuine third-party/sibling-package type --
///    is matched against [locator]'s registrations by type name *and*
///    shared import URI (see [externalPackageImportUris]).
/// 5. Exactly one matching registration wires the parameter via
///    `locator<T>()`, after confirming [baseType] doesn't participate in a
///    dependency cycle in [locator]'s current graph. Zero matches falls
///    through to the runtime-args fallback (or an error, when
///    [allowRuntimeArgs] is `false`). More than one match is an unresolvable
///    ambiguity, always an error.
SourcingOutcome resolveParamSourcing({
  required CtorParam param,
  required CompilationUnit paramUnit,
  required String paramUnitPath,
  required Directory projectRoot,
  required String packageName,
  required Map<String, CompilationUnit> unitCache,
  required LocatorGraph locator,
  required String contextLabel,
  bool allowRuntimeArgs = true,
}) {
  final typeSource = param.typeSource;
  if (typeSource == null) {
    return SourcingOutcome.error(
      'Cannot determine the type of parameter "${param.name}" on '
      '$contextLabel. Give it an explicit type to reconcile it.',
    );
  }

  if (param.isFunctionType) {
    if (!allowRuntimeArgs) {
      return SourcingOutcome.error(
        'Cannot wire parameter "${param.name}" ($typeSource) on '
        '$contextLabel: a callback/function-typed parameter cannot be '
        'sourced from app.locator.dart. Resolve it by hand.',
      );
    }
    return SourcingOutcome.sourced(ParamSourcing.runtimeArgs(typeSource));
  }

  final baseType = typeSource.endsWith('?')
      ? typeSource.substring(0, typeSource.length - 1)
      : typeSource;

  if (baseType.contains('<')) {
    if (!allowRuntimeArgs) {
      return SourcingOutcome.error(
        'Cannot wire parameter "${param.name}" ($typeSource) on '
        '$contextLabel: a generic parameter type cannot be resolved against '
        'app.locator.dart automatically. Resolve it by hand.',
      );
    }
    return SourcingOutcome.sourced(ParamSourcing.runtimeArgs(typeSource));
  }

  final resolution = resolveProjectDeclaringPath(
    unit: paramUnit,
    unitPath: paramUnitPath,
    typeName: baseType,
    projectRoot: projectRoot,
    packageName: packageName,
    unitCache: unitCache,
  );

  if (resolution.outcome == TypeResolutionOutcome.ambiguous) {
    return SourcingOutcome.error(
      'Cannot resolve parameter "${param.name}" ($baseType) on '
      '$contextLabel: ${resolution.reason}. Cannot reconcile automatically.',
    );
  }

  if (resolution.outcome == TypeResolutionOutcome.external &&
      resolution.isSdk) {
    if (!allowRuntimeArgs) {
      return SourcingOutcome.error(
        'Cannot wire parameter "${param.name}" ($baseType) on $contextLabel: '
        'it is a Dart/Flutter SDK type (or has no matching import), which '
        'can never be an app.locator.dart registration.',
      );
    }
    return SourcingOutcome.sourced(ParamSourcing.runtimeArgs(typeSource));
  }

  if (locator.unit == null || locator.path == null) {
    if (!allowRuntimeArgs) {
      return SourcingOutcome.error(
        'Cannot wire parameter "${param.name}" ($baseType) on $contextLabel: '
        'lib/app/app.locator.dart was not found.',
      );
    }
    return SourcingOutcome.sourced(ParamSourcing.runtimeArgs(typeSource));
  }

  final List<LocatorRegistration> matches;
  if (resolution.outcome == TypeResolutionOutcome.resolved) {
    final paramPath = resolution.path!;
    matches = locator.registrations.where((registration) {
      final registrationResolution = resolveProjectDeclaringPath(
        unit: locator.unit!,
        unitPath: locator.path!,
        typeName: registration.typeName,
        projectRoot: projectRoot,
        packageName: packageName,
        unitCache: unitCache,
      );
      return registrationResolution.outcome == TypeResolutionOutcome.resolved &&
          registrationResolution.path == paramPath;
    }).toList();
  } else {
    // External, non-SDK: a genuine third-party/sibling-package type.
    // Matched by type name *and* a shared import URI between the
    // parameter's own file and app.locator.dart, so a bare name collision
    // with an unrelated package's type of the same name is never mistaken
    // for a match.
    final paramCandidates = externalPackageImportUris(
      paramUnit,
      packageName: packageName,
    ).toSet();
    final locatorCandidates = externalPackageImportUris(
      locator.unit!,
      packageName: packageName,
    ).toSet();
    final sharedUris = paramCandidates.intersection(locatorCandidates);
    matches = sharedUris.isEmpty
        ? const []
        : locator.registrations
              .where((registration) => registration.typeName == baseType)
              .toList();
  }

  if (matches.isEmpty) {
    if (!allowRuntimeArgs) {
      return SourcingOutcome.error(
        'Cannot wire parameter "${param.name}" ($baseType) on $contextLabel: '
        'no app.locator.dart registration resolves to $baseType.',
      );
    }
    return SourcingOutcome.sourced(ParamSourcing.runtimeArgs(typeSource));
  }
  if (matches.length > 1) {
    return SourcingOutcome.error(
      'Cannot wire parameter "${param.name}" ($baseType) on $contextLabel: '
      'more than one app.locator.dart registration resolves to $baseType. '
      'Resolve the ambiguity by hand.',
    );
  }

  final cycle = findCycleThrough(baseType, locator.dependencyEdges);
  if (cycle != null) {
    return SourcingOutcome.error(
      'Cannot wire parameter "${param.name}" ($baseType) on $contextLabel: '
      '$baseType participates in a circular dependency in app.locator.dart '
      '(${cycle.join(' -> ')}).',
    );
  }

  return SourcingOutcome.sourced(ParamSourcing.locator(baseType));
}

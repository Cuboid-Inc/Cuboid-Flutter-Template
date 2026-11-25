/// Lightweight, unresolved-AST helpers shared by `cuboid generate`
/// reconcilers.
///
/// Type matching (a constructor parameter's type against an
/// `app.locator.dart` registration's type) is done syntactically -- by
/// following import URIs back to the declaring file and comparing file
/// identity -- rather than through the analyzer's resolved-element APIs.
/// `cuboid create`/`cuboid delete` already operate on a project before
/// `pub get` has necessarily been run, and `cuboid generate` keeps that same
/// guarantee: it never needs a resolvable `package_config.json` or a real
/// dependency graph, only the project's own source files.
///
/// [resolveProjectDeclaringPath] returning `null` means the type could not
/// be pinned to a single declaring file at all (a prefixed reference this
/// phase doesn't follow, a barrel re-export, a typedef/mixin/extension type
/// rather than a class, or an import that resolves outside the project).
/// Every caller must treat that as a hard error for whatever it was trying
/// to resolve -- never as "not registered, fall back to runtime args". That
/// fallback is only valid once resolution has *succeeded*.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/diagnostic/diagnostic.dart';

class DartParseException implements Exception {
  const DartParseException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Parses the file at [path]. Throws [DartParseException] on any syntax
/// error -- a reconciler must never guess at the shape of a file it cannot
/// fully parse.
CompilationUnit parseDartFile(String path) {
  final String content;
  try {
    content = File(path).readAsStringSync();
  } on FileSystemException catch (error) {
    throw DartParseException('Unable to read $path: ${error.message}');
  }
  return parseDartSource(content, path: path);
}

CompilationUnit parseDartSource(String content, {required String path}) {
  final result = parseString(
    content: content,
    path: path,
    featureSet: FeatureSet.latestLanguageVersion(),
    throwIfDiagnostics: false,
  );
  final errors = result.errors.where(
    (error) => error.severity == Severity.error,
  );
  if (errors.isNotEmpty) {
    throw DartParseException('Unable to parse $path: ${errors.first}');
  }
  return result.unit;
}

/// One formal parameter of a constructor, reduced to what a reconciler needs
/// in order to decide how to supply it: whether it must be supplied at all,
/// how (named/positional), and what type it declares.
class CtorParam {
  const CtorParam({
    required this.name,
    required this.isNamed,
    required this.isRequired,
    required this.typeSource,
    this.isFunctionType = false,
  });

  final String name;
  final bool isNamed;
  final bool isRequired;

  /// The parameter's declared type as written in source (e.g. `String`,
  /// `SomeService?`), or `null` when it couldn't be determined (an untyped
  /// `this.x` whose field type wasn't found).
  final String? typeSource;

  /// Whether this parameter is callback/function-typed -- either the
  /// old-style function-typed formal syntax (`void onTap()`) or an explicit
  /// `Function` type (`void Function() onTap`). Such a parameter can never
  /// be sourced via `locator<T>()`: there is no sensible registration to
  /// match it against.
  final bool isFunctionType;
}

/// The constructor a registration call invokes, reduced to its ordered
/// formal parameters.
class CtorSignature {
  const CtorSignature({
    required this.constructorName,
    required this.isConst,
    required this.params,
  });

  /// Null for the unnamed constructor.
  final String? constructorName;

  /// Whether the constructor itself is declared `const`. A fresh zero-arg
  /// call can only use the `const` keyword when this is true.
  final bool isConst;
  final List<CtorParam> params;
}

/// Finds the constructor named [constructorName] (`null` for the unnamed
/// constructor) declared by class [className] anywhere in [unit], and
/// extracts its formal parameters in declaration order. Returns `null` if no
/// such constructor is declared and none can be assumed.
///
/// A class with no constructor declaration at all (common for a freshly
/// generated, field-less service or repository -- `class FooService {}`)
/// still has a real, invocable unnamed constructor: Dart synthesizes one
/// implicitly. For [constructorName] `null` and a class [unit] actually
/// declares, this returns that synthesized zero-parameter signature instead
/// of `null`, with [CtorSignature.isConst] `false` -- whether such an
/// implicit constructor could safely be invoked as `const` can't be
/// determined from this declaration alone, and callers that care (the
/// locator reconciler) decide a zero-arg call's `const`-ness their own,
/// more conservative way instead of trusting this flag for that case. A
/// named constructor that doesn't exist is never synthesized -- Dart has no
/// implicit named constructors -- so that case still returns `null`.
///
/// `super.` parameters (e.g. `super.key`) are never included: they are
/// always forwarded, optional, and never a source of real per-call data, so
/// they are never relevant to a regenerated registration call either.
CtorSignature? findConstructorSignature(
  CompilationUnit unit, {
  required String className,
  required String? constructorName,
}) {
  final finder = _ConstructorFinder(className, constructorName);
  unit.accept(finder);
  final ctor = finder.found;
  if (ctor == null) {
    if (constructorName == null && declaresClass(unit, className)) {
      return const CtorSignature(
        constructorName: null,
        isConst: false,
        params: [],
      );
    }
    return null;
  }

  final fieldTypes = _fieldTypesByName(unit);
  final params = <CtorParam>[];
  for (final parameter in ctor.parameters.parameters) {
    if (parameter is SuperFormalParameter) {
      continue;
    }
    final name = parameter.name?.lexeme;
    if (name == null) {
      continue;
    }
    var typeSource = parameter.type?.toSource();
    var isFunctionType =
        parameter.functionTypedSuffix != null ||
        parameter.type is GenericFunctionType;
    if (typeSource == null && parameter is FieldFormalParameter) {
      typeSource = fieldTypes[name];
      isFunctionType = isFunctionType || _looksLikeFunctionType(typeSource);
    }
    params.add(
      CtorParam(
        name: name,
        isNamed: parameter.isNamed,
        isRequired: parameter.isRequired,
        typeSource: typeSource,
        isFunctionType: isFunctionType,
      ),
    );
  }

  return CtorSignature(
    constructorName: constructorName,
    isConst: ctor.constKeyword != null,
    params: params,
  );
}

/// Heuristic for detecting a function-typed field (`final void Function() x`)
/// when only its type's source text (not the AST node) is available -- a
/// field-formal parameter (`required this.x`) whose own type was omitted
/// falls back to the declaring field's type, recorded as plain text by
/// [_fieldTypesByName]. `Function` is a reserved type name in Dart, so this
/// never false-positives on an unrelated class merely named `Function`.
bool _looksLikeFunctionType(String? typeSource) {
  if (typeSource == null) return false;
  return RegExp(r'\bFunction\s*\(').hasMatch(typeSource);
}

Map<String, String> _fieldTypesByName(CompilationUnit unit) {
  final finder = _FieldTypeFinder();
  unit.accept(finder);
  return finder.types;
}

class _ConstructorFinder extends RecursiveAstVisitor<void> {
  _ConstructorFinder(this.className, this.constructorName);

  final String className;
  final String? constructorName;
  ConstructorDeclaration? found;

  @override
  void visitConstructorDeclaration(ConstructorDeclaration node) {
    if (node.typeName?.name == className &&
        node.name?.lexeme == constructorName) {
      found = node;
    }
    super.visitConstructorDeclaration(node);
  }
}

class _FieldTypeFinder extends RecursiveAstVisitor<void> {
  final Map<String, String> types = {};

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    final typeSource = node.fields.type?.toSource();
    if (typeSource != null) {
      for (final variable in node.fields.variables) {
        types[variable.name.lexeme] = typeSource;
      }
    }
    super.visitFieldDeclaration(node);
  }
}

/// Whether [unit] declares a class named [name] at its top level.
bool declaresClass(CompilationUnit unit, String name) {
  return unit.declarations.any(
    (declaration) =>
        declaration is ClassDeclaration &&
        declaration.namePart.typeName.lexeme == name,
  );
}

/// Finds the project file that declares [className] by scanning [unit]'s
/// own `package:$packageName/...` imports and checking which one leads to a
/// file that actually declares that class -- the same "which import gives
/// me this registration's class" lookup every builder-map/route reconciler
/// needs for its *own* entry's class (as opposed to [resolveProjectDeclaringPath],
/// which resolves a constructor *parameter*'s type and also handles
/// relative imports, external types, and ambiguity). Returns `null` if no
/// import leads to a file declaring it.
String? resolveClassImportPath({
  required CompilationUnit unit,
  required String className,
  required Directory projectRoot,
  required String packageName,
}) {
  for (final uri in importUris(unit)) {
    if (!uri.startsWith('package:$packageName/')) continue;
    final rest = uri.substring('package:$packageName/'.length);
    final candidate =
        '${projectRoot.path}${Platform.pathSeparator}lib'
        '${Platform.pathSeparator}'
        '${rest.replaceAll('/', Platform.pathSeparator)}';
    if (!File(candidate).existsSync()) continue;
    try {
      final candidateUnit = parseDartFile(candidate);
      if (declaresClass(candidateUnit, className)) {
        return candidate;
      }
    } on DartParseException {
      continue;
    }
  }
  return null;
}

/// The import URIs declared by [unit], in source order (e.g.
/// `package:x/y.dart`, or a relative path).
List<String> importUris(CompilationUnit unit) {
  return unit.directives
      .whereType<ImportDirective>()
      .map((directive) => directive.uri.stringValue)
      .whereType<String>()
      .toList();
}

/// The three distinct outcomes of trying to pin a type name to a single
/// declaring file:
///
/// - [resolved]: a project-local import leads to a file that itself
///   declares a class with exactly this name. [ProjectTypeResolution.path]
///   is set.
/// - [external]: no import in the file leads to a project-local
///   declaration of this type. This splits further, via
///   [ProjectTypeResolution.isSdk]:
///   - an SDK type (`dart:...`, `package:flutter/...`), or a bare name with
///     no matching import at all (an implicit `dart:core` name such as
///     `String` or `int`) -- `isSdk` is `true`, [ProjectTypeResolution.
///     importUri] is `null`, and this can never be an `app.locator.dart`
///     registration: it always goes straight to the runtime-args fallback.
///   - a genuine third-party or sibling-package type (any other
///     `package:...` import) -- `isSdk` is `false` and [importUri] carries
///     that import's URI, so callers can still match it against
///     `app.locator.dart` by type name *and* import URI before falling back
///     (see [ExternalPackageCandidates] / `resolveParamSourcing` in
///     `type_sourcing.dart`).
/// - [ambiguous]: a project-local import leads to a real file, but that
///   file doesn't declare this name as a plain class -- a barrel re-export,
///   or a typedef/mixin/extension type/enum of that name -- or the type was
///   written through an import prefix (`foo.Bar`) this tool doesn't follow.
///   In every one of these cases the *real* declaring class might exist and
///   might even be registered in `app.locator.dart`, but this tool can't
///   tell; callers must treat this as a hard error, never as "confirmed not
///   registered".
enum TypeResolutionOutcome { resolved, external, ambiguous }

class ProjectTypeResolution {
  const ProjectTypeResolution.resolved(this.path)
    : outcome = TypeResolutionOutcome.resolved,
      reason = null,
      isSdk = false,
      importUri = null;
  const ProjectTypeResolution.external({this.isSdk = true, this.importUri})
    : outcome = TypeResolutionOutcome.external,
      path = null,
      reason = null;
  const ProjectTypeResolution.ambiguous(this.reason)
    : outcome = TypeResolutionOutcome.ambiguous,
      path = null,
      isSdk = false,
      importUri = null;

  final TypeResolutionOutcome outcome;
  final String? path;
  final String? reason;

  /// Only meaningful when [outcome] is [TypeResolutionOutcome.external].
  /// `true` for a Dart/Flutter SDK type or a bare name with no matching
  /// import; `false` for a genuine third-party/sibling-package type, which
  /// still deserves a locator lookup by name + import URI.
  final bool isSdk;

  /// Only set when [outcome] is [TypeResolutionOutcome.external] and
  /// [isSdk] is `false`: the third-party/sibling-package import URI this
  /// type was plausibly resolved through.
  final String? importUri;
}

/// Resolves [typeName] to the project file that declares it, by following
/// the import directives of [unit] (whose file is at [unitPath]) -- both
/// `package:$packageName/...` imports and plain relative imports (resolved
/// against [unitPath]'s own directory). See [TypeResolutionOutcome] for the
/// three possible outcomes; [TypeResolutionOutcome.ambiguous] must always be
/// treated as a hard error by the caller, never reinterpreted as "not
/// registered, fall back to runtime args" -- only [TypeResolutionOutcome.
/// external] and [TypeResolutionOutcome.resolved] (with zero matching
/// registrations) legitimately reach that fallback.
ProjectTypeResolution resolveProjectDeclaringPath({
  required CompilationUnit unit,
  required String unitPath,
  required String typeName,
  required Directory projectRoot,
  required String packageName,
  required Map<String, CompilationUnit> unitCache,
}) {
  final dotIndex = typeName.indexOf('.');
  if (dotIndex > 0) {
    final prefix = typeName.substring(0, dotIndex);
    final hasPrefixImport = unit.directives.whereType<ImportDirective>().any(
      (directive) => directive.prefix?.name == prefix,
    );
    if (hasPrefixImport) {
      return ProjectTypeResolution.ambiguous(
        'it is written as a prefixed reference ($typeName) via an import '
        'prefix, which this tool does not follow',
      );
    }
    return const ProjectTypeResolution.external();
  }

  String? ambiguousReason;
  String? externalCandidateUri;
  for (final uri in importUris(unit)) {
    final candidate = _resolveImportUriToProjectPath(
      uri: uri,
      unitPath: unitPath,
      projectRoot: projectRoot,
      packageName: packageName,
    );
    if (candidate == null) {
      if (_isThirdPartyPackageUri(uri, packageName)) {
        externalCandidateUri ??= uri;
      }
      continue;
    }
    if (!File(candidate).existsSync()) {
      continue;
    }
    final candidateUnit = unitCache.putIfAbsent(
      candidate,
      () => parseDartFile(candidate),
    );
    if (declaresClass(candidateUnit, typeName)) {
      return ProjectTypeResolution.resolved(candidate);
    }
    final nonClassKind = _declaresNonClassNamed(candidateUnit, typeName);
    if (nonClassKind != null) {
      ambiguousReason ??=
          '$typeName is declared in '
          '${relativeToProjectRoot(candidate, projectRoot)} as $nonClassKind, '
          'not a plain class';
      continue;
    }
    if (_hasExportDirective(candidateUnit)) {
      ambiguousReason ??=
          '$typeName might be re-exported from '
          '${relativeToProjectRoot(candidate, projectRoot)} via an export '
          'directive this tool does not follow';
    }
  }
  if (ambiguousReason != null) {
    return ProjectTypeResolution.ambiguous(ambiguousReason);
  }
  if (externalCandidateUri != null) {
    return ProjectTypeResolution.external(
      isSdk: false,
      importUri: externalCandidateUri,
    );
  }
  return const ProjectTypeResolution.external();
}

/// Whether [uri] is a genuine third-party or sibling-package import -- a
/// `package:` URI that isn't `package:flutter/...` (an SDK package, for this
/// tool's purposes). Used to tell "this type might still be an
/// `app.locator.dart` registration, matched by name and import URI" apart
/// from "this is unambiguously a Dart/Flutter SDK type."
bool _isThirdPartyPackageUri(String uri, String packageName) {
  return uri.startsWith('package:') &&
      !uri.startsWith('package:flutter/') &&
      !uri.startsWith('package:$packageName/');
}

/// Every genuine third-party/sibling-package import URI (see
/// [_isThirdPartyPackageUri]) declared by [unit] -- excluding this project's
/// own `package:$packageName/...` imports, which are handled by
/// [resolveProjectDeclaringPath]'s project-local resolution instead. Used by
/// `type_sourcing.dart` to match an external type against `app.locator.dart`
/// by type name *and* import URI, since a bare type name alone could
/// coincidentally collide with an unrelated registration.
List<String> externalPackageImportUris(
  CompilationUnit unit, {
  required String packageName,
}) {
  return importUris(unit)
      .where((uri) => _isThirdPartyPackageUri(uri, packageName))
      .toSet()
      .toList(growable: false);
}

String relativeToProjectRoot(String path, Directory projectRoot) {
  final rootPath = projectRoot.absolute.path;
  if (path.startsWith('$rootPath${Platform.pathSeparator}')) {
    return path.substring(rootPath.length + 1);
  }
  return path;
}

/// If [unit] declares [name] as a typedef, mixin, extension type, or enum
/// (anything that structurally can't be a registrable class), returns a
/// short description of what it is. Returns `null` otherwise.
String? _declaresNonClassNamed(CompilationUnit unit, String name) {
  for (final declaration in unit.declarations) {
    if (declaration is TypeAlias && declaration.name.lexeme == name) {
      return 'a typedef';
    }
    if (declaration is MixinDeclaration && declaration.name.lexeme == name) {
      return 'a mixin';
    }
    if (declaration is ExtensionTypeDeclaration &&
        declaration.namePart.typeName.lexeme == name) {
      return 'an extension type';
    }
    if (declaration is EnumDeclaration &&
        declaration.namePart.typeName.lexeme == name) {
      return 'an enum';
    }
  }
  return null;
}

bool _hasExportDirective(CompilationUnit unit) {
  return unit.directives.whereType<ExportDirective>().isNotEmpty;
}

/// Resolves a single import [uri] (as declared in the file at [unitPath])
/// to an absolute path inside [projectRoot], or `null` if it can't be --
/// either because it's a `dart:`/external-`package:` URI, or because
/// following it (as a relative path, against [unitPath]'s directory) lands
/// outside the project entirely.
String? _resolveImportUriToProjectPath({
  required String uri,
  required String unitPath,
  required Directory projectRoot,
  required String packageName,
}) {
  final String candidate;
  if (uri.startsWith('package:$packageName/')) {
    final rest = uri.substring('package:$packageName/'.length);
    candidate =
        '${projectRoot.path}${Platform.pathSeparator}lib'
        '${Platform.pathSeparator}'
        '${rest.replaceAll('/', Platform.pathSeparator)}';
  } else if (uri.contains(':')) {
    // dart:, or a package: URI for a different package -- never a
    // project-local declaration.
    return null;
  } else {
    final baseDir = File(unitPath).absolute.parent.path;
    final resolved = Uri.file('$baseDir${Platform.pathSeparator}').resolve(uri);
    candidate = resolved.toFilePath();
  }

  final normalized = File(candidate).absolute.path;
  final rootPath = projectRoot.absolute.path;
  final insideProject =
      normalized == rootPath ||
      normalized.startsWith('$rootPath${Platform.pathSeparator}');
  if (!insideProject) {
    return null;
  }
  return normalized;
}

/// Finds every `locator.register*<T>(() => EXPR)`-shaped call in
/// `app.locator.dart`'s `setupLocator` body (or any top-level function),
/// regardless of whether `EXPR`'s arguments are a CLI-managed shape --
/// cycle detection needs the true current dependency graph, not just the
/// entries a reconciler would otherwise touch.
List<LocatorRegistration> findLocatorRegistrations(CompilationUnit unit) {
  final finder = _LocatorRegistrationFinder();
  unit.accept(finder);
  return finder.registrations;
}

class LocatorRegistration {
  const LocatorRegistration({required this.typeName, required this.factory});

  /// The type argument of `registerLazySingleton<T>(...)` (or similar).
  final String typeName;

  /// The factory closure's body expression, e.g. `() => Foo(locator<Bar>())`.
  final Expression factory;
}

class _LocatorRegistrationFinder extends RecursiveAstVisitor<void> {
  final List<LocatorRegistration> registrations = [];

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    if (target is SimpleIdentifier &&
        target.name == 'locator' &&
        node.methodName.name.startsWith('register') &&
        node.typeArguments?.arguments.length == 1 &&
        node.argumentList.arguments.length == 1) {
      final typeArg = node.typeArguments!.arguments.first;
      final factoryArg = node.argumentList.arguments.first.argumentExpression;
      if (typeArg is NamedType && factoryArg is FunctionExpression) {
        final body = factoryArg.body;
        if (body is ExpressionFunctionBody) {
          registrations.add(
            LocatorRegistration(
              typeName: typeArg.name.lexeme,
              factory: body.expression,
            ),
          );
        }
      }
    }
    super.visitMethodInvocation(node);
  }
}

/// Every type name referenced via a `locator<T>()` call anywhere within
/// [expression] (at any depth, not just as a direct argument) -- used to
/// build the dependency graph for cycle detection.
List<String> locatorCallsWithin(Expression expression) {
  final finder = _LocatorCallFinder();
  expression.accept(finder);
  return finder.typeNames;
}

class _LocatorCallFinder extends RecursiveAstVisitor<void> {
  final List<String> typeNames = [];

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final typeName = matchLocatorCall(node);
    if (typeName != null) {
      typeNames.add(typeName);
    }
    super.visitMethodInvocation(node);
  }
}

/// If [node] is exactly a `locator<T>()` call (no target, a single type
/// argument, no arguments), returns `T`'s name. Otherwise returns `null`.
String? matchLocatorCall(MethodInvocation node) {
  if (node.target != null) return null;
  if (node.methodName.name != 'locator') return null;
  final typeArgs = node.typeArguments?.arguments;
  if (typeArgs == null || typeArgs.length != 1) return null;
  if (node.argumentList.arguments.isNotEmpty) return null;
  final typeArg = typeArgs.first;
  if (typeArg is! NamedType) return null;
  return typeArg.name.lexeme;
}

/// The exact source of the first method named [methodName] found anywhere
/// in [unit], or `null` if there is none. Used to check a supporting
/// service file against a known-exact shape (e.g. `BottomSheetService.show`)
/// by full-body text comparison rather than a signature-only regex, so a
/// hand-customized body behind an unchanged signature is never mistaken for
/// the shape it replaced.
String? extractMethodSource(CompilationUnit unit, String methodName) {
  final finder = _MethodFinder(methodName);
  unit.accept(finder);
  return finder.found?.toSource();
}

class _MethodFinder extends RecursiveAstVisitor<void> {
  _MethodFinder(this.methodName);

  final String methodName;
  MethodDeclaration? found;

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (node.name.lexeme == methodName) {
      found ??= node;
    }
    super.visitMethodDeclaration(node);
  }
}

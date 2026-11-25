/// Shared "is this call expression one of the CLI's own managed shapes"
/// logic, used by every `cuboid generate` reconciler that has to tell a
/// registration call it can safely rebuild (zero arguments, or every
/// argument sourced via `locator<T>()`/the runtime-args mechanism) apart
/// from a hand-customized one it must leave untouched and report. Bottom
/// sheets, dialogs, routes, and locator registrations all reduce to the same
/// question about a constructor-call expression, so the AST matching lives
/// once here rather than being copy-pasted per artifact kind.
library;

import 'package:analyzer/dart/ast/ast.dart';
import 'package:cuboid/src/generate/dart_ast.dart';

class ManagedCall {
  const ManagedCall({
    required this.className,
    required this.constructorName,
    required this.argumentList,
  });

  final String className;
  final String? constructorName;
  final ArgumentList argumentList;
}

/// If [expression] is a constructor-call-shaped expression -- either a real
/// `InstanceCreationExpression` (`Foo(...)`, `Foo.named(...)`), or a
/// `MethodInvocation` that's structurally indistinguishable from one
/// syntactically (an unresolved `Foo.named(...)` parses as a method
/// invocation on target `Foo`) -- returns its class name, optional named
/// constructor, and argument list. Returns `null` for anything else.
ManagedCall? asConstructorCall(Expression expression) {
  if (expression is InstanceCreationExpression) {
    return ManagedCall(
      className: expression.constructorName.type.name.lexeme,
      constructorName: expression.constructorName.name?.name,
      argumentList: expression.argumentList,
    );
  }
  if (expression is MethodInvocation) {
    final target = expression.target;
    String? className;
    String? constructorName;
    if (target == null) {
      className = expression.methodName.name;
    } else if (target is SimpleIdentifier) {
      className = target.name;
      constructorName = expression.methodName.name;
    }
    if (className == null || !looksLikeTypeName(className)) return null;
    return ManagedCall(
      className: className,
      constructorName: constructorName,
      argumentList: expression.argumentList,
    );
  }
  return null;
}

bool looksLikeTypeName(String name) =>
    name.isNotEmpty && name[0].toUpperCase() == name[0];

/// Checks every argument in [argumentList] is one of the CLI's own managed
/// shapes: a `locator<T>()` call; (when [argsFieldSource] is non-null) a
/// `<argsFieldSource>.<name>` property read; or (when [directContextName] is
/// non-null) the single-parameter inline cast
/// `ModalRoute.of(<directContextName>)!.settings.arguments! as T`.
bool argumentsAreManaged(
  ArgumentList argumentList, {
  String? argsFieldSource,
  String? directContextName,
}) {
  for (final argument in argumentList.arguments) {
    final expression = argument.argumentExpression;
    if (expression is MethodInvocation &&
        matchLocatorCall(expression) != null) {
      continue;
    }
    if (argsFieldSource != null &&
        matchesArgsField(expression, argsFieldSource)) {
      continue;
    }
    if (directContextName != null &&
        isModalRouteArgsCast(expression, contextName: directContextName)) {
      continue;
    }
    return false;
  }
  return true;
}

bool matchesArgsField(Expression expression, String argsFieldSource) {
  if (expression is PrefixedIdentifier) {
    return expression.prefix.name == argsFieldSource;
  }
  if (expression is PropertyAccess) {
    final target = expression.target;
    return target is SimpleIdentifier && target.name == argsFieldSource;
  }
  return false;
}

/// Classifies [value] -- the `(context) => Foo(...)`-shaped value of a
/// `Map<K, WidgetBuilder>` registry entry (a bottom sheet/dialog builder, or
/// a route) -- as one of the two CLI-managed forms, or returns `null` if
/// it's been hand-customized into something else, in which case it must be
/// left completely untouched:
///
/// - `(context) => Foo(...)` (or `(_) => Foo(...)`), every argument either
///   `locator<T>()` or the single-parameter inline cast
///   `ModalRoute.of(context)!.settings.arguments! as T`; or
/// - the two-statement block form that reads the cast once into a local
///   `args` record and forwards its fields: `(context) { final args =
///   ModalRoute.of(context)!.settings.arguments! as (...); return Foo(args.x,
///   ...); }`.
ManagedCall? classifyBuilderValue(FunctionExpression value) {
  final parameters = value.parameters?.parameters;
  if (parameters == null || parameters.length != 1) return null;
  final contextName = parameters.single.name?.lexeme;
  if (contextName == null) return null;

  final body = value.body;
  if (body is ExpressionFunctionBody) {
    final call = asConstructorCall(body.expression);
    if (call == null) return null;
    if (!argumentsAreManaged(
      call.argumentList,
      argsFieldSource: null,
      directContextName: contextName,
    )) {
      return null;
    }
    return call;
  }
  if (body is BlockFunctionBody) {
    final statements = body.block.statements;
    if (statements.length != 2) return null;
    final first = statements[0];
    final second = statements[1];
    if (first is! VariableDeclarationStatement) return null;
    final variables = first.variables.variables;
    if (variables.length != 1 || variables.single.name.lexeme != 'args') {
      return null;
    }
    final initializer = variables.single.initializer;
    if (initializer == null ||
        !isModalRouteArgsCast(initializer, contextName: contextName)) {
      return null;
    }
    if (second is! ReturnStatement) return null;
    final expression = second.expression;
    if (expression == null) return null;
    final call = asConstructorCall(expression);
    if (call == null) return null;
    if (!argumentsAreManaged(call.argumentList, argsFieldSource: 'args')) {
      return null;
    }
    return call;
  }
  return null;
}

/// Matches `ModalRoute.of(<contextName>)!.settings.arguments!` as the
/// expression side of an `as` cast.
bool isModalRouteArgsCast(
  Expression initializer, {
  required String contextName,
}) {
  if (initializer is! AsExpression) return false;
  var expression = initializer.expression;
  if (expression is! PostfixExpression || expression.operator.lexeme != '!') {
    return false;
  }
  expression = expression.operand;
  if (expression is! PropertyAccess ||
      expression.propertyName.name != 'arguments') {
    return false;
  }
  final settingsAccess = expression.target;
  if (settingsAccess is! PropertyAccess ||
      settingsAccess.propertyName.name != 'settings') {
    return false;
  }
  var modalRouteOf = settingsAccess.target;
  if (modalRouteOf is! PostfixExpression ||
      modalRouteOf.operator.lexeme != '!') {
    return false;
  }
  final invocation = modalRouteOf.operand;
  if (invocation is! MethodInvocation) return false;
  final target = invocation.target;
  if (target is! SimpleIdentifier || target.name != 'ModalRoute') return false;
  if (invocation.methodName.name != 'of') return false;
  final args = invocation.argumentList.arguments;
  if (args.length != 1) return false;
  final contextArg = args.single.argumentExpression;
  return contextArg is SimpleIdentifier && contextArg.name == contextName;
}

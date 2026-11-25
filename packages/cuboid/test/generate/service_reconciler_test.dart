import 'dart:io';

import 'package:cuboid/src/generate/service_reconciler.dart';
import 'package:test/test.dart';

void main() {
  test('no-change case leaves an already-correct entry untouched', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'FooService', 'class FooService {}');
    _writeLocator(root, registrations: [_zeroArgRegistration('FooService')]);
    final before = _locatorFile(root).readAsStringSync();
    final service = ServiceReconcilerService();

    final result = await service.reconcile(
      ReconcileServiceInput(projectRoot: root),
    );

    expect(result.changed, isEmpty);
    expect(result.unchanged, hasLength(1));
    expect(result.skipped, isEmpty);
    expect(_locatorFile(root).readAsStringSync(), before);
  });

  test('auto-wires a newly-required locator-sourceable parameter', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'BarService', 'class BarService {}');
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.bar);\n\n'
          '  final BarService bar;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/bar_service.dart';",
    );
    _writeLocator(
      root,
      registrations: [
        _zeroArgRegistration('BarService'),
        _zeroArgRegistration('FooService'),
      ],
    );
    final service = ServiceReconcilerService();

    final result = await service.reconcile(
      ReconcileServiceInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.serviceClassName, 'FooService');
    expect(result.changed.single.newText, contains('locator<BarService>()'));
    final contents = _locatorFile(root).readAsStringSync();
    expect(contents, contains('FooService(locator<BarService>())'));
  });

  test('drops a removed parameter from the regenerated registration', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'BarService', 'class BarService {}');
    _writeService(root, 'FooService', 'class FooService {}');
    _writeLocator(
      root,
      registrations: [
        _zeroArgRegistration('BarService'),
        '  locator.registerLazySingleton<FooService>('
            '() => FooService(locator<BarService>()));\n',
      ],
    );
    final service = ServiceReconcilerService();

    final result = await service.reconcile(
      ReconcileServiceInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.serviceClassName, 'FooService');
    expect(result.changed.single.newText, 'FooService()');
  });

  test('errors when a required parameter resolves but has no registration '
      '(missing registration)', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'BarService', 'class BarService {}');
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.bar);\n\n'
          '  final BarService bar;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/bar_service.dart';",
    );
    // BarService exists as a class, but is never registered.
    _writeLocator(root, registrations: [_zeroArgRegistration('FooService')]);
    final service = ServiceReconcilerService();

    await expectLater(
      service.reconcile(ReconcileServiceInput(projectRoot: root)),
      throwsA(
        isA<ReconcileServiceException>().having(
          (error) => error.message,
          'message',
          contains('no app.locator.dart registration resolves to BarService'),
        ),
      ),
    );
  });

  test('errors on an ambiguous registration without guessing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'BarService', 'class BarService {}');
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.bar);\n\n'
          '  final BarService bar;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/bar_service.dart';",
    );
    _writeLocator(
      root,
      registrations: [
        _zeroArgRegistration('BarService'),
        '  locator.registerFactory<BarService>(() => BarService());\n',
        _zeroArgRegistration('FooService'),
      ],
    );
    final service = ServiceReconcilerService();

    await expectLater(
      service.reconcile(ReconcileServiceInput(projectRoot: root)),
      throwsA(
        isA<ReconcileServiceException>().having(
          (error) => error.message,
          'message',
          contains('more than one'),
        ),
      ),
    );
  });

  test('errors on a circular dependency, naming the full cycle', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(
      root,
      'AService',
      'class AService {\n'
          '  AService(this.b);\n\n'
          '  final BService b;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/b_service.dart';",
    );
    _writeService(
      root,
      'BService',
      'class BService {\n'
          '  BService(this.a);\n\n'
          '  final AService a;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/a_service.dart';",
    );
    _writeLocator(
      root,
      registrations: [
        '  locator.registerLazySingleton<AService>('
            '() => AService(locator<BService>()));\n',
        '  locator.registerLazySingleton<BService>('
            '() => BService(locator<AService>()));\n',
      ],
    );
    final service = ServiceReconcilerService();

    await expectLater(
      service.reconcile(ReconcileServiceInput(projectRoot: root)),
      throwsA(
        isA<ReconcileServiceException>().having(
          (error) => error.message,
          'message',
          contains('circular dependency'),
        ),
      ),
    );
  });

  test('errors on a function-typed parameter rather than guessing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.onEvent);\n\n'
          '  final void Function() onEvent;\n'
          '}',
    );
    _writeLocator(root, registrations: [_zeroArgRegistration('FooService')]);
    final service = ServiceReconcilerService();

    await expectLater(
      service.reconcile(ReconcileServiceInput(projectRoot: root)),
      throwsA(
        isA<ReconcileServiceException>().having(
          (error) => error.message,
          'message',
          contains('callback/function-typed parameter'),
        ),
      ),
    );
  });

  test(
    'leaves a hand-customized registration entry untouched and reports it',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeService(root, 'FooService', 'class FooService {}');
      _writeLocator(
        root,
        registrations: [
          '  locator.registerLazySingleton<FooService>('
              "() => FooService()..debugLabel = 'custom');\n",
        ],
      );
      final before = _locatorFile(root).readAsStringSync();
      final service = ServiceReconcilerService();

      final result = await service.reconcile(
        ReconcileServiceInput(projectRoot: root),
      );

      expect(result.skipped, hasLength(1));
      expect(
        result.skipped.single.skippedReason,
        contains('not a CLI-managed shape'),
      );
      expect(_locatorFile(root).readAsStringSync(), before);
    },
  );

  test('targets a single service by name', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'BarService', 'class BarService {}');
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.bar);\n\n'
          '  final BarService bar;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/bar_service.dart';",
    );
    _writeLocator(
      root,
      registrations: [
        _zeroArgRegistration('BarService'),
        _zeroArgRegistration('FooService'),
      ],
    );
    final service = ServiceReconcilerService();

    final result = await service.reconcile(
      ReconcileServiceInput(projectRoot: root, name: 'foo'),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.serviceClassName, 'FooService');
  });

  test('a named target that was never registered is an error', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'FooService', 'class FooService {}');
    _writeLocator(root, registrations: [_zeroArgRegistration('FooService')]);
    final service = ServiceReconcilerService();

    await expectLater(
      service.reconcile(
        ReconcileServiceInput(projectRoot: root, name: 'missing'),
      ),
      throwsA(isA<ReconcileServiceException>()),
    );
  });

  test('dry-run reports the plan and writes nothing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'BarService', 'class BarService {}');
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.bar);\n\n'
          '  final BarService bar;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/bar_service.dart';",
    );
    _writeLocator(
      root,
      registrations: [
        _zeroArgRegistration('BarService'),
        _zeroArgRegistration('FooService'),
      ],
    );
    final before = _locatorFile(root).readAsStringSync();
    final service = ServiceReconcilerService();

    final result = await service.reconcile(
      ReconcileServiceInput(projectRoot: root, dryRun: true),
    );

    expect(result.dryRun, isTrue);
    expect(result.changed, hasLength(1));
    expect(_locatorFile(root).readAsStringSync(), before);
  });

  test('running twice in a row produces no further changes (idempotency after '
      'auto-wiring)', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(root, 'BarService', 'class BarService {}');
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.bar);\n\n'
          '  final BarService bar;\n'
          '}',
      extraImport: "import 'package:test_app/core/services/bar_service.dart';",
    );
    _writeLocator(
      root,
      registrations: [
        _zeroArgRegistration('BarService'),
        _zeroArgRegistration('FooService'),
      ],
    );
    final service = ServiceReconcilerService();

    final first = await service.reconcile(
      ReconcileServiceInput(projectRoot: root),
    );
    expect(first.changed, hasLength(1));

    final second = await service.reconcile(
      ReconcileServiceInput(projectRoot: root),
    );
    expect(second.changed, isEmpty);
    expect(second.unchanged, hasLength(2));
  });

  test('wires a third-party package type registered in the locator (e.g. a '
      'SharedPreferences-style class)', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeService(
      root,
      'FooService',
      'class FooService {\n'
          '  FooService(this.prefs);\n\n'
          '  final SharedPreferences prefs;\n'
          '}',
      extraImport:
          "import 'package:shared_preferences/shared_preferences.dart';",
    );
    _writeLocator(
      root,
      extraImports:
          "import 'package:shared_preferences/shared_preferences.dart';\n",
      registrations: [
        _zeroArgRegistration('SharedPreferences'),
        _zeroArgRegistration('FooService'),
      ],
    );
    final service = ServiceReconcilerService();

    final result = await service.reconcile(
      ReconcileServiceInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.serviceClassName, 'FooService');
    expect(
      result.changed.single.newText,
      contains('locator<SharedPreferences>()'),
    );
    // The SharedPreferences registration itself has no project-local
    // source file to inspect, so it's left untouched and reported.
    expect(result.skipped, hasLength(1));
    expect(result.skipped.single.serviceClassName, 'SharedPreferences');
  });
}

Directory _projectRoot() {
  final root = Directory.systemTemp.createTempSync(
    'cuboid_generate_service_test_',
  );
  File('${root.path}/pubspec.yaml').writeAsStringSync('name: test_app\n');
  return root;
}

void _writeFile(Directory root, String relativePath, String contents) {
  final file = File('${root.path}/$relativePath');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(contents);
}

String _snakeCase(String value) {
  return value
      .replaceAllMapped(RegExp(r'([a-z0-9])([A-Z])'), (m) => '${m[1]}_${m[2]}')
      .replaceAllMapped(
        RegExp(r'([A-Z]+)([A-Z][a-z])'),
        (m) => '${m[1]}_${m[2]}',
      )
      .toLowerCase();
}

void _writeService(
  Directory root,
  String className,
  String classBody, {
  String extraImport = '',
}) {
  _writeFile(
    root,
    'lib/core/services/${_snakeCase(className)}.dart',
    '${extraImport.isEmpty ? '' : '$extraImport\n'}$classBody\n',
  );
}

String _zeroArgRegistration(String className) =>
    '  locator.registerLazySingleton<$className>(() => $className());\n';

void _writeLocator(
  Directory root, {
  String extraImports = '',
  required List<String> registrations,
}) {
  final imports = StringBuffer();
  for (final className in RegExp(
    r'<(\w+)>',
  ).allMatches(registrations.join()).map((m) => m.group(1)!).toSet()) {
    imports.writeln(
      "import 'package:test_app/core/services/${_snakeCase(className)}.dart';",
    );
  }
  _writeFile(
    root,
    'lib/app/app.locator.dart',
    "import 'package:get_it/get_it.dart';\n"
        '$extraImports'
        '$imports'
        '// @cuboid-import\n\n'
        'final locator = GetIt.instance;\n\n'
        'Future<void> setupLocator() async {\n'
        '${registrations.join()}'
        '  // @cuboid-service\n'
        '}\n',
  );
}

File _locatorFile(Directory root) =>
    File('${root.path}/lib/app/app.locator.dart');

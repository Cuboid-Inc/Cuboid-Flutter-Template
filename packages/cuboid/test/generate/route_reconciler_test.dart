import 'dart:io';

import 'package:cuboid/src/generate/route_reconciler.dart';
import 'package:test/test.dart';

void main() {
  test('no-change case leaves an already-correct entry untouched', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeView(root, 'const ItemDetailView({super.key});');
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final before = _routerFile(root).readAsStringSync();
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );

    expect(result.changed, isEmpty);
    expect(result.unchanged, hasLength(1));
    expect(result.skipped, isEmpty);
    expect(_routerFile(root).readAsStringSync(), before);
  });

  test('wires a locator-sourceable positional parameter', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices: _registration('FooService'),
    );
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.newText, contains('locator<FooService>()'));
    final contents = _routerFile(root).readAsStringSync();
    expect(contents, contains('ItemDetailView(foo: locator<FooService>())'));
    expect(
      contents,
      contains("import 'package:test_app/app/app.locator.dart';"),
    );
  });

  test('wires a locator-sourceable named parameter', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices: _registration('FooService'),
    );
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );

    expect(
      result.changed.single.newText,
      contains('foo: locator<FooService>()'),
    );
  });

  test(
    'wires a single unsourceable parameter as an inline context cast',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeView(
        root,
        'const ItemDetailView({super.key, required this.itemId});\n\n'
        '  final String itemId;',
      );
      _writeRouter(root, entry: '(_) => const ItemDetailView(),');
      final service = ViewReconcilerService();

      final result = await service.reconcile(
        ReconcileViewInput(projectRoot: root),
      );

      expect(result.changed, hasLength(1));
      final newText = result.changed.single.newText;
      expect(newText, contains('(context) =>'));
      expect(
        newText,
        contains('ModalRoute.of(context)!.settings.arguments! as String'),
      );
    },
  );

  test(
    'wires two or more unsourceable parameters as an anonymous record',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeView(
        root,
        'const ItemDetailView({\n'
        '    super.key,\n'
        '    required this.itemId,\n'
        '    required this.quantity,\n'
        '  });\n\n'
        '  final String itemId;\n'
        '  final int quantity;',
      );
      _writeRouter(root, entry: '(_) => const ItemDetailView(),');
      final service = ViewReconcilerService();

      final result = await service.reconcile(
        ReconcileViewInput(projectRoot: root),
      );

      final newText = result.changed.single.newText;
      expect(newText, contains('as ({String itemId, int quantity})'));
      expect(newText, contains('args.itemId'));
      expect(newText, contains('args.quantity'));
    },
  );

  test('drops a removed parameter from the regenerated call', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices: _registration('FooService'),
    );
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeRouter(
      root,
      entry: '(_) => ItemDetailView(foo: locator<FooService>()),',
      extraImport: _markedLocatorImport,
    );

    // The view is hand-edited to no longer take `foo` at all.
    _writeView(root, 'const ItemDetailView({super.key});');
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.newText, '(_) => const ItemDetailView()');
    final contents = _routerFile(root).readAsStringSync();
    expect(contents, isNot(contains('locator<FooService>()')));
    expect(
      contents,
      isNot(contains("import 'package:test_app/app/app.locator.dart';")),
    );
  });

  test('removes the marked locator import once reconciliation makes it '
      'unused (round trip)', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    final first = await service.reconcile(
      ReconcileViewInput(projectRoot: root, name: 'item_detail'),
    );
    expect(first.changed, hasLength(1));

    _writeView(root, 'const ItemDetailView({super.key});');
    final second = await service.reconcile(
      ReconcileViewInput(projectRoot: root, name: 'item_detail'),
    );
    expect(second.changed, hasLength(1));
    expect(
      _routerFile(root).readAsStringSync(),
      isNot(contains('@cuboid-generate-import')),
    );
  });

  test(
    'never removes a developer-added locator import lacking the marker',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeView(root, 'const ItemDetailView({super.key});');
      _writeRouter(
        root,
        entry: '(_) => const ItemDetailView(),',
        extraImport: "import 'package:test_app/app/app.locator.dart';",
      );
      final before = _routerFile(root).readAsStringSync();
      final service = ViewReconcilerService();

      final result = await service.reconcile(
        ReconcileViewInput(projectRoot: root),
      );

      expect(result.changed, isEmpty);
      expect(_routerFile(root).readAsStringSync(), before);
    },
  );

  test('dry-run reports the plan and writes nothing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final before = _routerFile(root).readAsStringSync();
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root, dryRun: true),
    );

    expect(result.dryRun, isTrue);
    expect(result.changed, hasLength(1));
    expect(
      result.changed.single.newText,
      contains('ModalRoute.of(context)!.settings.arguments! as String'),
    );
    expect(_routerFile(root).readAsStringSync(), before);
  });

  test('running twice in a row produces no further changes', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices: _registration('FooService'),
    );
    _writeView(
      root,
      'const ItemDetailView({\n'
      '    super.key,\n'
      '    required this.itemId,\n'
      '    required this.quantity,\n'
      '    required this.foo,\n'
      '  });\n\n'
      '  final String itemId;\n'
      '  final int quantity;\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    final first = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );
    expect(first.changed, hasLength(1));

    final second = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );
    expect(second.changed, isEmpty);
    expect(second.unchanged, hasLength(1));
  });

  test(
    'refuses a parameter whose type participates in a locator cycle',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeFile(
        root,
        'lib/core/services/a_service.dart',
        "import 'package:test_app/core/services/b_service.dart';\n\n"
            'class AService {\n'
            '  AService(this.b);\n'
            '  final BService b;\n'
            '}\n',
      );
      _writeFile(
        root,
        'lib/core/services/b_service.dart',
        "import 'package:test_app/core/services/a_service.dart';\n\n"
            'class BService {\n'
            '  BService(this.a);\n'
            '  final AService a;\n'
            '}\n',
      );
      _writeLocator(
        root,
        extraImports:
            "import 'package:test_app/core/services/a_service.dart';\n"
            "import 'package:test_app/core/services/b_service.dart';\n",
        extraServices:
            '  locator.registerLazySingleton<AService>('
            '() => AService(locator<BService>()));\n'
            '  locator.registerLazySingleton<BService>('
            '() => BService(locator<AService>()));\n',
      );
      _writeView(
        root,
        'const ItemDetailView({super.key, required this.a});\n\n'
        '  final AService a;',
        extraImport: "import 'package:test_app/core/services/a_service.dart';",
      );
      _writeRouter(root, entry: '(_) => const ItemDetailView(),');
      final service = ViewReconcilerService();

      await expectLater(
        service.reconcile(ReconcileViewInput(projectRoot: root)),
        throwsA(
          isA<ReconcileViewException>().having(
            (error) => error.message,
            'message',
            contains('circular dependency'),
          ),
        ),
      );
    },
  );

  test('refuses an ambiguous locator match without guessing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices:
          '${_registration('FooService')}'
          '  locator.registerFactory<FooService>(() => FooService());\n',
    );
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    await expectLater(
      service.reconcile(ReconcileViewInput(projectRoot: root)),
      throwsA(
        isA<ReconcileViewException>().having(
          (error) => error.message,
          'message',
          contains('more than one'),
        ),
      ),
    );
  });

  test(
    'leaves a hand-customized registration entry untouched and reports it',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeView(root, 'const ItemDetailView({super.key});');
      _writeRouter(
        root,
        entry:
            '(context) {\n'
            "    debugPrint('showing a view');\n"
            '    return const ItemDetailView();\n'
            '  },',
      );
      final before = _routerFile(root).readAsStringSync();
      final service = ViewReconcilerService();

      final result = await service.reconcile(
        ReconcileViewInput(projectRoot: root),
      );

      expect(result.skipped, hasLength(1));
      expect(
        result.skipped.single.skippedReason,
        contains('not a CLI-managed shape'),
      );
      expect(_routerFile(root).readAsStringSync(), before);
    },
  );

  test('targets a single view by name', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root, name: 'item_detail'),
    );

    expect(result.changed, hasLength(1));
  });

  test('a named target that was never created is an error', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeView(root, 'const ItemDetailView({super.key});');
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    await expectLater(
      service.reconcile(
        ReconcileViewInput(projectRoot: root, name: 'missing_view'),
      ),
      throwsA(isA<ReconcileViewException>()),
    );
  });

  test('reconciles a view that lives inside a feature folder', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices: _registration('FooService'),
    );
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
      feature: 'item_detail',
    );
    _writeRouter(
      root,
      entry: '(_) => const ItemDetailView(),',
      featureScoped: true,
    );
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.newText, contains('locator<FooService>()'));
  });

  test('wires a third-party package type registered in the locator (e.g. a '
      'SharedPreferences-style class)', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeLocator(
      root,
      extraImports:
          "import 'package:shared_preferences/shared_preferences.dart';\n",
      extraServices: _registration('SharedPreferences'),
    );
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.prefs});\n\n'
      '  final SharedPreferences prefs;',
      extraImport:
          "import 'package:shared_preferences/shared_preferences.dart';",
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final service = ViewReconcilerService();

    final result = await service.reconcile(
      ReconcileViewInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(
      result.changed.single.newText,
      contains('locator<SharedPreferences>()'),
    );
  });

  test('errors on a prefixed type reference rather than guessing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeView(
      root,
      'const ItemDetailView({super.key, required this.foo});\n\n'
      '  final services.FooService foo;',
      extraImport:
          "import 'package:test_app/core/services/foo_service.dart' as services;",
    );
    _writeRouter(root, entry: '(_) => const ItemDetailView(),');
    final before = _routerFile(root).readAsStringSync();
    final service = ViewReconcilerService();

    await expectLater(
      service.reconcile(ReconcileViewInput(projectRoot: root)),
      throwsA(
        isA<ReconcileViewException>().having(
          (error) => error.message,
          'message',
          contains('prefixed reference'),
        ),
      ),
    );
    expect(_routerFile(root).readAsStringSync(), before);
  });
}

Directory _projectRoot() {
  final root = Directory.systemTemp.createTempSync(
    'cuboid_generate_view_test_',
  );
  File('${root.path}/pubspec.yaml').writeAsStringSync('name: test_app\n');
  return root;
}

void _writeFile(Directory root, String relativePath, String contents) {
  final file = File('${root.path}/$relativePath');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(contents);
}

void _writeFooService(Directory root) {
  _writeFile(
    root,
    'lib/core/services/foo_service.dart',
    'class FooService {}\n',
  );
}

String _registration(String className) =>
    '  locator.registerLazySingleton<$className>(() => $className());\n';

void _writeLocator(
  Directory root, {
  String extraImports = '',
  String extraServices = '',
}) {
  _writeFile(
    root,
    'lib/app/app.locator.dart',
    "import 'package:get_it/get_it.dart';\n"
        '$extraImports'
        '// @cuboid-import\n\n'
        'final locator = GetIt.instance;\n\n'
        'Future<void> setupLocator() async {\n'
        '$extraServices'
        '  // @cuboid-service\n'
        '}\n',
  );
}

const _markedLocatorImport =
    "import 'package:test_app/app/app.locator.dart'; // @cuboid-generate-import";

void _writeRouter(
  Directory root, {
  required String entry,
  String extraImport = '',
  bool featureScoped = false,
}) {
  final viewImportPath = featureScoped
      ? 'package:test_app/features/item_detail/ui/item_detail_view.dart'
      : 'package:test_app/shared/views/item_detail_view.dart';
  _writeFile(
    root,
    'lib/app/app.router.dart',
    "import 'package:cuboid_flutter/cuboid_flutter.dart';\n"
        "import 'package:flutter/material.dart';\n"
        "import '$viewImportPath';\n"
        '${extraImport.isEmpty ? '' : '$extraImport\n'}'
        '// @cuboid-import\n\n'
        'class Routes {\n'
        "  static const itemDetailView = '/item-detail-view';\n"
        '  // @cuboid-route-const\n'
        '}\n\n'
        'final Map<String, WidgetBuilder> appRoutes = {\n'
        '  Routes.itemDetailView: $entry\n'
        '  // @cuboid-route\n'
        '};\n\n'
        'Route<dynamic>? onGenerateRoute(RouteSettings settings) {\n'
        '  final builder = appRoutes[settings.name];\n'
        '  if (builder == null) return null;\n'
        '  return CuboidPageRoute<dynamic>(builder: builder, settings: settings);\n'
        '}\n',
  );
}

void _writeView(
  Directory root,
  String ctorAndFields, {
  String extraImport = '',
  String? feature,
}) {
  final path = feature == null
      ? 'lib/shared/views/item_detail_view.dart'
      : 'lib/features/$feature/ui/item_detail_view.dart';
  _writeFile(
    root,
    path,
    "import 'package:flutter/widgets.dart';\n"
    '${extraImport.isEmpty ? '' : '$extraImport\n'}\n'
    'class ItemDetailView extends StatelessWidget {\n'
    '  $ctorAndFields\n\n'
    '  @override\n'
    '  Widget build(BuildContext context) => const SizedBox();\n'
    '}\n',
  );
}

File _routerFile(Directory root) =>
    File('${root.path}/lib/app/app.router.dart');

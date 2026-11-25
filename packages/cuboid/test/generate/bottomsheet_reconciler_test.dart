import 'dart:io';

import 'package:cuboid/src/generate/bottomsheet_reconciler.dart';
import 'package:test/test.dart';

void main() {
  test('no-change case leaves an already-correct entry untouched', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(root, 'const ItemDetailSheet({super.key});');
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final before = _bottomSheetsFile(root).readAsStringSync();
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, isEmpty);
    expect(result.unchanged, hasLength(1));
    expect(result.skipped, isEmpty);
    expect(_bottomSheetsFile(root).readAsStringSync(), before);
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
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.newText, contains('locator<FooService>()'));
    final contents = _bottomSheetsFile(root).readAsStringSync();
    expect(contents, contains('ItemDetailSheet(foo: locator<FooService>())'));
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
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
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
      _writeSheet(
        root,
        'const ItemDetailSheet({super.key, required this.itemId});\n\n'
        '  final String itemId;',
      );
      _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
      final service = BottomSheetReconcilerService();

      final result = await service.reconcile(
        ReconcileBottomSheetInput(projectRoot: root),
      );

      expect(result.changed, hasLength(1));
      expect(result.serviceBumped, isTrue);
      final newText = result.changed.single.newText;
      expect(newText, contains('(context) =>'));
      expect(
        newText,
        contains('ModalRoute.of(context)!.settings.arguments! as String'),
      );
      final serviceContents = _serviceFile(root).readAsStringSync();
      expect(
        serviceContents,
        contains('show<TModel, TResult>({Object? args})'),
      );
      expect(
        serviceContents,
        contains(
          'routeSettings: args == null ? null : RouteSettings(arguments: args)',
        ),
      );
    },
  );

  test(
    'wires two or more unsourceable parameters as an anonymous record',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeSheet(
        root,
        'const ItemDetailSheet({\n'
        '    super.key,\n'
        '    required this.itemId,\n'
        '    required this.quantity,\n'
        '  });\n\n'
        '  final String itemId;\n'
        '  final int quantity;',
      );
      _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
      final service = BottomSheetReconcilerService();

      final result = await service.reconcile(
        ReconcileBottomSheetInput(projectRoot: root),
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
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeBottomSheets(
      root,
      entry: '(_) => ItemDetailSheet(foo: locator<FooService>()),',
      extraImport: _markedLocatorImport,
    );

    // The sheet is hand-edited to no longer take `foo` at all.
    _writeSheet(root, 'const ItemDetailSheet({super.key});');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.newText, '(_) => const ItemDetailSheet()');
    final contents = _bottomSheetsFile(root).readAsStringSync();
    expect(contents, isNot(contains('locator<FooService>()')));
    expect(
      contents,
      isNot(contains("import 'package:test_app/app/app.locator.dart';")),
    );
  });

  test('removes the marked locator import once reconciliation makes it unused '
      '(round trip)', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final first = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root, name: 'item_detail'),
    );
    expect(first.changed, hasLength(1));

    // Reset back to a sheet with no required params at all, so the next
    // run finds nothing left that needs locator<T>().
    _writeSheet(root, 'const ItemDetailSheet({super.key});');
    final second = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root, name: 'item_detail'),
    );
    expect(second.changed, hasLength(1));
    expect(
      _bottomSheetsFile(root).readAsStringSync(),
      isNot(contains('@cuboid-generate-import')),
    );
  });

  test(
    'never removes a developer-added locator import lacking the marker',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      // No current sheet needs locator sourcing, but a developer has
      // hand-added the same import for their own reasons, with no marker.
      _writeSheet(root, 'const ItemDetailSheet({super.key});');
      _writeBottomSheets(
        root,
        entry: '(_) => const ItemDetailSheet(),',
        extraImport: "import 'package:test_app/app/app.locator.dart';",
      );
      final before = _bottomSheetsFile(root).readAsStringSync();
      final service = BottomSheetReconcilerService();

      final result = await service.reconcile(
        ReconcileBottomSheetInput(projectRoot: root),
      );

      expect(result.changed, isEmpty);
      expect(_bottomSheetsFile(root).readAsStringSync(), before);
    },
  );

  test(
    're-sources a parameter whose type changed from locator to context',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeFooService(root);
      _writeLocator(
        root,
        extraImports:
            "import 'package:test_app/core/services/foo_service.dart';\n",
        extraServices: _registration('FooService'),
      );
      _writeSheet(
        root,
        'const ItemDetailSheet({super.key, required this.value});\n\n'
        '  final FooService value;',
        extraImport:
            "import 'package:test_app/core/services/foo_service.dart';",
      );
      _writeBottomSheets(
        root,
        entry: '(_) => ItemDetailSheet(value: locator<FooService>()),',
      );

      // Hand-edited to take a plain String instead.
      _writeSheet(
        root,
        'const ItemDetailSheet({super.key, required this.value});\n\n'
        '  final String value;',
      );
      final service = BottomSheetReconcilerService();

      final result = await service.reconcile(
        ReconcileBottomSheetInput(projectRoot: root),
      );

      expect(result.changed, hasLength(1));
      expect(
        result.changed.single.newText,
        contains('ModalRoute.of(context)!.settings.arguments! as String'),
      );
    },
  );

  test('handles a multi-line, wrapped constructor declaration', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices: _registration('FooService'),
    );
    _writeSheet(
      root,
      'const ItemDetailSheet({\n'
      '    super.key,\n'
      '    required this.itemId,\n'
      '    required this.foo,\n'
      '  });\n\n'
      '  final String itemId;\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    final newText = result.changed.single.newText;
    expect(newText, contains('locator<FooService>()'));
    expect(
      newText,
      contains('ModalRoute.of(context)!.settings.arguments! as String'),
    );
  });

  test('dry-run reports the plan and writes nothing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final beforeSheets = _bottomSheetsFile(root).readAsStringSync();
    final beforeService = _serviceFile(root).readAsStringSync();
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root, dryRun: true),
    );

    expect(result.dryRun, isTrue);
    expect(result.changed, hasLength(1));
    expect(
      result.changed.single.newText,
      contains('ModalRoute.of(context)!.settings.arguments! as String'),
    );
    expect(_bottomSheetsFile(root).readAsStringSync(), beforeSheets);
    expect(_serviceFile(root).readAsStringSync(), beforeService);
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
    _writeSheet(
      root,
      'const ItemDetailSheet({\n'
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
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final first = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );
    expect(first.changed, hasLength(1));

    final second = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );
    expect(second.changed, isEmpty);
    expect(second.unchanged, hasLength(1));
    expect(second.serviceBumped, isFalse);
  });

  test('refuses a parameter whose type participates in a locator cycle', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFile(
      root,
      'lib/core/services/foo_service.dart',
      "import 'package:test_app/core/services/bar_service.dart';\n\n"
          'class FooService {\n'
          '  FooService(this.bar);\n'
          '  final BarService bar;\n'
          '}\n',
    );
    _writeFile(
      root,
      'lib/core/services/bar_service.dart',
      "import 'package:test_app/core/services/foo_service.dart';\n\n"
          'class BarService {\n'
          '  BarService(this.foo);\n'
          '  final FooService foo;\n'
          '}\n',
    );
    _writeLocator(
      root,
      extraImports:
          "import 'package:test_app/core/services/bar_service.dart';\n"
          "import 'package:test_app/core/services/foo_service.dart';\n",
      extraServices:
          '  locator.registerLazySingleton<BarService>(() => BarService(locator<FooService>()));\n'
          '  locator.registerLazySingleton<FooService>(() => FooService(locator<BarService>()));\n',
    );
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(ReconcileBottomSheetInput(projectRoot: root)),
      throwsA(
        isA<ReconcileBottomSheetException>().having(
          (error) => error.message,
          'message',
          contains('circular dependency'),
        ),
      ),
    );
    expect(
      _bottomSheetsFile(root).readAsStringSync(),
      contains('(_) => const ItemDetailSheet(),'),
    );
  });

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
          '  locator.registerLazySingleton<FooService>(() => FooService());\n',
    );
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/foo_service.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(ReconcileBottomSheetInput(projectRoot: root)),
      throwsA(
        isA<ReconcileBottomSheetException>().having(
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
      _writeSheet(
        root,
        'const ItemDetailSheet({super.key, required this.whatever});\n\n  final int whatever;',
      );
      _writeBottomSheets(
        root,
        entry:
            '(context) => ItemDetailSheet(whatever: someCustomThing(context)),',
      );
      final before = _bottomSheetsFile(root).readAsStringSync();
      final service = BottomSheetReconcilerService();

      final result = await service.reconcile(
        ReconcileBottomSheetInput(projectRoot: root),
      );

      expect(result.skipped, hasLength(1));
      expect(result.changed, isEmpty);
      expect(_bottomSheetsFile(root).readAsStringSync(), before);
    },
  );

  test('targets a single bottom sheet by name', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root, name: 'item_detail'),
    );

    expect(result.changed, hasLength(1));
  });

  test('a named target that was never created is an error', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(root, 'const ItemDetailSheet({super.key});');
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(
        ReconcileBottomSheetInput(projectRoot: root, name: 'missing_sheet'),
      ),
      throwsA(isA<ReconcileBottomSheetException>()),
    );
  });

  test('refuses to bump a customized BottomSheetService automatically', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    _writeFile(
      root,
      'lib/core/services/bottom_sheet_service.dart',
      'class BottomSheetService {\n'
          '  Future<TResult?> show<TModel, TResult>(int somethingCustom) async => null;\n'
          '}\n',
    );
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(ReconcileBottomSheetInput(projectRoot: root)),
      throwsA(
        isA<ReconcileBottomSheetException>().having(
          (error) => error.message,
          'message',
          contains('customized'),
        ),
      ),
    );
  });

  test('does not re-bump BottomSheetService once it already has args', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeBottomSheets(
      root,
      entry:
          '(context) => ItemDetailSheet(itemId: ModalRoute.of(context)!.settings.arguments! as String),',
    );
    _writeBumpedService(root);
    final beforeService = _serviceFile(root).readAsStringSync();
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.serviceBumped, isFalse);
    expect(result.unchanged, hasLength(1));
    expect(_serviceFile(root).readAsStringSync(), beforeService);
  });

  test('refuses to overwrite a BottomSheetService.show with the original '
      'signature but a hand-customized body', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    // Same `show<TModel, TResult>()` signature as the original generated
    // shape, but a materially different body -- must not be mistaken for
    // the original shape and blindly overwritten.
    _writeFile(
      root,
      'lib/core/services/bottom_sheet_service.dart',
      'class BottomSheetService {\n'
          '  Future<TResult?> show<TModel, TResult>() {\n'
          "    debugPrint('showing a bottom sheet');\n"
          '    final builder = cuboidBottomSheetBuilders[TModel]!;\n'
          '    final context = NavigationService.navigatorKey.currentContext!;\n'
          '    return showModalBottomSheet<TResult>(context: context, builder: builder);\n'
          '  }\n'
          '}\n',
    );
    final beforeService = _serviceFile(root).readAsStringSync();
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(ReconcileBottomSheetInput(projectRoot: root)),
      throwsA(
        isA<ReconcileBottomSheetException>().having(
          (error) => error.message,
          'message',
          contains('customized'),
        ),
      ),
    );
    expect(_serviceFile(root).readAsStringSync(), beforeService);
  });

  test(
    'wires a parameter typed via a relative import to a registered service',
    () async {
      final root = _projectRoot();
      addTearDown(() => root.deleteSync(recursive: true));
      _writeFooService(root);
      _writeLocator(
        root,
        extraImports:
            "import 'package:test_app/core/services/foo_service.dart';\n",
        extraServices: _registration('FooService'),
      );
      _writeSheet(
        root,
        'const ItemDetailSheet({super.key, required this.foo});\n\n'
        '  final FooService foo;',
        extraImport: "import '../../../core/services/foo_service.dart';",
      );
      _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
      final service = BottomSheetReconcilerService();

      final result = await service.reconcile(
        ReconcileBottomSheetInput(projectRoot: root),
      );

      expect(result.changed, hasLength(1));
      expect(result.changed.single.newText, contains('locator<FooService>()'));
    },
  );

  test('wires a parameter typed via a relative import that resolves but is '
      'not registered as runtime args', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    // No app.locator.dart registration for FooService at all.
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import '../../../core/services/foo_service.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(
      result.changed.single.newText,
      contains('ModalRoute.of(context)!.settings.arguments! as FooService'),
    );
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
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.prefs});\n\n'
      '  final SharedPreferences prefs;',
      extraImport:
          "import 'package:shared_preferences/shared_preferences.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(
      result.changed.single.newText,
      contains('locator<SharedPreferences>()'),
    );
  });

  test('falls back to runtime args for a third-party package type the locator '
      'does not import, even if a registration shares its bare name', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeLocator(
      root,
      extraImports: "import 'package:other_pkg/other.dart';\n",
      extraServices: _registration('SharedPreferences'),
    );
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.prefs});\n\n'
      '  final SharedPreferences prefs;',
      extraImport:
          "import 'package:shared_preferences/shared_preferences.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(
      result.changed.single.newText,
      contains(
        'ModalRoute.of(context)!.settings.arguments! as SharedPreferences',
      ),
    );
  });

  test('treats a bare dart:core type with no registration lookup as runtime '
      'args (SDK classification)', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeLocator(root);
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.itemId});\n\n'
      '  final String itemId;',
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(
      result.changed.single.newText,
      contains('ModalRoute.of(context)!.settings.arguments! as String'),
    );
  });

  test('errors on a prefixed type reference rather than guessing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final services.FooService foo;',
      extraImport:
          "import 'package:test_app/core/services/foo_service.dart' as services;",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final before = _bottomSheetsFile(root).readAsStringSync();
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(ReconcileBottomSheetInput(projectRoot: root)),
      throwsA(
        isA<ReconcileBottomSheetException>().having(
          (error) => error.message,
          'message',
          contains('prefixed reference'),
        ),
      ),
    );
    expect(_bottomSheetsFile(root).readAsStringSync(), before);
  });

  test('errors on a barrel re-export rather than guessing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeFile(
      root,
      'lib/core/services/services.dart',
      "export 'package:test_app/core/services/foo_service.dart';\n",
    );
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final FooService foo;',
      extraImport: "import 'package:test_app/core/services/services.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final before = _bottomSheetsFile(root).readAsStringSync();
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(ReconcileBottomSheetInput(projectRoot: root)),
      throwsA(
        isA<ReconcileBottomSheetException>().having(
          (error) => error.message,
          'message',
          contains('re-exported'),
        ),
      ),
    );
    expect(_bottomSheetsFile(root).readAsStringSync(), before);
  });

  test('errors on a type alias rather than guessing', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    _writeFooService(root);
    _writeFile(
      root,
      'lib/core/services/foo_alias.dart',
      "import 'package:test_app/core/services/foo_service.dart';\n\n"
          'typedef Foo = FooService;\n',
    );
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final Foo foo;',
      extraImport: "import 'package:test_app/core/services/foo_alias.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final before = _bottomSheetsFile(root).readAsStringSync();
    final service = BottomSheetReconcilerService();

    await expectLater(
      service.reconcile(ReconcileBottomSheetInput(projectRoot: root)),
      throwsA(
        isA<ReconcileBottomSheetException>().having(
          (error) => error.message,
          'message',
          contains('typedef'),
        ),
      ),
    );
    expect(_bottomSheetsFile(root).readAsStringSync(), before);
  });

  test('never matches a sheet parameter against an unrelated locator '
      'registration that merely shares its class name', () async {
    final root = _projectRoot();
    addTearDown(() => root.deleteSync(recursive: true));
    // Two distinct `Foo` classes in two different files.
    _writeFile(root, 'lib/core/services/a/foo.dart', 'class Foo {}\n');
    _writeFile(root, 'lib/core/services/b/foo.dart', 'class Foo {}\n');
    _writeLocator(
      root,
      extraImports: "import 'package:test_app/core/services/b/foo.dart';\n",
      extraServices: _registration('Foo'),
    );
    _writeSheet(
      root,
      'const ItemDetailSheet({super.key, required this.foo});\n\n'
      '  final Foo foo;',
      extraImport: "import 'package:test_app/core/services/a/foo.dart';",
    );
    _writeBottomSheets(root, entry: '(_) => const ItemDetailSheet(),');
    final service = BottomSheetReconcilerService();

    final result = await service.reconcile(
      ReconcileBottomSheetInput(projectRoot: root),
    );

    expect(result.changed, hasLength(1));
    expect(result.changed.single.newText, isNot(contains('locator<Foo>()')));
    expect(
      result.changed.single.newText,
      contains('ModalRoute.of(context)!.settings.arguments! as Foo'),
    );
  });
}

Directory _projectRoot() {
  final root = Directory.systemTemp.createTempSync(
    'cuboid_generate_bottomsheet_test_',
  );
  File('${root.path}/pubspec.yaml').writeAsStringSync('name: test_app\n');
  _writeService(root);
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

void _writeBottomSheets(
  Directory root, {
  required String entry,
  String extraImport = '',
}) {
  _writeFile(
    root,
    'lib/app/app.bottomsheets.dart',
    "import 'package:flutter/material.dart';\n"
        "import 'package:test_app/shared/bottom_sheets/item_detail/item_detail_sheet.dart';\n"
        "import 'package:test_app/shared/bottom_sheets/item_detail/item_detail_sheet_model.dart';\n"
        '${extraImport.isEmpty ? '' : '$extraImport\n'}'
        '// @cuboid-import\n\n'
        'final Map<Type, WidgetBuilder> cuboidBottomSheetBuilders = {\n'
        '  ItemDetailSheetModel: $entry\n'
        '  // @cuboid-bottom-sheet\n'
        '};\n',
  );
}

void _writeSheet(
  Directory root,
  String ctorAndFields, {
  String extraImport = '',
}) {
  _writeFile(
    root,
    'lib/shared/bottom_sheets/item_detail/item_detail_sheet_model.dart',
    'class ItemDetailSheetModel {}\n',
  );
  _writeFile(
    root,
    'lib/shared/bottom_sheets/item_detail/item_detail_sheet.dart',
    "import 'package:flutter/widgets.dart';\n"
        '${extraImport.isEmpty ? '' : '$extraImport\n'}\n'
        'class ItemDetailSheet extends StatelessWidget {\n'
        '  $ctorAndFields\n\n'
        '  @override\n'
        '  Widget build(BuildContext context) => const SizedBox();\n'
        '}\n',
  );
}

void _writeService(Directory root) {
  _writeFile(
    root,
    'lib/core/services/bottom_sheet_service.dart',
    "import 'package:test_app/app/app.bottomsheets.dart';\n"
        "import 'package:test_app/core/services/navigation_service.dart';\n"
        "import 'package:flutter/material.dart';\n\n"
        'class BottomSheetService {\n'
        '  Future<TResult?> show<TModel, TResult>() {\n'
        '    final builder = cuboidBottomSheetBuilders[TModel];\n'
        '    if (builder == null) {\n'
        "      throw StateError('No bottom sheet registered for \$TModel.');\n"
        '    }\n'
        '    final context = NavigationService.navigatorKey.currentContext;\n'
        '    if (context == null) {\n'
        "      throw StateError('BottomSheetService used before a Navigator exists.');\n"
        '    }\n'
        '    return showModalBottomSheet<TResult>(context: context, builder: builder);\n'
        '  }\n'
        '}\n',
  );
}

void _writeBumpedService(Directory root) {
  _writeFile(
    root,
    'lib/core/services/bottom_sheet_service.dart',
    "import 'package:test_app/app/app.bottomsheets.dart';\n"
        "import 'package:test_app/core/services/navigation_service.dart';\n"
        "import 'package:flutter/material.dart';\n\n"
        'class BottomSheetService {\n'
        '  Future<TResult?> show<TModel, TResult>({Object? args}) {\n'
        '    final builder = cuboidBottomSheetBuilders[TModel];\n'
        '    if (builder == null) {\n'
        "      throw StateError('No bottom sheet registered for \$TModel.');\n"
        '    }\n'
        '    final context = NavigationService.navigatorKey.currentContext;\n'
        '    if (context == null) {\n'
        "      throw StateError('BottomSheetService used before a Navigator exists.');\n"
        '    }\n'
        '    return showModalBottomSheet<TResult>(\n'
        '      context: context,\n'
        '      builder: builder,\n'
        '      routeSettings: args == null ? null : RouteSettings(arguments: args),\n'
        '    );\n'
        '  }\n'
        '}\n',
  );
}

File _bottomSheetsFile(Directory root) =>
    File('${root.path}/lib/app/app.bottomsheets.dart');

File _serviceFile(Directory root) =>
    File('${root.path}/lib/core/services/bottom_sheet_service.dart');

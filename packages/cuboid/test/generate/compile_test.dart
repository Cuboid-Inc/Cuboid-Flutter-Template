@Tags(['compile'])
@Timeout(Duration(minutes: 10))
library;

// Compile-backed regression coverage for the runtime-args record cast that
// `BuilderMapReconciler`/`ViewReconcilerService` emit for a bottom sheet,
// dialog, or view with 2+ required constructor parameters that can't be
// sourced from `app.locator.dart`. Every other generate test in this
// directory only ever compares generated text against expected text; none
// of them ever hands the result to a real Dart/Flutter analyzer. That gap is
// exactly how the positional-vs-named record bug shipped undetected: the
// positional record `(bool mama, String nana)` is syntactically valid Dart,
// so every string-matching test the CLI already had was satisfied by code
// that doesn't compile (`args.mama` doesn't exist on a positional record).
//
// This builds one real, `flutter pub get`-resolved project (via
// `CreateProjectService`, the same code path `cuboid create app` uses) and
// scaffolds real bottom sheets/dialogs/a view into it (via
// `CreateBottomSheetService`/`CreateDialogService`/`CreateViewService`, the
// same code paths `cuboid create bottomsheet`/`dialog`/`view` use), then
// hand-edits each artifact's constructor to add required parameters -- the
// same thing a developer does by hand after `cuboid create` -- before
// running the real reconcilers and checking the result with `flutter
// analyze`.
//
// Slow (a real `flutter pub get` + two `flutter analyze` passes), so it's
// tagged `compile` and kept out of the default fast loop:
//   dart test --tags=compile          (just this file)
//   dart test --exclude-tags=compile  (everything except this file)
// `dart test` with no arguments still runs it (there is no `dart_test.yaml`
// exclusion here -- see the test plan for why).

import 'dart:convert';
import 'dart:io';

import 'package:cuboid/src/bottomsheet/create_bottomsheet.dart';
import 'package:cuboid/src/create/create_project.dart';
import 'package:cuboid/src/dialog/create_dialog.dart';
import 'package:cuboid/src/generate/bottomsheet_reconciler.dart';
import 'package:cuboid/src/generate/dialog_reconciler.dart';
import 'package:cuboid/src/generate/route_reconciler.dart';
import 'package:cuboid/src/view/create_view.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;
  late Directory projectRoot;
  late String packageName;

  setUpAll(() async {
    tempRoot = Directory.systemTemp.createTempSync(
      'cuboid_generate_compile_test_',
    );
    final runtimeCacheDirectory = Directory(
      '${tempRoot.path}/.cuboid-home/packages/cuboid_flutter',
    );

    final projectService = CreateProjectService(
      runtimePackageCacheDirectory: runtimeCacheDirectory,
    );
    final projectResult = await projectService.create(
      CreateProjectInput(
        displayName: 'Compile Test App',
        packageIdentifier: 'com.example.compiletest',
        destinationParent: tempRoot,
      ),
    );
    projectRoot = projectResult.plan.destination;
    packageName = projectResult.plan.values.dartProjectName;

    await _scaffoldFixtures(projectRoot, packageName);
  });

  tearDownAll(() {
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  test(
    'reconciling every artifact kind produces named-record casts that '
    'actually analyze clean, and is idempotent',
    () async {
      // --- First reconcile pass -------------------------------------------
      final bottomSheetResult1 = await BottomSheetReconcilerService()
          .reconcile(ReconcileBottomSheetInput(projectRoot: projectRoot));
      final dialogResult1 = await DialogReconcilerService().reconcile(
        ReconcileDialogInput(projectRoot: projectRoot),
      );
      final viewResult1 = await ViewReconcilerService().reconcile(
        ReconcileViewInput(projectRoot: projectRoot),
      );

      expect(
        bottomSheetResult1.skipped,
        isEmpty,
        reason: bottomSheetResult1.skipped
            .map((o) => o.skippedReason)
            .join('; '),
      );
      expect(dialogResult1.skipped, isEmpty);
      expect(viewResult1.skipped, isEmpty);

      final oneParam = bottomSheetResult1.changed.singleWhere(
        (o) => o.modelClassName == 'OneParamSheetModel',
      );
      expect(
        oneParam.newText,
        contains('ModalRoute.of(context)!.settings.arguments! as String'),
      );

      final newTesting = bottomSheetResult1.changed.singleWhere(
        (o) => o.modelClassName == 'NewTestingSheetModel',
      );
      expect(newTesting.newText, contains('as ({bool mama, String nana})'));
      expect(newTesting.newText, contains('args.mama'));
      expect(newTesting.newText, contains('args.nana'));
      expect(
        newTesting.oldText,
        contains('as (bool mama, String nana)'),
        reason:
            'this entry was hand-seeded with the OLD, broken positional '
            'record shape to prove a stale entry gets rewritten',
      );

      final threeParam = bottomSheetResult1.changed.singleWhere(
        (o) => o.modelClassName == 'ThreeParamSheetModel',
      );
      expect(
        threeParam.newText,
        contains('as ({String label, int count, bool active})'),
      );

      final mixedLocator = bottomSheetResult1.changed.singleWhere(
        (o) => o.modelClassName == 'MixedLocatorSheetModel',
      );
      expect(mixedLocator.newText, contains('locator<MessageService>()'));
      expect(mixedLocator.newText, contains('as ({String title, bool flag})'));

      final dialogEntry = dialogResult1.changed.single;
      expect(dialogEntry.modelClassName, 'ConfirmChoiceDialogModel');
      expect(
        dialogEntry.newText,
        contains('as ({String message, bool destructive})'),
      );

      final viewEntry = viewResult1.changed.single;
      expect(
        viewEntry.newText,
        contains('as ({String itemId, int quantity})'),
      );

      expect(bottomSheetResult1.serviceBumped, isTrue);
      expect(dialogResult1.serviceBumped, isTrue);

      // --- Analyze: the generated code must actually compile --------------
      await _expectNoAnalysisErrors(projectRoot);

      // --- Second reconcile pass: must be a no-op now ----------------------
      final bottomSheetResult2 = await BottomSheetReconcilerService()
          .reconcile(ReconcileBottomSheetInput(projectRoot: projectRoot));
      final dialogResult2 = await DialogReconcilerService().reconcile(
        ReconcileDialogInput(projectRoot: projectRoot),
      );
      final viewResult2 = await ViewReconcilerService().reconcile(
        ReconcileViewInput(projectRoot: projectRoot),
      );

      expect(
        bottomSheetResult2.changed,
        isEmpty,
        reason: 'a second run must report 0 reconciled',
      );
      expect(dialogResult2.changed, isEmpty);
      expect(viewResult2.changed, isEmpty);
      expect(bottomSheetResult2.serviceBumped, isFalse);
      expect(dialogResult2.serviceBumped, isFalse);

      // --- Analyze again: still clean --------------------------------------
      await _expectNoAnalysisErrors(projectRoot);
    },
  );
}

/// Scaffolds every fixture artifact into [projectRoot] via the CLI's real
/// `create` code paths, then hand-edits each one's constructor to add
/// required parameters -- exactly what a developer does after `cuboid
/// create bottomsheet`/`dialog`/`view`, and exactly the step that leaves a
/// registry entry stale until the next `cuboid generate`.
Future<void> _scaffoldFixtures(Directory projectRoot, String packageName) async {
  // One required runtime-args param (String).
  final oneParam = await CreateBottomSheetService().create(
    CreateBottomSheetInput(name: 'one_param', projectRoot: projectRoot),
  );
  _addParams(projectRoot, oneParam.plan.sheetPath, oneParam.plan.sheetClassName, [
    ('String', 'code'),
  ]);

  // Two required runtime-args params of different types -- this is the
  // exact shape from the bug report (`NewTestingSheet(mama:, nana:)`). Its
  // registry entry is then overwritten below with the OLD, broken
  // positional-record text to prove the reconciler treats it as stale.
  final newTesting = await CreateBottomSheetService().create(
    CreateBottomSheetInput(name: 'new_testing', projectRoot: projectRoot),
  );
  _addParams(
    projectRoot,
    newTesting.plan.sheetPath,
    newTesting.plan.sheetClassName,
    [('bool', 'mama'), ('String', 'nana')],
  );
  _seedBrokenPositionalRecordEntry(
    projectRoot,
    newTesting.plan.bottomSheetsPath,
    modelClassName: newTesting.plan.modelClassName,
    sheetClassName: newTesting.plan.sheetClassName,
    recordFields: 'bool mama, String nana',
    forwardedArgs: 'mama: args.mama, nana: args.nana',
  );

  // Three or more required runtime-args params of mixed types.
  final threeParam = await CreateBottomSheetService().create(
    CreateBottomSheetInput(name: 'three_param', projectRoot: projectRoot),
  );
  _addParams(
    projectRoot,
    threeParam.plan.sheetPath,
    threeParam.plan.sheetClassName,
    [('String', 'label'), ('int', 'count'), ('bool', 'active')],
  );

  // A mix of a locator-sourced param and runtime-args params in the same
  // constructor -- `MessageService` is already registered by every freshly
  // created project's `app.locator.dart`.
  final mixedLocator = await CreateBottomSheetService().create(
    CreateBottomSheetInput(name: 'mixed_locator', projectRoot: projectRoot),
  );
  _addParams(
    projectRoot,
    mixedLocator.plan.sheetPath,
    mixedLocator.plan.sheetClassName,
    [('MessageService', 'messages'), ('String', 'title'), ('bool', 'flag')],
    extraImport:
        "import 'package:$packageName/core/services/message_service.dart';",
  );

  // A dialog with two required runtime-args params.
  final dialog = await CreateDialogService().create(
    CreateDialogInput(name: 'confirm_choice', projectRoot: projectRoot),
  );
  _addParams(
    projectRoot,
    dialog.plan.dialogPath,
    dialog.plan.dialogClassName,
    [('String', 'message'), ('bool', 'destructive')],
  );

  // A shared view/route with two required runtime-args params.
  final view = await CreateViewService().create(
    CreateViewInput(name: 'item_detail', projectRoot: projectRoot),
  );
  _addParams(projectRoot, view.plan.files[0], view.plan.viewClassName, [
    ('String', 'itemId'),
    ('int', 'quantity'),
  ]);
}

/// Rewrites `const $className({super.key});` in [relativePath] to add
/// [params] (`(type, name)` pairs) as required named fields, and declares
/// the matching `final` fields. Optionally inserts [extraImport].
void _addParams(
  Directory projectRoot,
  String relativePath,
  String className,
  List<(String, String)> params, {
  String? extraImport,
}) {
  final file = File('${projectRoot.path}/$relativePath');
  var contents = file.readAsStringSync();

  const oldCtor = '{super.key});';
  final requiredParams = params
      .map((param) => 'required this.${param.$2}')
      .join(', ');
  final newCtor = '{super.key, $requiredParams});';
  expect(
    contents,
    contains('const $className($oldCtor'),
    reason: 'unexpected generated constructor shape for $className',
  );
  contents = contents.replaceFirst(
    'const $className($oldCtor',
    'const $className($newCtor',
  );

  final fieldDeclarations = params
      .map((param) => '\n  final ${param.$1} ${param.$2};')
      .join();
  contents = contents.replaceFirst(
    'const $className($newCtor',
    'const $className($newCtor$fieldDeclarations',
  );

  if (extraImport != null && !contents.contains(extraImport)) {
    contents = contents.replaceFirst(
      "import 'package:flutter/material.dart';",
      "import 'package:flutter/material.dart';\n$extraImport",
    );
  }

  file.writeAsStringSync(contents);
}

/// Overwrites the registry entry for [modelClassName] with the exact OLD,
/// broken shape the pre-fix reconcilers used to emit: a positional record
/// cast whose field names are documentation-only, so `args.<name>` doesn't
/// compile. Used to prove a stale, already-broken entry is recognized as a
/// CLI-managed shape and gets rewritten rather than silently left alone.
void _seedBrokenPositionalRecordEntry(
  Directory projectRoot,
  String relativePath, {
  required String modelClassName,
  required String sheetClassName,
  required String recordFields,
  required String forwardedArgs,
}) {
  final file = File('${projectRoot.path}/$relativePath');
  final contents = file.readAsStringSync();
  final oldEntry = '$modelClassName: (_) => const $sheetClassName(),';
  expect(
    contents,
    contains(oldEntry),
    reason: 'unexpected freshly-generated registry entry for $modelClassName',
  );
  final brokenEntry =
      '$modelClassName: (context) {\n'
      '    final args = ModalRoute.of(context)!.settings.arguments! '
      'as ($recordFields);\n'
      '    return $sheetClassName($forwardedArgs);\n'
      '  },';
  file.writeAsStringSync(contents.replaceFirst(oldEntry, brokenEntry));
}

/// Runs `flutter analyze` over [projectRoot] and fails the test if any
/// `error •` diagnostic is reported. Pub packages are already resolved by
/// `setUpAll`'s `flutter pub get`, so `--no-pub` skips redoing that here.
Future<void> _expectNoAnalysisErrors(Directory projectRoot) async {
  final result = await Process.run('flutter', [
    'analyze',
    '--no-pub',
  ], workingDirectory: projectRoot.path, stdoutEncoding: utf8, stderrEncoding: utf8);

  final output = '${result.stdout}\n${result.stderr}';
  final errorLines = const LineSplitter()
      .convert(output)
      .where((line) => line.contains('error •'))
      .toList();

  expect(
    errorLines,
    isEmpty,
    reason: 'flutter analyze reported errors:\n${errorLines.join('\n')}'
        '\n\nFull output:\n$output',
  );
}

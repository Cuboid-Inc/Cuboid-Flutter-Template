import 'dart:io';

import 'package:cuboid/src/generate/builder_map_reconciler.dart';

/// Reconciles `lib/app/app.bottomsheets.dart` (and, when needed,
/// `lib/core/services/bottom_sheet_service.dart`) against the *current*
/// constructor of each registered bottom sheet, so a hand-edited sheet
/// constructor (a parameter added, removed, or retyped since `cuboid create
/// bottomsheet` ran) no longer leaves the project failing to compile.
///
/// This is a thin, type-preserving wrapper around [BuilderMapReconciler]:
/// bottom sheets and dialogs share the exact same registry shape (a
/// `Map<Type, WidgetBuilder>` plus an optional-args bump to their showing
/// service), so the actual algorithm lives once in
/// `builder_map_reconciler.dart`.
const _config = BuilderMapReconcilerConfig(
  artifactLabel: 'bottom sheet',
  registryRelativePath: 'lib/app/app.bottomsheets.dart',
  mapVariableName: 'cuboidBottomSheetBuilders',
  modelSuffix: 'SheetModel',
  serviceRelativePath: 'lib/core/services/bottom_sheet_service.dart',
  serviceClassName: 'BottomSheetService',
  showInvocation: 'showModalBottomSheet',
);

class ReconcileBottomSheetInput {
  const ReconcileBottomSheetInput({
    this.name,
    this.projectRoot,
    this.dryRun = false,
  });

  /// When null, every registered bottom sheet is reconciled.
  final String? name;
  final Directory? projectRoot;
  final bool dryRun;
}

class SheetReconcileOutcome {
  const SheetReconcileOutcome({
    required this.modelClassName,
    required this.sheetClassName,
    required this.oldText,
    required this.newText,
    this.skippedReason,
  });

  factory SheetReconcileOutcome._from(BuilderMapEntryOutcome outcome) {
    return SheetReconcileOutcome(
      modelClassName: outcome.modelClassName,
      sheetClassName: outcome.artifactClassName,
      oldText: outcome.oldText,
      newText: outcome.newText,
      skippedReason: outcome.skippedReason,
    );
  }

  final String modelClassName;
  final String sheetClassName;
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

class ReconcileBottomSheetResult {
  const ReconcileBottomSheetResult({
    required this.outcomes,
    required this.serviceBumped,
    required this.dryRun,
  });

  factory ReconcileBottomSheetResult._from(BuilderMapReconcileResult result) {
    return ReconcileBottomSheetResult(
      outcomes: result.outcomes.map(SheetReconcileOutcome._from).toList(),
      serviceBumped: result.serviceBumped,
      dryRun: result.dryRun,
    );
  }

  final List<SheetReconcileOutcome> outcomes;

  /// Whether `BottomSheetService.show` was (or, on a dry run, would be)
  /// rewritten to accept an optional `args` parameter.
  final bool serviceBumped;
  final bool dryRun;

  List<SheetReconcileOutcome> get changed =>
      outcomes.where((outcome) => outcome.hasChanges).toList();
  List<SheetReconcileOutcome> get unchanged => outcomes
      .where((outcome) => !outcome.isSkipped && !outcome.hasChanges)
      .toList();
  List<SheetReconcileOutcome> get skipped =>
      outcomes.where((outcome) => outcome.isSkipped).toList();
}

class ReconcileBottomSheetException implements Exception {
  const ReconcileBottomSheetException(this.message);

  final String message;

  @override
  String toString() => message;
}

class BottomSheetReconcilerService {
  Future<ReconcileBottomSheetResult> reconcile(
    ReconcileBottomSheetInput input,
  ) async {
    try {
      final result = await const BuilderMapReconciler(_config).reconcile(
        name: input.name,
        projectRoot: input.projectRoot,
        dryRun: input.dryRun,
      );
      return ReconcileBottomSheetResult._from(result);
    } on BuilderMapReconcileException catch (error) {
      throw ReconcileBottomSheetException(error.message);
    }
  }
}

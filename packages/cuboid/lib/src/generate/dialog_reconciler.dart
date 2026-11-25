import 'dart:io';

import 'package:cuboid/src/generate/builder_map_reconciler.dart';

/// Reconciles `lib/app/app.dialogs.dart` (and, when needed,
/// `lib/core/services/dialog_service.dart`) against the *current*
/// constructor of each registered dialog, so a hand-edited dialog
/// constructor (a parameter added, removed, or retyped since `cuboid create
/// dialog` ran) no longer leaves the project failing to compile.
///
/// This is a thin, type-preserving wrapper around [BuilderMapReconciler]:
/// dialogs and bottom sheets share the exact same registry shape (a
/// `Map<Type, WidgetBuilder>` plus an optional-args bump to their showing
/// service), so the actual algorithm lives once in
/// `builder_map_reconciler.dart`.
const _config = BuilderMapReconcilerConfig(
  artifactLabel: 'dialog',
  registryRelativePath: 'lib/app/app.dialogs.dart',
  mapVariableName: 'cuboidDialogBuilders',
  modelSuffix: 'DialogModel',
  serviceRelativePath: 'lib/core/services/dialog_service.dart',
  serviceClassName: 'DialogService',
  showInvocation: 'showDialog',
);

class ReconcileDialogInput {
  const ReconcileDialogInput({
    this.name,
    this.projectRoot,
    this.dryRun = false,
  });

  /// When null, every registered dialog is reconciled.
  final String? name;
  final Directory? projectRoot;
  final bool dryRun;
}

class DialogReconcileOutcome {
  const DialogReconcileOutcome({
    required this.modelClassName,
    required this.dialogClassName,
    required this.oldText,
    required this.newText,
    this.skippedReason,
  });

  factory DialogReconcileOutcome._from(BuilderMapEntryOutcome outcome) {
    return DialogReconcileOutcome(
      modelClassName: outcome.modelClassName,
      dialogClassName: outcome.artifactClassName,
      oldText: outcome.oldText,
      newText: outcome.newText,
      skippedReason: outcome.skippedReason,
    );
  }

  final String modelClassName;
  final String dialogClassName;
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

class ReconcileDialogResult {
  const ReconcileDialogResult({
    required this.outcomes,
    required this.serviceBumped,
    required this.dryRun,
  });

  factory ReconcileDialogResult._from(BuilderMapReconcileResult result) {
    return ReconcileDialogResult(
      outcomes: result.outcomes.map(DialogReconcileOutcome._from).toList(),
      serviceBumped: result.serviceBumped,
      dryRun: result.dryRun,
    );
  }

  final List<DialogReconcileOutcome> outcomes;

  /// Whether `DialogService.show` was (or, on a dry run, would be) rewritten
  /// to accept an optional `args` parameter.
  final bool serviceBumped;
  final bool dryRun;

  List<DialogReconcileOutcome> get changed =>
      outcomes.where((outcome) => outcome.hasChanges).toList();
  List<DialogReconcileOutcome> get unchanged => outcomes
      .where((outcome) => !outcome.isSkipped && !outcome.hasChanges)
      .toList();
  List<DialogReconcileOutcome> get skipped =>
      outcomes.where((outcome) => outcome.isSkipped).toList();
}

class ReconcileDialogException implements Exception {
  const ReconcileDialogException(this.message);

  final String message;

  @override
  String toString() => message;
}

class DialogReconcilerService {
  Future<ReconcileDialogResult> reconcile(ReconcileDialogInput input) async {
    try {
      final result = await const BuilderMapReconciler(_config).reconcile(
        name: input.name,
        projectRoot: input.projectRoot,
        dryRun: input.dryRun,
      );
      return ReconcileDialogResult._from(result);
    } on BuilderMapReconcileException catch (error) {
      throw ReconcileDialogException(error.message);
    }
  }
}

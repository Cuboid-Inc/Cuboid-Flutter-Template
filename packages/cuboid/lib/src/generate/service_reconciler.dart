import 'dart:io';

import 'package:cuboid/src/generate/locator_reconciler.dart';

/// `cuboid generate service [name]`: reconciles every (or one named)
/// service/repository registration in `lib/app/app.locator.dart` against
/// its class's current constructor. A thin, CLI-name-aware wrapper around
/// [LocatorReconcilerService] -- see `locator_reconciler.dart` for the
/// actual algorithm, which also backs the "repository" half of `cuboid
/// generate feature` (dispatched directly against the repository's exact
/// type name, bypassing the `_service` CLI-name suffix convention used
/// here).
class ReconcileServiceInput {
  const ReconcileServiceInput({
    this.name,
    this.projectRoot,
    this.dryRun = false,
  });

  /// A CLI snake_case name (e.g. `auth_session`), matched against the
  /// registered `<PascalCase>Service` type name. When null, every
  /// registration in app.locator.dart is reconciled.
  final String? name;
  final Directory? projectRoot;
  final bool dryRun;
}

class ServiceReconcileOutcome {
  const ServiceReconcileOutcome({
    required this.serviceClassName,
    required this.oldText,
    required this.newText,
    this.skippedReason,
  });

  factory ServiceReconcileOutcome._from(LocatorEntryOutcome outcome) {
    return ServiceReconcileOutcome(
      serviceClassName: outcome.typeName,
      oldText: outcome.oldText,
      newText: outcome.newText,
      skippedReason: outcome.skippedReason,
    );
  }

  final String serviceClassName;
  final String oldText;
  final String newText;
  final String? skippedReason;

  bool get isSkipped => skippedReason != null;

  bool get hasChanges =>
      !isSkipped &&
      _normalizeWhitespace(oldText) != _normalizeWhitespace(newText);
}

String _normalizeWhitespace(String text) =>
    text.replaceAll(RegExp(r'\s+'), '').replaceAll(RegExp(r',(?=[)\]}])'), '');

class ReconcileServiceResult {
  const ReconcileServiceResult({required this.outcomes, required this.dryRun});

  factory ReconcileServiceResult._from(ReconcileLocatorResult result) {
    return ReconcileServiceResult(
      outcomes: result.outcomes.map(ServiceReconcileOutcome._from).toList(),
      dryRun: result.dryRun,
    );
  }

  final List<ServiceReconcileOutcome> outcomes;
  final bool dryRun;

  List<ServiceReconcileOutcome> get changed =>
      outcomes.where((outcome) => outcome.hasChanges).toList();
  List<ServiceReconcileOutcome> get unchanged => outcomes
      .where((outcome) => !outcome.isSkipped && !outcome.hasChanges)
      .toList();
  List<ServiceReconcileOutcome> get skipped =>
      outcomes.where((outcome) => outcome.isSkipped).toList();
}

class ReconcileServiceException implements Exception {
  const ReconcileServiceException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ServiceReconcilerService {
  ServiceReconcilerService({LocatorReconcilerService? locatorReconcilerService})
    : _locatorReconcilerService =
          locatorReconcilerService ?? LocatorReconcilerService();

  final LocatorReconcilerService _locatorReconcilerService;

  Future<ReconcileServiceResult> reconcile(ReconcileServiceInput input) async {
    String? typeName;
    if (input.name != null) {
      final words = _normalizeServiceName(input.name!).split('_');
      typeName = '${_pascalCase(words)}Service';
    }
    try {
      final result = await _locatorReconcilerService.reconcile(
        ReconcileLocatorInput(
          typeName: typeName,
          projectRoot: input.projectRoot,
          dryRun: input.dryRun,
        ),
      );
      return ReconcileServiceResult._from(result);
    } on ReconcileLocatorException catch (error) {
      throw ReconcileServiceException(
        error.message.replaceAll(
          'Registration not found: $typeName',
          'Service not found: ${input.name}',
        ),
      );
    }
  }
}

String _normalizeServiceName(String input) {
  final value = input.trim();
  if (value.isEmpty) {
    throw const ReconcileServiceException('Service name must not be empty.');
  }
  if (!RegExp(
    r'^[A-Za-z][A-Za-z0-9]*([_-][A-Za-z][A-Za-z0-9]*)*$',
  ).hasMatch(value)) {
    throw const ReconcileServiceException(
      'Service name must use letters and numbers separated by _ or -.',
    );
  }
  return value.replaceAll('-', '_').toLowerCase();
}

String _pascalCase(List<String> words) {
  return words.map((word) => word[0].toUpperCase() + word.substring(1)).join();
}

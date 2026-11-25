/// Shared types used by every `cuboid generate` reconciler.
library;

import 'dart:io';

class GenerateException implements Exception {
  const GenerateException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Stages every changed file to a temp file first; only once *every* staged
/// write has succeeded does [commit] rename them all into place, in a second
/// pass. If staging or renaming fails partway through, every file already
/// renamed is restored from the contents captured before the run -- a
/// reconciliation that touches several files (a registry plus a supporting
/// service file, say) must never leave some of them updated and others not.
class GenerateTransaction {
  final Map<File, String> _originals = {};
  final List<_StagedWrite> _staged = [];

  /// Reads and remembers [file]'s current contents (if not already
  /// captured), then writes [contents] to a temp file beside it. Throws
  /// [GenerateException] if either step fails; nothing already staged is
  /// renamed.
  void stage(File file, String contents) {
    _originals.putIfAbsent(file, () => file.readAsStringSync());
    final Directory temp;
    try {
      temp = file.parent.createTempSync('.cuboid-generate-');
    } on FileSystemException catch (error) {
      throw GenerateException('Unable to stage ${file.path}: ${error.message}');
    }
    final tempFile = File(
      '${temp.path}${Platform.pathSeparator}${file.uri.pathSegments.last}',
    );
    try {
      tempFile.writeAsStringSync(contents);
    } on FileSystemException catch (error) {
      _cleanupTemp(temp);
      throw GenerateException('Unable to stage ${file.path}: ${error.message}');
    }
    _staged.add(_StagedWrite(file: file, tempDir: temp, tempFile: tempFile));
  }

  /// Renames every staged file into place. If any rename fails, every file
  /// already renamed in this call is restored to its original contents and
  /// a [GenerateException] is thrown.
  void commit() {
    final renamed = <File>[];
    try {
      for (final write in _staged) {
        write.tempFile.renameSync(write.file.path);
        renamed.add(write.file);
        _cleanupTemp(write.tempDir);
      }
    } catch (error) {
      for (final file in renamed) {
        final original = _originals[file];
        if (original != null) {
          try {
            file.writeAsStringSync(original);
          } on FileSystemException {
            // Best-effort rollback; preserve the original failure.
          }
        }
      }
      for (final write in _staged) {
        _cleanupTemp(write.tempDir);
      }
      throw GenerateException('Unable to apply changes: $error');
    }
  }

  void _cleanupTemp(Directory temp) {
    try {
      if (temp.existsSync()) {
        temp.deleteSync(recursive: true);
      }
    } on FileSystemException {
      // Best-effort cleanup.
    }
  }
}

class _StagedWrite {
  _StagedWrite({
    required this.file,
    required this.tempDir,
    required this.tempFile,
  });

  final File file;
  final Directory tempDir;
  final File tempFile;
}

/// Detects a cycle in a dependency graph of type names, returning the cycle
/// (e.g. `[A, B, A]`) if one passes through [start], or `null` if sourcing
/// [start] via `locator<start>()` is safe. [edges] maps a type name to the
/// type names its own registration's factory depends on.
List<String>? findCycleThrough(String start, Map<String, List<String>> edges) {
  final path = <String>[start];
  final onPath = <String>{start};

  List<String>? visit(String node) {
    for (final next in edges[node] ?? const <String>[]) {
      if (next == start) {
        return [...path, next];
      }
      if (onPath.contains(next)) {
        continue;
      }
      path.add(next);
      onPath.add(next);
      final cycle = visit(next);
      if (cycle != null) {
        return cycle;
      }
      path.removeLast();
      onPath.remove(next);
    }
    return null;
  }

  return visit(start);
}

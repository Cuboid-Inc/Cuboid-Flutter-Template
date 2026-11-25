/// `cuboid generate --watch`'s debounced change-watch loop, factored out of
/// `cuboid_command_runner.dart` so it can be driven by a fake change stream
/// in tests instead of a real `Directory.watch` -- debounce timing and
/// self-write loop prevention are both timing-sensitive enough that testing
/// them against the real filesystem would make the suite slow and flaky.
library;

import 'dart:async';
import 'dart:io';

/// Debounces a stream of changed file paths, calling [onTrigger] once per
/// burst of activity (no further changes for [debounceDuration]), and never
/// triggers on a change that turns out to be the reconciler's own most
/// recent write landing on disk.
///
/// Self-write loop prevention works by content comparison, not by "ignore
/// the very next event for this path": every reconcile pass only ever
/// writes to a small, fixed set of registry files (`app.locator.dart`,
/// `app.router.dart`, `app.bottomsheets.dart`, `app.dialogs.dart`, and the
/// two showing services) -- [trackedPaths] -- so after every [onTrigger]
/// call (including the very first, pre-watch pass the caller must run
/// itself and report via [snapshot]) this records each tracked path's
/// current contents. A later filesystem notification for a tracked path
/// whose contents still match that snapshot is the write this loop itself
/// (indirectly, via [onTrigger]) just made, and is dropped; one whose
/// contents differ is a real edit (the reconciler's own write, or a
/// subsequent hand-edit) and is queued for the next debounced trigger.
class GenerateWatchLoop {
  GenerateWatchLoop({
    required Future<void> Function() onTrigger,
    required List<String> trackedPaths,
    this.debounceDuration = const Duration(milliseconds: 500),
    void Function(Object error, StackTrace stackTrace)? onError,
    String? Function(String path)? readPath,
  }) : _onTrigger = onTrigger,
       _trackedPaths = trackedPaths,
       _onError = onError,
       _readPath = readPath ?? _defaultReadPath;

  final Future<void> Function() _onTrigger;
  final List<String> _trackedPaths;
  final Duration debounceDuration;
  final void Function(Object, StackTrace)? _onError;
  final String? Function(String) _readPath;

  static String? _defaultReadPath(String path) {
    final file = File(path);
    return file.existsSync() ? file.readAsStringSync() : null;
  }

  StreamSubscription<String>? _subscription;
  Timer? _debounceTimer;
  final Map<String, String?> _lastSnapshot = {};
  bool _pendingTrigger = false;
  bool _stopped = false;

  /// Records every tracked path's current contents. The caller must call
  /// this once right after every reconcile pass -- the first, pre-watch one
  /// included -- so a filesystem notification for that pass's own write is
  /// recognized and dropped.
  void snapshot() {
    for (final path in _trackedPaths) {
      _lastSnapshot[path] = _readPath(path);
    }
  }

  /// Starts listening to [changes] (each element a changed file's absolute
  /// path). Only paths in [trackedPaths] are ever considered -- a change
  /// notification for anything else (an artifact's own source file, for
  /// instance) is still relevant, since a reconciler reads those too, so
  /// every path the caller forwards here is treated as potentially
  /// relevant; filtering to "did a *registry* file actually change" only
  /// applies to the self-write check once a trigger has already been
  /// scheduled.
  void start(Stream<String> changes) {
    _subscription = changes.listen(_handleChange);
  }

  void _handleChange(String path) {
    if (_stopped) return;
    if (_trackedPaths.contains(path)) {
      final current = _readPath(path);
      if (_lastSnapshot.containsKey(path) && _lastSnapshot[path] == current) {
        // Unchanged from the last snapshot -- our own write (or a no-op
        // filesystem event), not a real edit. Dropped without scheduling a
        // trigger.
        return;
      }
    }
    _scheduleTrigger();
  }

  void _scheduleTrigger() {
    _pendingTrigger = true;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounceDuration, _fire);
  }

  Future<void> _fire() async {
    if (!_pendingTrigger || _stopped) return;
    _pendingTrigger = false;
    try {
      await _onTrigger();
    } catch (error, stackTrace) {
      _onError?.call(error, stackTrace);
    }
    snapshot();
  }

  /// Cancels the underlying subscription and any pending debounce timer.
  /// Safe to call more than once.
  Future<void> stop() async {
    _stopped = true;
    _debounceTimer?.cancel();
    await _subscription?.cancel();
  }
}

/// Maps a real `Directory.watch(recursive: true)` event stream down to a
/// stream of changed absolute paths, which is all [GenerateWatchLoop] needs
/// -- it never cares whether a change was a create, modify, or move.
Stream<String> watchDirectoryPaths(Directory directory) {
  return directory
      .watch(recursive: true)
      .map((event) => event.path)
      .handleError((Object _) {});
}

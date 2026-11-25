import 'dart:async';

import 'package:cuboid/src/generate/generate_watch.dart';
import 'package:test/test.dart';

void main() {
  group('GenerateWatchLoop', () {
    test('debounces a burst of changes into a single trigger', () async {
      var triggerCount = 0;
      final controller = StreamController<String>();
      final loop = GenerateWatchLoop(
        onTrigger: () async {
          triggerCount++;
        },
        trackedPaths: const [],
        debounceDuration: const Duration(milliseconds: 30),
        readPath: (_) => null,
      );
      loop.snapshot();
      loop.start(controller.stream);
      addTearDown(loop.stop);

      controller.add('/project/lib/features/foo/ui/foo_view.dart');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      controller.add('/project/lib/features/foo/ui/foo_view.dart');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      controller.add('/project/lib/features/foo/ui/foo_view.dart');

      expect(triggerCount, 0, reason: 'still inside the debounce window');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(triggerCount, 1);
    });

    test(
      'schedules a second trigger for changes after the first fires',
      () async {
        var triggerCount = 0;
        final controller = StreamController<String>();
        final loop = GenerateWatchLoop(
          onTrigger: () async {
            triggerCount++;
          },
          trackedPaths: const [],
          debounceDuration: const Duration(milliseconds: 20),
          readPath: (_) => null,
        );
        loop.snapshot();
        loop.start(controller.stream);
        addTearDown(loop.stop);

        controller.add('/project/lib/a.dart');
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(triggerCount, 1);

        controller.add('/project/lib/b.dart');
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(triggerCount, 2);
      },
    );

    test(
      'drops a notification for a tracked path whose contents already '
      'match the post-trigger snapshot (self-write loop prevention)',
      () async {
        var triggerCount = 0;
        const registryPath = '/project/lib/app/app.locator.dart';
        var fileContents = 'original';
        final controller = StreamController<String>();
        final loop = GenerateWatchLoop(
          onTrigger: () async {
            triggerCount++;
            // The reconcile pass "writes" the registry file itself.
            fileContents = 'reconciled';
          },
          trackedPaths: const [registryPath],
          debounceDuration: const Duration(milliseconds: 20),
          readPath: (path) => path == registryPath ? fileContents : null,
        );
        loop.snapshot(); // contents == 'original'
        loop.start(controller.stream);
        addTearDown(loop.stop);

        // A real edit to the registry file triggers reconciliation.
        fileContents = 'hand-edited';
        controller.add(registryPath);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(triggerCount, 1);

        // The reconciler's own write (onTrigger set fileContents to
        // 'reconciled' and the loop re-snapshotted immediately after) then
        // lands its own filesystem notification -- this must not trigger a
        // second pass.
        controller.add(registryPath);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(triggerCount, 1);

        // A genuine subsequent edit still triggers normally.
        fileContents = 'hand-edited-again';
        controller.add(registryPath);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(triggerCount, 2);
      },
    );

    test(
      'a change to a non-tracked path always triggers, even if unreadable',
      () async {
        var triggerCount = 0;
        final controller = StreamController<String>();
        final loop = GenerateWatchLoop(
          onTrigger: () async {
            triggerCount++;
          },
          trackedPaths: const ['/project/lib/app/app.locator.dart'],
          debounceDuration: const Duration(milliseconds: 20),
          readPath: (_) => null,
        );
        loop.snapshot();
        loop.start(controller.stream);
        addTearDown(loop.stop);

        controller.add('/project/lib/core/services/foo_service.dart');
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(triggerCount, 1);
      },
    );

    test('reports an error from onTrigger without stopping the loop', () async {
      var triggerCount = 0;
      Object? reportedError;
      final controller = StreamController<String>();
      final loop = GenerateWatchLoop(
        onTrigger: () async {
          triggerCount++;
          if (triggerCount == 1) {
            throw StateError('reconcile failed');
          }
        },
        trackedPaths: const [],
        debounceDuration: const Duration(milliseconds: 20),
        readPath: (_) => null,
        onError: (error, stackTrace) => reportedError = error,
      );
      loop.snapshot();
      loop.start(controller.stream);
      addTearDown(loop.stop);

      controller.add('/project/lib/a.dart');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(triggerCount, 1);
      expect(reportedError, isA<StateError>());

      // The loop is still watching after the error.
      controller.add('/project/lib/b.dart');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(triggerCount, 2);
    });

    test(
      'stop() cancels the subscription and any pending debounce timer',
      () async {
        var triggerCount = 0;
        final controller = StreamController<String>();
        final loop = GenerateWatchLoop(
          onTrigger: () async {
            triggerCount++;
          },
          trackedPaths: const [],
          debounceDuration: const Duration(milliseconds: 20),
          readPath: (_) => null,
        );
        loop.snapshot();
        loop.start(controller.stream);

        controller.add('/project/lib/a.dart');
        await loop.stop();
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(triggerCount, 0);
      },
    );
  });
}

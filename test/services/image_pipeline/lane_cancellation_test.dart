// R3-WP7 (docs/logs/2026-09-06/gc-remediation-plan.md, Task 8): navigation-time
// cancellation of stale queued decode requests.
//
// Two independent halves, per the spec sentence:
//   1. Queued-but-unstarted DecodeLane entries are pruned at window-move time
//      (`DecodeLane.prunePending`, wired at the controller's window-move site).
//   2. An in-flight decode whose window has moved past it has its downstream
//      stages (encode + publish) skipped once it returns, disposing the frame
//      and flushing parked notifies instead of publishing.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/decode_lane.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/inflight_bytes_budget.dart';
import 'package:halcyon_flutter/services/image_pipeline/pipeline_progress.dart';
import 'package:halcyon_flutter/services/image_pipeline/retention_policy.dart';

import '../../support/event_loop.dart';
import '../../support/preload_fixtures.dart';
import '../../support/fake_display_surface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DecodeLane.prunePending (unit)', () {
    test(
      'never touches a dispatched (running) task, even when the predicate '
      'would reject its key',
      () async {
        final progress = PipelineProgress();
        final lane = DecodeLane(width: 1, onBodySettled: progress.markSettled);
        final gate = Completer<void>();
        var ran = false;
        lane.enqueue(
          (LaneTaskKind.payload, 'running'),
          priority: 0,
          body: () async {
            ran = true;
            await gate.future;
          },
        );
        await Future<void>.delayed(Duration.zero);
        expect(ran, isTrue);

        // Predicate rejects everything, including the running key -- prune
        // must find nothing to drop because a dispatched task is already out
        // of `_pending`.
        final count = lane.prunePending((_) => false);
        expect(count, 0);
        expect(lane.debugPendingKeys, isEmpty);

        gate.complete();
        await waitForState(
          progress,
          () => lane.pendingCount == 0 && !lane.isBusy,
          reason: 'the lane to drain',
        );
      },
    );

    test(
      'N2: pruning a pending entry releases NO byte budget -- a pending task '
      'was never charged',
      () async {
        final budget = InflightBytesBudget(maxBytes: 100);
        final progress = PipelineProgress();
        final lane = DecodeLane(
          width: 1,
          budget: budget,
          onBodySettled: progress.markSettled,
        );
        final gate = Completer<void>();

        // Dispatched immediately: charges 60 bytes and holds the only slot.
        lane.enqueue(
          (LaneTaskKind.payload, 'running'),
          priority: 0,
          estimatedBytes: 60,
          body: () async => gate.future,
        );
        await Future<void>.delayed(Duration.zero);
        final usedBeforePrune = budget.inFlightBytes;
        expect(usedBeforePrune, 60);

        // Stays pending: the budget only has 40 bytes left, not enough for
        // another 60-byte task, but that is irrelevant here -- prunePending
        // must not touch the budget at all regardless of estimate.
        lane.enqueue(
          (LaneTaskKind.payload, 'pending'),
          priority: 5,
          estimatedBytes: 60,
          body: () async {},
        );
        expect(lane.debugPendingKeys, [(LaneTaskKind.payload, 'pending')]);

        final count = lane.prunePending((_) => false);
        expect(count, 1);
        expect(
          budget.inFlightBytes,
          usedBeforePrune,
          reason: 'a pruned pending entry held no charge to release',
        );

        gate.complete();
        await waitForState(
          progress,
          () => lane.pendingCount == 0 && !lane.isBusy,
          reason: 'the lane to drain',
        );
      },
    );
  });

  group('ImagePreloadController window-move cancellation (integration)', () {
    // Every item routes onto the serial lane: the loader always answers
    // NeedsRawDecode (as in payload_claim_double_hold_test.dart's harness),
    // which makes `_ensurePayload` treat the outcome as `deferred` and hand
    // the whole load to `DecodeLane` regardless of distance.
    ({
      ImagePreloadController controller,
      Map<String, Completer<DecodedRgba>> gates,
      Future<void> Function(String id) decodeStarted,
      List<String> encoderCalls,
    })
    buildHarness(
      List<PhotoItem> items, {
      required RetentionPolicy retention,
      // TC-1273: the default (6) always takes the rotated path, which since
      // T7 returns its slot inside `decodedRgbaToOrientedFullRes` itself, so
      // it would release regardless of the net under test. (This used to say
      // "already satisfies `canReleaseNativeBuffer`'s rotated-fallback
      // clause"; T8/SR-4 deleted that predicate and the net is now
      // unconditional.) Orientation 1 forces the identity short-circuit
      // (`fullRes.image == null`), which is the only way to isolate P1/P2.
      int exifOrientation = 6,
    }) {
      final gates = <String, Completer<DecodedRgba>>{};
      final starts = <String, Completer<void>>{};
      Completer<void> startFor(String id) =>
          starts.putIfAbsent(id, Completer<void>.new);
      final encoderCalls = <String>[];
      final controller = ImagePreloadController(
        createDisplaySurface: fakeDisplaySurfaceFactory,
        decodeLaneWidth: 1,
        retention: retention,
        payloadEncoder: (rgba, {required width, required height, required quality}) async {
          encoderCalls.add('encode');
          return Uint8List.fromList(tinyPngBytes);
        },
        pointerPayloadEncoder: null,
        imageLoader: (path, {required purpose, int? targetLongEdge}) async =>
            NativeImageNeedsRawDecode(exifOrientation: exifOrientation),
        dngDecoder: (path) async {
          final id = path.split('/').last.split('.').first;
          final gate = gates.putIfAbsent(id, () => Completer<DecodedRgba>());
          final started = startFor(id);
          if (!started.isCompleted) started.complete();
          return gate.future;
        },
      );
      return (
        controller: controller,
        gates: gates,
        decodeStarted: (id) => startFor(id).future,
        encoderCalls: encoderCalls,
      );
    }

    DecodedRgba tinyDecodedWith({void Function()? releaseNative}) =>
        DecodedRgba(
          rgba: Uint8List.fromList(
            List<int>.generate(2 * 2 * 4, (i) => i % 4 == 3 ? 255 : 0),
          ),
          width: 2,
          height: 2,
          releaseNative: releaseNative,
        );

    // TC-1273 -- a decode the window moved past returns its pooled buffer
    // immediately instead of waiting for the NativeFinalizer.
    test(
      'TC-1273: a cancelled in-flight decode returns its native buffer',
      () async {
        final items = paddedItems(2, extension: 'dng');
        final harness = buildHarness(
          items,
          retention: const RetentionPolicy(
            before: 0,
            after: 1,
            payloadByteBudget: 1 << 30,
          ),
          // Identity path (fullRes.image == null): isolates the
          // null-published clause from the rotated-fallback clause.
          exifOrientation: 1,
        );
        final controller = harness.controller;
        addTearDown(controller.dispose);

        var releases = 0;
        final released = Completer<void>();

        controller.preloadImages(
          items: items,
          selectedItemId: items[0].id,
          notifyLoaded: () {},
        );
        await harness.decodeStarted(items[0].id);

        controller.setRetention(
          const RetentionPolicy(before: 0, after: 0, payloadByteBudget: 1 << 30),
        );
        controller.preloadImages(
          items: items,
          selectedItemId: items[1].id,
          notifyLoaded: () {},
        );
        await Future<void>.delayed(Duration.zero);

        harness.gates[items[0].id]!.complete(
          tinyDecodedWith(releaseNative: () {
            releases++;
            if (!released.isCompleted) released.complete();
          }),
        );

        // BOUNDED WAIT on the event itself, not a pump count: a release that
        // never happens must fail loudly, and one that happens late must not
        // flake.
        await released.future.timeout(
          const Duration(seconds: 5),
          onTimeout: () => fail(
            'the cancelled decode never returned its native buffer within 5s',
          ),
        );
        await waitForState(
          controller.progress,
          () => controller.debugCancelledDownstreamCount == 1,
          reason: 'the stale in-flight decode\'s downstream skip to run',
        );
        // Item 1's decode starts only once item 0's lane body has returned
        // (lane width 1), so nothing of item 0 is still running below: a
        // spurious SECOND release would already have been counted.
        await harness.decodeStarted(items[1].id);
        await pumpEventLoop(8);

        expect(releases, 1, reason: 'exactly once, never twice');
        expect(
          harness.encoderCalls,
          isEmpty,
          reason: 'the encoder must never run for a cancelled item',
        );
        expect(controller.payloadFor(items[0].id), isNull);
      },
    );
  });

}

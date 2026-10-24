import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ceyx/ceyx.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/perf/perf_log.dart';
import 'package:halcyon_flutter/services/image_pipeline/decode_lane.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_service.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/pipeline_progress.dart';

import '../../support/event_loop.dart';
import '../../support/preload_fixtures.dart';
import '../../support/fake_display_surface.dart';

/// A body that reports when it starts, and finishes when its completer does.
({Future<void> Function() body, Completer<void> gate, List<String> starts})
    tracked(String name, List<String> starts) {
  final gate = Completer<void>();
  return (
    body: () async {
      starts.add(name);
      await gate.future;
    },
    gate: gate,
    starts: starts,
  );
}

void main() {
  group('decode lane', () {
    test('TC-345 a throwing body does not wedge any runner', () async {
      final progress = PipelineProgress();
      final lane = DecodeLane(width: 2, onBodySettled: progress.markSettled);
      final done = <String>[];
      lane.enqueue(
        (LaneTaskKind.payload, 'bad'),
        priority: 0,
        body: () async => throw StateError('boom'),
      );
      lane.enqueue(
        (LaneTaskKind.payload, 'good'),
        priority: 1,
        body: () async => done.add('good'),
      );
      await waitForState(
        progress,
        () => lane.pendingCount == 0 && !lane.isBusy,
        reason: 'the lane to drain',
      );
      expect(done, ['good']);
    });

  });

  // WP2-H (pool-retire-plan-v2 Task 2.4, 2026-09-08): the
  // former 'decode pool killswitch' tests (removed in 0f61a49) (TC-944) covered
  // `kDecodePoolDefine`/`kDecodePoolEnabled` and the legacy `Isolate.run`
  // fallback arms they selected. Both consts and both legacy arms were
  // deleted from `dng_decode_service.dart` — the pool route is now the only
  // route, unconditionally. That coverage has no surviving subject: there is
  // no longer a spelling to parse or an arm to select between. The dead
  // `decodePoolEnabledFor` free function it used to test was deleted too
  // (user-ruled parking-lot cleanup, task #8, 2026-09-08).

  group('decode pool width sink', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    tearDown(() {
      PerfLog.testSink = null;
      setHalcyonDecodePoolWidth(2);
      debugDecodeWidthRecommendationsOverride = null;
    });

    test(
      'TC-960: setHalcyonDecodePoolWidth sets the pool width AND the native slot '
      'target, and logs the request',
      () {
        final lines = <String>[];
        PerfLog.testSink = lines.add;

        setHalcyonDecodePoolWidth(6);

        expect(CeyxDecodePool.shared.width, 6);
        expect(CeyxDecodePool.shared.nativeSlotTarget, 6);
        expect(lines, contains('lane.native_slots|requested=6'));
      },
    );

    test('TC-961: the Dart width and the native slot target cannot diverge', () {
      for (final w in <int>[1, 3, 5, 8]) {
        setHalcyonDecodePoolWidth(w);
        expect(
          CeyxDecodePool.shared.nativeSlotTarget,
          CeyxDecodePool.shared.width,
          reason: 'width and native slot target are one setting, not two',
        );
        expect(CeyxDecodePool.shared.width, w);
      }
    });

    test(
      'TC-962: a width above the machine recommendation propagates UNCLAMPED '
      '(ruling r-6)',
      () {
        // The machine reports a recommendation of 2 for the default class, and
        // the user asks for the slider maximum of 8. Ruling r-6: the user wins,
        // end to end. If any layer ever starts consulting the recommendation as
        // a clamp, this test is what fails.
        debugDecodeWidthRecommendationsOverride = () => <int>[3, 2, 1];

        final lines = <String>[];
        PerfLog.testSink = lines.add;

        setHalcyonDecodePoolWidth(8);

        expect(CeyxDecodePool.shared.width, 8);
        expect(CeyxDecodePool.shared.nativeSlotTarget, 8);
        expect(lines, contains('lane.native_slots|requested=8'));
        expect(
          halcyonDecodeWidthRecommendations(),
          <int>[3, 2, 1],
          reason: 'the recommendation is still readable — it is just not applied',
        );
      },
    );
  });

  group('image preload controller lane race', () {
    // TC-380 (provisional number -- re-verify against the SOP register at merge).
    // Defect A from docs/logs/2026-08-30/lane-race-arch-verdict.md §1.A:
    // _ensurePayload checks `_loadingKeys.contains(id)` BEFORE the probe await but
    // claims the id AFTER it, so two entrants for the same id both pass the check
    // and both run a source load. The second `_cache.put` replaces the payload
    // object, orphaning the tier-1 ImageCache entry keyed on bytes identity.
    //
    // The race needs no wall-clock timing: `_scheduler.classify` is async, so the
    // first entrant is guaranteed to be suspended at that await when the second
    // entrant runs its check. The loader gate below only holds the first load open
    // long enough for the assertion to be about production, not about timing.

    TestWidgetsFlutterBinding.ensureInitialized();

    List<PhotoItem> items(int count) => List.generate(count, (index) {
      final id = 'IMG_${index.toString().padLeft(4, '0')}';
      return PhotoItem(id: id, files: [File('/tmp/$id.jpg')]);
    });

    test(
      'TC-380 two concurrent entrants for the same id run exactly one load '
      'and never replace the payload object (decode lane width 2)',
      () async {
        final loadsByPath = <String, int>{};
        final gate = Completer<void>();
        final firstLoadStarted = Completer<void>();

        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          decodeLaneWidth: 2,
          imageLoader: (path, {required purpose, int? targetLongEdge}) async {
            loadsByPath[path] = (loadsByPath[path] ?? 0) + 1;
            if (!firstLoadStarted.isCompleted) firstLoadStarted.complete();
            // Hold the FIRST load open so a second entrant, if the claim is
            // still taken after the probe await, has every opportunity to
            // start its own load. Later loads are not gated, so a defective
            // build finishes and is measured rather than hanging.
            if (loadsByPath[path] == 1) {
              await gate.future;
            }
            // A FRESH bytes object per call: two loads therefore produce two
            // distinct payload objects, which is exactly what makes the
            // `identical` assertion below meaningful.
            return NativeImageBytes(Uint8List.fromList([137, 80, 78, 71]));
          },
        );
        addTearDown(controller.dispose);

        final photos = items(6);
        final selected = photos[2];

        // Two navigation passes with NO await in between: both reach
        // `_ensurePayload` for the selected id with `precomputedProbe == null`.
        final first = controller.preloadImages(
          items: photos,
          selectedItemId: selected.id,
          notifyLoaded: () {},
        );
        final second = controller.preloadImages(
          items: photos,
          selectedItemId: selected.id,
          notifyLoaded: () {},
        );

        // Let both entrants get past the probe await before anything lands.
        await firstLoadStarted.future;
        for (var i = 0; i < 8; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        gate.complete();
        await Future.wait([first, second]);

        expect(
          loadsByPath['/tmp/${selected.id}.jpg'],
          1,
          reason:
              'the in-flight claim must be taken BEFORE the probe await, so the '
              'second entrant parks instead of buying a second source load',
        );

        // PHASE 3 settle (settle-only instrument repair): awaiting the two
        // preloadImages futures no longer implies the load has landed -- the
        // pass returns once the window is issued. The single-load and
        // no-replacement assertions around this line are unchanged.
        await waitForState(
          controller.progress,
          () => controller.payloadFor(selected.id) != null,
          reason: 'the contended payload to land',
        );
        final landed = controller.payloadFor(selected.id);
        expect(landed, isNotNull);

        // A late second load would replace the cached payload object and
        // silently orphan the tier-1 ImageCache key (bytes identity).
        await pumpEventLoop(8);
        expect(
          identical(controller.payloadFor(selected.id), landed),
          isTrue,
          reason: 'the payload OBJECT must never be replaced by a second load',
        );
      },
    );
  });
}

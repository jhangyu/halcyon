// Full-resolution convergence of the DISPLAYED photo (viewport-tier removal,
// 2026-10-04). The viewer repaints only when the selected item's per-item
// notifier ticks (`photo_viewport.dart`), so "the registry says full-res is
// resident" is not enough: the notifier must say so too, on every landing
// route. This pins the route the old wrapper-based refresh missed; eviction
// and re-entry are pinned by full_res_band_test.dart TC-1465.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/providers/app_state.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/event_loop.dart';
import '../../support/preload_fixtures.dart';
import '../../support/temp_dirs.dart';
import '../../support/fake_display_surface.dart';

/// A folder of [count] tiny real image files, `f00.jpg`..: the scanner needs
/// real files, the loader below never reads them.
Directory _folder(int count) {
  final dir = makeTempDirSync('halcyon_fullres_conv');
  for (var i = 0; i < count; i++) {
    File('${dir.path}/f${i.toString().padLeft(2, '0')}.jpg')
        .writeAsBytesSync(tinyPngBytes);
  }
  return dir;
}

/// Every load waits on its own per-path gate until the test releases it.
class _GatedLoader {
  final Map<String, Completer<void>> _gates = {};

  Completer<void> _gate(String path) =>
      _gates.putIfAbsent(path, Completer<void>.new);

  void release(String path) {
    final gate = _gate(path);
    if (!gate.isCompleted) gate.complete();
  }

  Future<NativeImageResult> call(
    String path, {
    required ImageRequestPurpose purpose,
    int? targetLongEdge,
  }) async {
    await _gate(path).future;
    // A FRESH bytes object per load: the full-size cache key is bytes
    // identity, so two loads must never share one.
    return NativeImageBytes(Uint8List.fromList(tinyPngBytes));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    clearImageCacheSetUp();
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'TC-1460 double-skip: two navigations inside the debounce onto a COLD '
    'item still converge the displayed photo to full resolution',
    () async {
      final loader = _GatedLoader();
      final timers = ManualTimers();
      final controller = ImagePreloadController(
        createDisplaySurface: fakeDisplaySurfaceFactory,
        scheduleFrameCallback: immediateFrameCallback,
        createTimer: timers.create,
        imageLoader: loader.call,
        dngDecoder: (path) async => fail('cheap rung must not RAW-decode'),
      );
      final state = AppState(preloadController: controller);
      addTearDown(state.dispose);
      final dir = _folder(16);
      addTempDirTeardown(dir);

      await state.loadFolder(dir, targetSelectionId: 'f05');
      final items = state.items;
      final a = items[5], b = items[6], c = items[7];
      expect(state.selectedItemID, a.id);

      // The viewer's subscription, taken before anything lands (as
      // `photo_viewport.dart` does for the selected item).
      final notifier = state.payloadStateFor(c.id);
      final stages = <bool>[notifier.value.displayReady];
      void record() => stages.add(notifier.value.displayReady);
      notifier.addListener(record);
      addTearDown(() => notifier.removeListener(record));

      // Two navigations, each its own pass, both inside the debounce: the
      // test-owned clock does not fire it until the end.
      await pumpEventLoop(8);
      state.selectItem(b.id);
      await pumpEventLoop(8);
      state.selectItem(c.id);
      await pumpEventLoop(8);
      expect(controller.debugSchedulingPassCount, greaterThanOrEqualTo(3),
          reason: 'each navigation must have run its own pass');
      expect(controller.payloadFor(c.id), isNull, reason: 'C must be cold');

      // A was the main photo when its queue-1 job started; a job that lost
      // main ends after its current step and frees queue 1's single slot
      // (plan-four-queues.md §2.4). The gated loader is that step, so A must
      // be released for C's queue-1 job to start; B stays held (checked: C still converges).
      loader.release(a.bestFileToLoad!.path);
      loader.release(c.bestFileToLoad!.path);
      await waitForState(
        controller.progress,
        () => controller.isFullSizeReady(c.id),
        reason: 'C to gain a resident full-size entry',
      );
      // Past the debounce, so the settle sweep has run too.
      expect(timers.activeCount, greaterThan(0),
          reason: 'the navigation debounce must still be pending here');
      timers.fireAll();
      await pumpEventLoop(8);

      expect(
        notifier.value.displayReady,
        isTrue,
        reason: 'the registry holds C at full resolution; the notifier the '
            'viewer repaints from must say so (observed: $stages)',
      );
      final payload = controller.payloadFor(c.id);
      expect(payload, isA<EncodedPayload>());
      final display = state.displayProvider;
      expect(display, isA<MemoryImage>());
      expect(
        identical((display! as MemoryImage).bytes,
            (payload! as EncodedPayload).bytes),
        isTrue,
        reason: 'displayProvider must be the full-size provider for the '
            'retained payload',
      );
    },
  );
}

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/providers/app_state.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/thumbnail_derivation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/event_loop.dart';
import '../../support/preload_fixtures.dart';
import '../../support/rgba_fixtures.dart';
import '../../support/temp_dirs.dart';
import '../../support/fake_display_surface.dart';

/// A loader that never produces bytes for the SIDEBAR purpose, so every item
/// falls to the sidebar's own RAW-decode branch -- the preview-less RAW case.
/// For the PREVIEW purpose it signals "needs a RAW decode" instead of a flat
/// failure: `AppState.selectItem`'s `_preloadImages()` fires a preview load
/// for the same id as an unrelated side effect of `loadFolder`, and a flat
/// `NativeImageFailure` there would land in the PREVIEW permanent-miss set
/// (read by `hasFailed`) regardless of how the sidebar sweep behaves --
/// confounding this file's assertions with a failure they do not exercise.
Future<NativeImageResult> _alwaysFailLoaderPixel(
  String path, {
  required ImageRequestPurpose purpose,
  int? targetLongEdge,
}) async {
  if (purpose == ImageRequestPurpose.preview) {
    return const NativeImageNeedsRawDecode(exifOrientation: 1);
  }
  return const NativeImageFailure('NO_THUMBNAIL', 'no thumbnail for test');
}

Future<Directory> _tempDirWithPixel(List<String> names) async {
  final dir = await makeTempDir('halcyon_sidebar_pixels_');
  for (final name in names) {
    await File(p.join(dir.path, name)).writeAsBytes([1, 2, 3]);
  }
  return dir;
}

void main() {
  group('sidebar pixel thumbnail', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    // TC-370 and TC-373 are RETIRED (2026-08-30, plan Task 6 / amendment
    // E-C1): both asserted that the SIDEBAR ran its own sized RAW decode and
    // stored the resulting PixelPayload. That producer is deleted -- the sidebar
    // derives every tile from the shared q70 payload now. Their replacements are
    // TC-430/TC-431 in the 'sidebar shared payload' group (a tile appears, and one
    // decode serves both tiers) and TC-434 in the 'sidebar lane production' group
    // (a far row's payload is produced on the shared lane).

    test('TC-374 INV-MEM: the sidebar cache stays viewport-bound', () async {
      final names = [for (var i = 0; i < 200; i++) 'f${i.toString().padLeft(3, "0")}.dng'];
      final dir = await _tempDirWithPixel(names);

      final timers = ManualTimers();
      final controller = ImagePreloadController(
        createDisplaySurface: fakeDisplaySurfaceFactory,
        imageLoader: _alwaysFailLoaderPixel,
        // Tiles now come from the shared payload, so the payload producer is
        // what this bound has to survive.
        dngDecoder: (path) async => opaqueRgba(400, 300),
        payloadEncoder: throwingPayloadEncoder,
        scheduleFrameCallback: immediateFrameCallback,
        createTimer: timers.create,
      );
      final state = AppState(preloadController: controller);
      addTearDown(state.dispose);
      await state.loadFolder(dir);
      await state.preloadThumbnails(0, 19);
      // Fires the scroll and navigation debounces and lets every tile they
      // start land.
      await settleWithClock(controller, timers);

      final maxEntries = 20 + 2 * thumbnailPrefetchMargin;
      // Non-vacuity: a bound that nothing ever approaches proves nothing. With
      // the sidebar now driving payload production, tiles must actually appear.
      expect(controller.debugThumbnailCacheLength, greaterThan(0));
      expect(controller.debugThumbnailCacheLength, lessThanOrEqualTo(maxEntries));
      expect(
        controller.debugThumbnailCacheByteCost,
        lessThanOrEqualTo(controller.debugThumbnailCacheLength * 160000),
      );
    });

  });

  group('thumbnail derivation', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    // TC-426
    test('undecodable bytes return without throwing', () async {
      final payload = EncodedPayload(Uint8List.fromList(<int>[0, 1, 2, 3]));
      final derived = await deriveThumbnailPayload(payload);
      // Either null, or the passthrough `sidebarCacheBytes` performs on
      // undecodable input. Both are acceptable; throwing is not.
      expect(derived == null || derived is EncodedPayload, isTrue);
    });
  });
}

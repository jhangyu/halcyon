import 'dart:async';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/providers/app_state.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/sidebar_thumbnail_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/thumbnail_derivation.dart';
import 'package:halcyon_flutter/views/layout/common/photo_thumbnail.dart';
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

    // TC-1486: a decoded thumbnail lives only while a chip listens; the global
    // ImageCache (which holds decoded images for the full-resolution band)
    // never sees it.
    testWidgets('TC-1486 decoded thumbnails never enter the global ImageCache',
        (tester) async {
      await tester.runAsync(() async {
        final imageCache = PaintingBinding.instance.imageCache;
        final payloads = <String, SourcePayload>{
          'encoded, decodeCap set': freshEncodedPayload(),
          'encoded, decodeCap null': freshEncodedPayload(),
          'pixels': PixelPayload(
            rgba: Uint8List(2 * 2 * 4),
            width: 2,
            height: 2,
          ),
        };
        for (final entry in payloads.entries) {
          clearImageCacheSetUp();
          final decodeCap = entry.key == 'encoded, decodeCap set' ? 64 : null;
          final provider = thumbnailProviderFor(
            entry.value,
            decodeCap: decodeCap,
          );
          final decoded = Completer<ImageInfo>();
          final stream = provider.resolve(ImageConfiguration.empty);
          final listener = ImageStreamListener(
            (info, _) => decoded.complete(info),
            onError: (error, _) => decoded.completeError(error),
          );
          stream.addListener(listener);
          final info = await decoded.future;
          expect(imageCache.currentSize, 0, reason: entry.key);
          expect(imageCache.currentSizeBytes, 0, reason: entry.key);
          expect(imageCache.liveImageCount, 0, reason: entry.key);
          expect(imageCache.pendingImageCount, 0, reason: entry.key);
          stream.removeListener(listener);
          info.dispose();
        }
      });
    });

    // TC-370 and TC-373 are RETIRED (2026-08-30, plan Task 6 / amendment
    // E-C1): both asserted that the SIDEBAR ran its own sized RAW decode and
    // stored the resulting PixelPayload. That producer is deleted -- the sidebar
    // derives every tile from the shared q70 payload now. Their replacements are
    // TC-430/TC-431 in the 'sidebar shared payload' group (a tile appears, and one
    // decode serves both tiers) and TC-434 in the 'sidebar lane production' group
    // (a far row's payload is produced on the shared lane).

    test('TC-374 INV-MEM: window tiles plus a 64 MiB least-recently-seen retention area', () async {
      // 1. Cap, on the pure function with the real constant.
      const mebibyte = 1024 * 1024;
      final tiles = <String, SourcePayload>{
        for (var i = 0; i < 80; i++) 'a$i': EncodedPayload(Uint8List(mebibyte)),
        for (var i = 0; i < 5; i++) 'w$i': EncodedPayload(Uint8List(mebibyte)),
      };
      final window = {for (var i = 0; i < 5; i++) 'w$i'};
      final retainedBytes = evictThumbnailRetentionArea(
        tiles,
        window,
        kSidebarThumbnailRetentionAreaByteBudget,
      );
      expect(retainedBytes, lessThanOrEqualTo(kSidebarThumbnailRetentionAreaByteBudget));
      expect(tiles.keys.toSet().containsAll(window), isTrue);
      expect(tiles.containsKey('a15'), isFalse);
      expect(tiles.containsKey('a16'), isTrue);
      expect(tiles.length, 64 + 5);
      expect(evictThumbnailRetentionArea(tiles, window, 0), 0);
      expect(tiles.keys.toSet(), window);

      // 2. Scroll out and back with the full controller.
      final names = [for (var i = 0; i < 200; i++) 'f${i.toString().padLeft(3, "0")}.dng'];
      final dir = await _tempDirWithPixel(names);
      final decodeCounts = <String, int>{};
      final timers = ManualTimers();
      final controller = ImagePreloadController(
        createDisplaySurface: fakeDisplaySurfaceFactory,
        imageLoader: _alwaysFailLoaderPixel,
        dngDecoder: (path) async {
          decodeCounts[p.basename(path)] = (decodeCounts[p.basename(path)] ?? 0) + 1;
          return opaqueRgba(400, 300);
        },
        payloadEncoder: throwingPayloadEncoder,
        scheduleFrameCallback: immediateFrameCallback,
        createTimer: timers.create,
      );
      final state = AppState(preloadController: controller);
      addTearDown(state.dispose);
      await state.loadFolder(dir);

      Future<void> scrollTo(int start) async {
        await state.preloadThumbnails(start, start + 19);
        await settleWithClock(controller, timers);
      }

      // PhotoItem.id is the basename without extension.
      String idAt(int index) => p.basenameWithoutExtension(names[index]);
      String idOf(int index) =>
          state.thumbnailPayloadFor(idAt(index)) == null ? '' : idAt(index);
      // Index 6..39 is inside the first window and outside the navigation
      // retention window around the selected item 0.
      final retainedIndices = [for (var i = 6; i < 40; i++) i];

      await scrollTo(0);
      for (final i in retainedIndices) {
        expect(idOf(i), isNotEmpty, reason: 'tile ${names[i]} produced in the first window');
      }

      await scrollTo(150);
      final retentionBytes = controller.debugThumbnailRetentionAreaByteCost;
      // Non-vacuity: tiles left the window and are held.
      expect(retentionBytes, greaterThan(0));
      expect(retentionBytes, lessThanOrEqualTo(kSidebarThumbnailRetentionAreaByteBudget));
      expect(idOf(10), isNotEmpty);
      // Retention-area tiles never keep a payload alive.
      for (final i in retainedIndices) {
        expect(
          state.debugRetentionIds.contains(idAt(i)),
          isFalse,
          reason: '${names[i]} is outside every retention window',
        );
      }

      await scrollTo(0);
      // Scroll away to fill the area.
      final producedBefore = {for (final i in retainedIndices) i: decodeCounts[names[i]] ?? 0};
      final tilesBefore = {for (final i in retainedIndices) i: state.thumbnailPayloadFor(idAt(i))};
      await scrollTo(150);
      expect(controller.debugThumbnailRetentionAreaByteCost, greaterThan(0));

      // Back within the cap: served from the area, zero new payload production.
      await scrollTo(0);
      for (final i in retainedIndices) {
        expect(
          decodeCounts[names[i]] ?? 0,
          producedBefore[i],
          reason: '${names[i]} was served from the retention area',
        );
        // Payloads can stay cached, so a zero decode count alone could also mean
        // "re-derived from a cached payload": the very same tile object proves
        // the tile was kept, not rebuilt.
        expect(
          identical(state.thumbnailPayloadFor(idAt(i)), tilesBefore[i]),
          isTrue,
          reason: '${names[i]} is the same tile object as before the scroll-away',
        );
      }

      // Folder switch releases the area.
      await scrollTo(150);
      expect(controller.debugThumbnailRetentionAreaByteCost, greaterThan(0));
      await state.loadFolder(dir);
      expect(controller.debugThumbnailRetentionAreaByteCost, 0);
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

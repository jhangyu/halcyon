import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';

import '../../support/loader_stubs.dart';
import '../../support/preload_fixtures.dart';
import '../../support/fake_display_surface.dart';

// --- helpers for the 'image preload controller folder generation' group ---
/// P2 folder gate. No FFI decode is cancellable, so `reset()` cannot stop an
/// in-flight expensive load -- it can only clear the maps that load is about to
/// write into. These cases pin what happens to the load that lands afterwards.
///
/// Why it matters concretely: [PhotoItem.id] is a user-controlled FILENAME, so
/// a stale failure landing after a folder switch would latch a same-named file
/// in the NEW folder as "unreadable for this session".

Future<Uint8List> _encodeRealPngFolderGen(int width, int height) async {
  final rgba = Uint8List(width * height * 4);
  for (var i = 3; i < rgba.length; i += 4) {
    rgba[i] = 0xFF;
  }
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    rgba,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  final image = await completer.future;
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return byteData!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('image preload controller folder generation', () {
    List<PhotoItem> makeItems() => List.generate(14, (i) {
      final id = 'IMG_${i.toString().padLeft(4, '0')}';
      return PhotoItem(id: id, files: [File('/tmp/$id.dng')]);
    });

    Future<Uint8List> fakeJpegEncoder(
      Uint8List rgba, {
      required int width,
      required int height,
      required int quality,
    }) => _encodeRealPngFolderGen(width, height);

    /// Alpha MUST be opaque: a zero-filled buffer trips the debug-only alpha
    /// assert in decoded_rgba_image_provider.dart and turns every item into a
    /// permanent miss for a reason none of these cases is about.
    DecodedRgba opaqueDecoded() {
      final rgba = Uint8List(64 * 48 * 4);
      for (var i = 3; i < rgba.length; i += 4) {
        rgba[i] = 0xFF;
      }
      return DecodedRgba(rgba: rgba, width: 64, height: 48);
    }

    test(
      'TC-939 a decode superseded by a folder switch writes NO permanent miss '
      'and leaves the item re-requestable',
      () async {
        final release = Completer<void>();
        final blockedDecodeStarted = Completer<void>();
        var supersede = true;

        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: needsRawDecodeLoader,
          dngDecoder: (path) async {
            if (!supersede) return opaqueDecoded();
            if (!blockedDecodeStarted.isCompleted) {
              blockedDecodeStarted.complete();
            }
            // Blocks until the folder has already been switched, then fails --
            // exactly what the pool's generation gate does to a superseded
            // decode (it throws CeyxPoolDiscardedException).
            await release.future;
            throw StateError('superseded decode');
          },
          payloadEncoder: fakeJpegEncoder,
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(32, 32);

        final items = makeItems();
        await controller.preloadImages(
          items: items,
          selectedItemId: items[5].id,
          notifyLoaded: () {},
        );
        // Without a started decode this case would be vacuous.
        await blockedDecodeStarted.future;

        // THE FOLDER SWITCH, with the decode still in flight.
        controller.reset();
        supersede = false;
        release.complete();
        // Let the superseded decode land and be refused.
        await waitForIdle(controller);

        expect(
          controller.hasFailed(items[5].id),
          isFalse,
          reason:
              'a decode belonging to the PREVIOUS folder latched an id in the '
              'new one as unreadable-for-the-session',
        );
        expect(controller.payloadFor(items[5].id), isNull);

        // Re-requestable in the new generation: nothing about the refusal may
        // wedge the id (no stuck _loadingKeys claim, no hung future).
        await controller.preloadImages(
          items: items,
          selectedItemId: items[5].id,
          notifyLoaded: () {},
        );
        await waitForState(
          controller.progress,
          () => controller.payloadFor(items[5].id) != null,
          reason: 'the item could not be loaded again after the folder '
              'switch: the superseded decode left state behind that blocks a '
              'fresh attempt',
        );
      },
    );

    test(
      'TC-977 a folder switch DURING the issue pass produces zero cache writes '
      'for the old folder (Phase 3 risk R4)',
      () async {
        // Phase 3 made preloadImages a synchronous-issue scheduler: it returns
        // while every window slot is still suspended at its own content probe.
        // That created a window that did not exist before -- "switched folders
        // mid-ISSUE", as opposed to TC-939's "mid-DECODE" -- and the per-slot
        // `_previewGeneration` guard inside `_issueWindowItem` is what closes
        // it. Without that guard the suspended probes would resume after
        // `reset()` and route their items, writing the OLD folder's payloads
        // into the fresh generation.
        var loaderCalls = 0;

        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: (path, {required purpose, int? targetLongEdge}) async {
            loaderCalls++;
            return NativeImageBytes(await _encodeRealPngFolderGen(8, 8));
          },
          payloadEncoder: fakeJpegEncoder,
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(32, 32);

        final items = makeItems();
        // Returns with the whole window issued and NOTHING landed: every slot
        // is still inside its probe. This is the state the guard must survive.
        await controller.preloadImages(
          items: items,
          selectedItemId: items[5].id,
          notifyLoaded: () {},
        );
        expect(
          controller.payloadFor(items[5].id),
          isNull,
          reason:
              'precondition: the pass must still be mid-issue, or this case '
              'is testing the mid-decode path TC-939 already covers',
        );

        // THE FOLDER SWITCH, mid-issue.
        controller.reset();
        // Every suspended probe resumes, and any slot that is going to route
        // itself does so before the pipeline goes idle.
        await waitForIdle(controller);

        for (final item in items) {
          expect(
            controller.payloadFor(item.id),
            isNull,
            reason:
                '${item.id}: a slot issued for the PREVIOUS folder published a '
                'payload into the new generation',
          );
          expect(
            controller.hasFailed(item.id),
            isFalse,
            reason: '${item.id}: a superseded slot latched a permanent miss',
          );
        }
        expect(
          controller.debugTierTwoKeyIds,
          isEmpty,
          reason:
              'zero full-size ImageCache writes for the old folder: the '
              'publish is landing-driven, so a routed stale slot would show '
              'up here even if its payload were evicted again',
        );

        // Anti-vacuity: the same wiring DOES produce payloads when no folder
        // switch intervenes, so the nulls above mean "refused", not "the
        // fixture never worked".
        final control = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: (path, {required purpose, int? targetLongEdge}) async =>
              NativeImageBytes(await _encodeRealPngFolderGen(8, 8)),
          payloadEncoder: fakeJpegEncoder,
        );
        addTearDown(control.dispose);
        control.updateTargetSize(32, 32);
        await control.preloadImages(
          items: items,
          selectedItemId: items[5].id,
          notifyLoaded: () {},
        );
        await waitForState(
          control.progress,
          () => control.payloadFor(items[5].id) != null,
          reason: 'the control controller never published: this case cannot '
              'distinguish a refused write from a broken fixture',
        );
        // MEASURED, NOT ASSUMED (this assertion was written as
        // `greaterThan(0)` first and observed to fail with 0): the guard sits
        // BETWEEN the probe and the routing call, so a superseded slot is
        // refused before it can ask the loader for anything at all. Zero source
        // work bought for the old folder is the stronger form of "zero cache
        // writes", so it is pinned rather than explained away. The control
        // controller above -- same wiring, same items, no reset -- is what
        // proves the fixture can reach the loader.
        expect(
          loaderCalls,
          isZero,
          reason:
              'a superseded slot bought source work for the old folder: the '
              'generation guard must refuse it before the loader is asked',
        );
      },
    );
  });
}

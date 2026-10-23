import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload_cache.dart';
import 'dart:io';
import 'dart:ui' as ui;
import '../../support/loader_stubs.dart';

// --- helpers for the 'image preload window' group ---
// Precache-span guarantees (AC2, AC3) and the SERIAL LANE law (TC-098a..d).
//
// The spans under test:
//   * the retention window (-3..+5) holds payloads only; there is no
//     screen-resolution decoded tier (removed 2026-10-04, memory.md AD-072);
//   * tier-2 (full size) covers the -1..+2 full-resolution band via
//     `kFullResolutionBandBefore`/`kFullResolutionBandAfter` (AD-072; it was
//     +/-1 under WP4.2/S3.2 and the forward-biased -1..+3 before that),
//     behind the frozen 250ms navigation debounce. Forward-biased for the
//     same reason retention is (-3..+5): browsing is overwhelmingly forwards.
//
// What changed on 2026-08-26 (user ruling; contract at
// docs/logs/2026-08-26/serial-lane-unification-contract.md): the +/-1
// "expensive startup radius" is GONE. An expensive (no-preview RAW) item is
// eligible in exactly the same slots as a cheap one; the only difference left
// is the concurrency mode of payload production -- cheap in parallel, expensive
// one at a time on the shared serial lane, near-to-far from the selection.
// TC-098 used to be the mechanical guard for the opposite claim ("no payload
// and no decode beyond +/-1"); it is replaced below by TC-098a..d, which pin
// the four properties of the new law: full-window fill, single flight, start
// order, and mid-queue reprioritisation.

/// Whether every slot of the -3..+5 retention window around [selected] holds a
/// payload. Derived from the retention constants, never hand-written.
bool controllerWindowFilled(
  ImagePreloadController controller,
  List<PhotoItem> items,
  int selected,
) {
  for (var d = -kRetentionBefore; d <= kRetentionAfter; d++) {
    final index = selected + d;
    if (index < 0 || index >= items.length) continue;
    if (controller.payloadFor(items[index].id) == null) return false;
  }
  return true;
}

// --- helpers for the 'image preload stage overlap' group ---
// Plan Task 12 (S4): the stage-overlap guarantee and the bytes-in-flight bound.
//
// TC-841 / TC-842 / TC-839b
// (docs/logs/2026-09-03/plan-decode-optimizations.md).
//
// TC-841 is the mechanical PROOF that P3's stage split actually pipelines:
// before it, a lane task was decode-then-encode, so decode(B) could not begin
// until encode(A) had finished and the two intervals were strictly disjoint.
//
// Ticks are a monotonic counter, NOT a clock: every assertion is about ORDER,
// which is deterministic. No assertion here reads wall-clock time.

/// One recorded stage interval.
typedef Tick = ({String stage, String id, int enter, int exit});

/// A 4x4 OPAQUE RGBA frame (64 bytes). Alpha is 0xFF because the identity
/// short-circuit asserts sampled opacity in debug.
DecodedRgba decodedFixture() {
  final rgba = Uint8List(4 * 4 * 4);
  for (var i = 3; i < rgba.length; i += 4) {
    rgba[i] = 0xFF;
  }
  return DecodedRgba(rgba: rgba, width: 4, height: 4);
}

/// Four RAW items: enough for the lane to still have work queued once the
/// first hand-off has happened, which is what makes the overlap observable.
List<PhotoItem> fourRawItems() => rawItems(['a', 'b', 'c', 'd']);

ImagePreloadController buildController({
  required Future<DecodedRgba> Function(String path) decoder,
  required Future<Uint8List> Function(
    Uint8List rgba, {
    required int width,
    required int height,
    required int quality,
  })
  encoder,
  int decodeLaneWidth = 1,
  int? inflightByteBudget,
}) {
  return ImagePreloadController(
    imageLoader: needsRawDecodeLoader,
    dngDecoder: (path) => decoder(path),
    payloadEncoder: encoder,
    decodeLaneWidth: decodeLaneWidth,
    inflightByteBudget: inflightByteBudget,
  );
}

Future<void> pumpWallMillis([int rounds = 40]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

// --- helpers for the 'image preload controller sequential decode retention' group ---
// Amendment-3 scheduling controls. This historical-lane file is committed on
// top of untouched production 0e6407e so its RED is a genuine pre-fix result.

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

// --- helpers for the 'image preload reset tier one evict' group ---
// --- helpers for the 'image preload reencode tier two' group ---
// Phase 13 (one-buffer payload re-encode) tier-2 rebuild tests.
//
// Contract: docs/logs/2026-08-30/plan-payload-reencode.md Task 4, TC-366/367.
//
// TC-366 is the headline claim of the phase: once a no-preview RAW's
// full-resolution pixels have been re-encoded into a retained JPEG
// (EncodedPayload), a tier-2 rebuild after eviction reads that retained
// bitstream instead of paying for a second FFI decode. TC-367 proves the
// test discriminates: with re-encoding disabled the same navigation script
// costs a second decode, exactly as it did before this phase.
//
// Modelled on the 'image preload controller dual window tier2' group's fakes (image_preload_controller_test.dart)
// and navigation helpers -- same fake loader/decoder shapes, no new harness.
//
// DEVIATION FROM THE PLAN'S LITERAL SCRIPT (documented per team-lead request):
// the plan's Task 4 step 1 sketch navigates 0 -> 9 -> 0 ("slides out of BOTH
// windows"). With the default retention floor (before=3, after=5) and a
// 14-item all-RAW list, navigating to index 9 evicts item[0] from RETENTION
// entirely (window becomes [6,13]), not merely from its tier-2 entry -- so a
// second FFI decode becomes a genuine, CORRECT requirement regardless of
// whether re-encoding is on, and the plan's literal script cannot discriminate
// the claim TC-366 is meant to test (self-defeating as written). This test
// instead navigates 0 -> 3 -> 0: at currentIndex=3, retention (-3..+5) still
// covers item[0] (3-3==0, so it stays retained), while the tier-2 band
// (-1..+2) does NOT (backward distance 3 > kFullResolutionBandBefore=1) --
// so ONLY item[0]'s tier-2 ImageCache entry is
// evicted,
// its payload survives, which is the actual precondition "tier-2 entry
// evicted, payload retained" the plan's prose names. The setup is verified
// in-test (assertion that item[0]'s tier-2 entry is actually gone after the
// move) rather than assumed.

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

    /// Waits until [predicate] holds, or fails with [reason].
    Future<void> until(bool Function() predicate, String reason) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!predicate()) {
        if (DateTime.now().isAfter(deadline)) fail(reason);
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test(
      'TC-939 a decode superseded by a folder switch writes NO permanent miss '
      'and leaves the item re-requestable',
      () async {
        final release = Completer<void>();
        var blockedDecodeStarted = false;
        var supersede = true;

        final controller = ImagePreloadController(
          imageLoader: needsRawDecodeLoader,
          dngDecoder: (path) async {
            if (!supersede) return opaqueDecoded();
            blockedDecodeStarted = true;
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
        await until(
          () => blockedDecodeStarted,
          'the expensive decode never started; this case would be vacuous',
        );

        // THE FOLDER SWITCH, with the decode still in flight.
        controller.reset();
        supersede = false;
        release.complete();
        // Let the superseded decode land and be refused.
        await Future<void>.delayed(const Duration(milliseconds: 200));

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
        await until(
          () => controller.payloadFor(items[5].id) != null,
          'the item could not be loaded again after the folder switch: the '
          'superseded decode left state behind that blocks a fresh attempt',
        );
      },
    );

    test('TC-940 a SUCCESSFUL decode that lands after a folder switch is dropped, '
        'not published into the new folder', () async {
      final release = Completer<void>();
      var blockedDecodeStarted = false;

      final controller = ImagePreloadController(
        imageLoader: needsRawDecodeLoader,
        dngDecoder: (path) async {
          blockedDecodeStarted = true;
          await release.future;
          return opaqueDecoded();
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
      await until(() => blockedDecodeStarted, 'the decode never started');

      // Anti-vacuity: prove the SAME wiring publishes a payload when no folder
      // switch intervenes, so a null below means "dropped", not "never worked".
      final control = ImagePreloadController(
        imageLoader: needsRawDecodeLoader,
        dngDecoder: (path) async => opaqueDecoded(),
        payloadEncoder: fakeJpegEncoder,
      );
      addTearDown(control.dispose);
      control.updateTargetSize(32, 32);
      await control.preloadImages(
        items: items,
        selectedItemId: items[5].id,
        notifyLoaded: () {},
      );
      await until(
        () => control.payloadFor(items[5].id) != null,
        'the control controller never published: this case cannot distinguish '
        'a dropped payload from a broken fixture',
      );

      controller.reset();
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      // HONESTY NOTE (measured, not assumed): this case still passes with the
      // folder gate mutated OFF. A stale SUCCESS was ALREADY refused, by the
      // "left the window while the load was in flight" early-out -- `reset()`
      // empties `_navRetentionIds` and the sidebar's wanted set, so
      // `_retentionIds` (:320) no longer contains the id. So this is a
      // REGRESSION PIN for existing behaviour plus the gate's defence in
      // depth, NOT proof of the gate. The gate's own proof is TC-939: the
      // permanent-miss branch sits in the `else if (!outcome.deferred)` arm,
      // which no retention check guards, and that case DOES go red when the
      // gate is disabled.
      expect(
        controller.payloadFor(items[5].id),
        isNull,
        reason:
            'a payload decoded for the previous folder was published into the '
            'new one',
      );
      expect(controller.hasFailed(items[5].id), isFalse);
    });

    test(
      'TC-977 a folder switch DURING the issue pass produces zero cache writes '
      'for the old folder (Phase 3 risk R4)',
      () async {
        // Phase 3 made preloadImages a synchronous-issue scheduler: it returns
        // while every window slot is still suspended at its own content probe.
        // That created a window that did not exist before -- "switched folders
        // mid-ISSUE", as opposed to TC-939/TC-940's "mid-DECODE" -- and the
        // per-slot `_previewGeneration` guard inside `_issueWindowItem` is what
        // closes it. Without that guard the suspended probes would resume after
        // `reset()` and route their items, writing the OLD folder's payloads
        // into the fresh generation.
        var loaderCalls = 0;

        final controller = ImagePreloadController(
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
              'is testing the mid-decode path TC-939/940 already cover',
        );

        // THE FOLDER SWITCH, mid-issue.
        controller.reset();
        // Generous: every suspended probe resumes, and any slot that is going
        // to route itself has long since done so.
        await Future<void>.delayed(const Duration(milliseconds: 300));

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
        await until(
          () => control.payloadFor(items[5].id) != null,
          'the control controller never published: this case cannot '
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

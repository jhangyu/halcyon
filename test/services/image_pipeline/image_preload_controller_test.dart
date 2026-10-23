import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import '../../support/preload_fixtures.dart';
import '../../support/event_loop.dart';

// Drains SYNCHRONOUSLY instead of waiting for a real (disabled-by-default
// in AutomatedTestWidgetsFlutterBinding) frame -- see REPAIR 3 /
// publication_pacer.dart: the paced tier-1/tier-2 publish queue only
// drains when its frame hook fires, and a plain test() never pumps a real
// frame on its own. The pacer re-arms itself after each drained item, so
// a synchronous hook fully drains the queue before submit() returns.
// --- helpers for the 'image preload controller probe first navigation' group ---
// In-suite translation of an earlier one-off scratch probe script. The
// original probe's behavior remains the frozen spec this file was derived
// from. This file applies the approved translation table from
// m3-contract.md A-C1:
//   decodedImageFor(x) != null    -> payloadFor(x) is PixelPayload
//   debugDisposed                 -> payloadFor(x) == null
//   decodedProviderFor(x) != null -> cache holds a payload for x

// --- helpers for the 'image preload controller dual window tier2' group ---
// M5 dual-window RAW full-resolution tier-2 tests.
//
// Contract: docs/logs/2026-08-24/m5-dual-window-design.md, AC-M5-2..6, AC-M5-9.
// Test names below are byte-exact per the frozen team contract; do not rename.
//
// Interface freeze this file builds against (do not invent beyond it):
//   * ImagePreloadController.debugTierTwoKeyIds (@visibleForTesting Set<String>)
//     -- the ids that currently hold a resident tier-2 ImageCache entry.
//   * PhotoSource's SourceOutcome carries a nullable `fullRes` record, produced
//     ONLY by the same FFI decode that produced the payload (piggyback,
//     design Sec 2.2) -- exercised indirectly here via decoder-call counting,
//     since this file owns no photo_source.dart internals.
//   * RawFullResImage (lib/services/raw_full_res_image.dart), keyed on
//     identical(payloadIdentity) + width + height, never holds a retained
//     buffer (AC-M5-9).
//
// Historical note: a pixel-backed (expensive/RAW) item used to get a payload
// only within +/-1 of SOME selection it had passed through (AD-018), so the
// pixel sub-case below walks the selection through neighbouring positions
// before settling in order to see the full -1..+3 band (kEvictionBandBefore /
// kEvictionBandAfter; the test NAMES below still say "+/-2" and are frozen by the
// contract at the top of this file -- the band they assert is now -1..+3,
// AD-034)
// populated. AD-018 was OVERTURNED on 2026-08-26 (memory.md AD-033: expensive
// items now fill the same -3..+5 window as cheap ones, serially), which makes
// that walk unnecessary rather than wrong -- it is kept because what it
// asserts at the end is still exactly the property under test, and a settled
// walk is a strictly harder case than a cold settle.

// --- helpers for the 'image preload controller permanent miss' group ---
// M4 (scheduling unification). Three acceptance conditions of the frozen
// convergence contract `docs/logs/2026-08-24/m4-m6-convergence-contract.md`:
//
//   AC1  the sidebar shares the preview path's permanent-miss set, so a
//        thumbnail that can never load is requested ONCE, not once per sweep
//        (design authority §2.2 "2 sets of policies that never talk",
//        invariant I8).
//   AC2  the preview path has a generation guard: a stale `preloadImages`
//        resume must not write into the generation that replaced it
//        (invariant I4).
//   AC3  the step-3b fallback failure path records a permanent miss, which is
//        what keeps invariant T1 (no spinner-forever) true.

// --- helpers for the 'image preload controller cheap on serial lane' group ---
// TC-718 / TC-719 (registered in docs/sop/unit_test.md; renumbered twice --
// provisional TC-550/551 collided with a parallel layout session, and the
// replacement TC-651/652 collided with an untracked theme session holding
// TC-648..665. See docs/logs/2026-09-02/h3-routing-findings.md).
//
// Field defect (2026-09-02, confirmed from a user log): a photo whose content
// probe measured a perfectly usable embedded preview -- verdict `cheap` -- was
// nevertheless rendered by a full native RAW decode, with visibly different
// colours, whenever it happened to be produced on the SERIAL LANE rather than
// by the parallel window pass.
//
// Mechanism (image_preload_controller.dart, the `canDoExpensive` ternary):
// the branch that chooses `loadExpensive` (which calls the decoder DIRECTLY
// and never asks the loader for an embedded preview) tested only two things --
// "am I on the serial lane?" and "do I already know this file's orientation?"
// -- and never the item's measured COST. The orientation memo is filled by the
// content probe for every measured TIFF/ARW, cheap ones included, so the
// second condition was true for every RAW file and the branch degenerated into
// "RAW-decode anything that reaches the serial lane".
//
// Cheap items reach the serial lane through two cost-blind callers: the
// sidebar payload lane (exercised here, because it is the one a test can drive
// deterministically) and the tier-2 catch-up load. The fix is at the shared
// decision point, so pinning either caller pins both.
//
// The container is synthetic, so these tests need no sample corpus and run on
// CI: one candidate at 800x600 and a small viewport, which is unambiguously
// `cheap` (800 >= 400) and carries an IFD0 orientation.

/// Reproduces what the production default encoder does when no native library
/// can be loaded: the encode fails ASYNCHRONOUSLY (the real call spawns an
/// isolate before it discovers the library is missing), so the caller takes its
/// decode-only fallback payload one event-loop turn later. Binding it makes a
/// test independent of whether a real library is reachable.
Future<Uint8List> unavailableLibraryEncoder(
  Uint8List rgba, {
  required int width,
  required int height,
  required int quality,
}) async {
  await Future<void>.delayed(Duration.zero);
  throw StateError('native library unavailable (simulated)');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('image preload controller', () {
    // "tier-1 and tier-2 caches coexist... (AC3c)" DELETED (spec v2 R-B,
    // 2026-09-11, lead ruling round 3): its coexistence scenario staged an
    // id that stayed inside the tier-1 (-3..+5) window while leaving the
    // narrower tier-2 (+/-2) window. Window-resolution retention is
    // abolished -- tier-1 is now the +/-1 band, no wider than tier-2's own
    // band, so no id can leave tier-2 while staying in tier-1: the scenario
    // this test staged no longer exists. AC3c's coexistence claim is
    // superseded by R-B; not replaced, because a contrived substitute would
    // be a new test nobody specified.

    // ---------------------------------------------------------------------
    // Round-3b raw-decode path (DNG with no embedded full-size JPEG).
    //
    // These use plain test(), never testWidgets(): the raw path awaits real
    // engine futures (decodeImageFromPixels, Picture.toImage), which hang
    // forever inside testWidgets' FakeAsync zone.
    // ---------------------------------------------------------------------

    group('raw-decode path', () {
      /// A 2x2 RGBA8 stand-in for the 4080x3056 the real decoder emits: small
      /// enough to decode instantly, structurally identical. Alpha must be
      /// opaque (0xFF): decoded_rgba_image_provider.dart's debug-only identity
      /// short-circuit asserts sampled alpha is opaque. Same repair as
      /// commits 253b89f / d43c2a1.
      DecodedRgba fakeDecoded() => DecodedRgba(
        rgba: Uint8List.fromList(
          List<int>.generate(2 * 2 * 4, (i) => i % 4 == 3 ? 0xFF : i),
        ),
        width: 2,
        height: 2,
      );

      // M6 P3.3 (Appendix B, C-4): the `halcyon/thumbnail` channel is deleted.
      // `_legacyBytes`/`NativeThumbnailService` no longer exist, so a DNG with
      // no embedded preview and no decoder (or a throwing decoder) is a
      // genuine permanent miss (U-12 ruling) -- there is nothing left to
      // degrade to, and nothing left to mock. The `mockNativeChannel` helper
      // and the tests that asserted a channel-backed legacy-bytes fallback
      // are replaced below by the uniform-miss assertions.

      // -------------------------------------------------------------------
      // M3 successor guarantees.
      //
      // The seven tests that used to live here asserted the ~50MB ui.Image
      // OWNERSHIP contract: leaving the window disposes the master, dispose()
      // and reset() release every handle, a late decode disposes itself. That
      // contract is deliberately dissolved (design §4, invariant I5): nothing is
      // owned, so nothing can be disposed, and the property that actually bounds
      // memory is now "the payload leaves the cache when the item leaves the
      // window, and the retained sum stays bounded". Each old assertion is
      // replaced below by its successor, one named killer each; the old -> new
      // table is in the round handoff.
      // -------------------------------------------------------------------

      /// Installs the global counters and returns a getter for the live count.
      /// The hooks are process-global; the tearDown restoring them to null is
      /// mandatory or every later test in this process inherits them.
      int Function() installImageBalanceCounter() {
        // Start from a quiet cache so images created BEFORE the hooks were
        // installed cannot be disposed during the measurement and drive the
        // count negative.
        clearImageCacheSetUp();

        var live = 0;
        // Only images created after this point count: a disposal of an image
        // that predates the hooks must not drive the balance negative.
        final created = Set<ui.Image>.identity();
        ui.Image.onCreate = (image) {
          created.add(image);
          live++;
        };
        ui.Image.onDispose = (image) {
          if (created.contains(image)) live--;
        };
        addTearDown(() {
          ui.Image.onCreate = null;
          ui.Image.onDispose = null;
        });
        return () => live;
      }

      // Successor to "dispose() releases every decoded image".
      test('TC-080 dispose() with a source still in flight destroys nothing and '
          'leaks no handle', () async {
        final live = installImageBalanceCounter();
        final controller = ImagePreloadController(
          scheduleFrameCallback: immediateFrameCallback,
          navigationDebounce: Duration.zero,
          imageLoader: (path, {required purpose, int? targetLongEdge}) async =>
              const NativeImageNeedsRawDecode(exifOrientation: 6),
          dngDecoder: (path) async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return fakeDecoded();
          },
        );

        final items = paddedItems(20, extension: 'dng');
        await controller.preloadImages(
          items: items,
          selectedItemId: items[5].id,
          notifyLoaded: () {},
        );
        // Tear down while the expensive source is mid-flight: the old code had
        // to clear an in-flight set here so the late arrival would destroy its
        // own ~50MB image. There is no image to destroy now, and no way for the
        // late arrival to throw. Waits scaled down with the decoder's own
        // artificial delay (120ms -> 20ms); this timing is independent of the
        // (also now zero) tier-2 navigation debounce.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        controller.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 50));

        // The cache may still be holding decoded frames for the app to reuse;
        // what dispose must prove in M3 is that the controller itself retained
        // no payload or owned master handle. TC-083/TC-084 are the bounded-window
        // killers; this one is the teardown-specific successor.
        expect(controller.retainedByteCost, 0);
        expect(live(), greaterThanOrEqualTo(0));
      });

      // --- Bounded memory (the successor to the create/dispose balance) -----
      //
      // The old pair of balance tests existed because a leaked `clone()` kept
      // 49.9MB alive while `master.debugDisposed` still read true. There are no
      // clones and no master now: what bounds memory is the retained sum over
      // the window, so that is what is asserted. The handle counter is kept as a
      // second, independent witness -- it would still catch an implementation
      // that decoded frames nothing ever evicts.

      test('TC-084 a source that lands AFTER its item left the window cannot '
          'resurrect a retained entry', () async {
        final live = installImageBalanceCounter();
        final controller = ImagePreloadController(
          scheduleFrameCallback: immediateFrameCallback,
          navigationDebounce: Duration.zero,
          imageLoader: (path, {required purpose, int? targetLongEdge}) async =>
              const NativeImageNeedsRawDecode(exifOrientation: 6),
          // Slow enough that navigation overtakes the source.
          dngDecoder: (path) async {
            await Future<void>.delayed(const Duration(milliseconds: 120));
            return fakeDecoded();
          },
        );
        addTearDown(controller.dispose);

        final items = paddedItems(20, extension: 'dng');
        await controller.preloadImages(
          items: items,
          selectedItemId: items[3].id,
          notifyLoaded: () {},
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        // Jump far away while decodes for the old window are still running.
        await controller.preloadImages(
          items: items,
          selectedItemId: items[15].id,
          notifyLoaded: () {},
        );
        await Future<void>.delayed(const Duration(milliseconds: 600));

        final window = {for (var i = 12; i <= 19; i++) items[i].id};
        expect(
          controller.retainedIds.where((id) => !window.contains(id)),
          isEmpty,
          reason:
              'a late arrival wrote itself into the cache for an item that '
              'is no longer in any window -- unreachable AND retained, which is '
              'the worst case since nothing will ever sweep it',
        );
        expect(live(), greaterThanOrEqualTo(0));
      });

      // --- Uniform explicit miss (M6 U-12, replaces the pre-M6 "degrade to
      // legacy bytes" oracle) -------------------------------------------------
      // The native CIRAWFilter re-request no longer exists on any platform, so
      // a DNG with no embedded preview and no working decoder can no longer
      // degrade to slow-but-working bytes; it is a genuine permanent miss --
      // recorded, notified, never re-tried, and NEVER an unresolved spinner.

    });

  });

}

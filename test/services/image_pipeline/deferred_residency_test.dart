// Tasks 3 and 4 (compressed-residency v2): the deferred full-size decode+encode
// path, and the ONE controlled payload replacement it feeds.
//
// Spec v2 §3.2 / AC-5. A slot that could not produce its full-size JPEG at
// re-encode time keeps a TEMPORARY PixelPayload and gets a background-priority
// job that produces the JPEG and replaces the payload. The replacement is the
// most dangerous write in this round: payload object identity is the tier-1
// ImageCache key AND the tier-2 registry's readiness anchor, so the swap must
// retire both BEFORE it lands (spec §4, ordered retire-then-put).
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/decode_lane.dart';
import 'package:halcyon_flutter/services/image_pipeline/deferred_full_size_encoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/frame_bytes.dart';
import 'package:halcyon_flutter/services/image_pipeline/inflight_bytes_budget.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_reencoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/pipeline_progress.dart';

import '../../support/event_loop.dart';
import '../../support/preload_fixtures.dart';
import '../../support/loader_stubs.dart';
import '../../support/rgba_fixtures.dart';
import '../../support/fake_display_surface.dart';

/// The deferred full-size encode is OPT-IN at the controller (null supplier =>
/// abandon before decoding), so every controller in THIS file -- the file that
/// exists to exercise that path -- must bind the supplier EXPLICITLY. These
/// two named decoders exist so the `dngDecoder` and the `deferredEncodeDecoder`
/// arguments can be the SAME object, which is what production does.
Future<DecodedRgba> _decode60x40(String path) async => opaqueRgba(60, 40);

Future<DecodedRgba> _decode6000x4000(String path) async => opaqueRgba(6000, 4000);

PixelPayload _pixels(int width, int height) => PixelPayload(
  rgba: Uint8List(width * height * 4),
  width: width,
  height: height,
);

void main() {
  late ImageCache imageCache;
  late int originalMaximumSizeBytes;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    imageCache = PaintingBinding.instance.imageCache;
    originalMaximumSizeBytes = imageCache.maximumSizeBytes;
    imageCache.maximumSizeBytes = 256 << 20;
    imageCache.clear();
    imageCache.clearLiveImages();
  });

  tearDown(() {
    imageCache.maximumSizeBytes = originalMaximumSizeBytes;
    imageCache.clear();
    imageCache.clearLiveImages();
  });

  group('deferred residency', () {
    test(
      'TC-1232 (AC-5 liveness) a slot whose INLINE encode failed acquires a '
      'full-size JPEG payload through the deferred path, carrying the '
      "decoder's FULL-RESOLUTION dimensions",
      () async {
        var encodeCalls = 0;
        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: needsRawDecodeLoader,
          dngDecoder: _decode60x40,
          deferredEncodeDecoder: () => _decode60x40,
          payloadEncoder:
              (rgba, {required width, required height, required quality}) async {
                encodeCalls++;
                if (encodeCalls == 1) throw StateError('inline encode refused');
                return Uint8List.fromList(tinyJpegBytes);
              },
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(32, 32);

        unawaited(
          controller.preloadImages(
            items: rawItems(['a']),
            selectedItemId: 'a',
            notifyLoaded: () {},
          ),
        );

        await waitForState(
          controller.progress,
          () => controller.debugPayloadFor('a') is EncodedPayload,
          reason: 'the deferred job replaced the temporary pixel payload',
        );
        final payload = controller.debugPayloadFor('a')! as EncodedPayload;
        expect(payload.width, 60);
        expect(payload.height, 40);
        expect(controller.debugDeferredCompletedCount, 1);
      },
    );

    test(
      'TC-1233 (AC-5 never below full size) the deferred path publishes the '
      'FULL-RESOLUTION frame, never the window-resolution downscale',
      () async {
        // 6000x4000 frame, 2800px preview long edge: if the job ever fed the
        // window-resolution buffer to the encoder, these dimensions would come
        // back at the downscaled size instead.
        final encodedSizes = <String>[];
        var encodeCalls = 0;
        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: needsRawDecodeLoader,
          dngDecoder: _decode6000x4000,
          deferredEncodeDecoder: () => _decode6000x4000,
          payloadEncoder:
              (rgba, {required width, required height, required quality}) async {
                encodeCalls++;
                encodedSizes.add('${width}x$height');
                if (encodeCalls == 1) throw StateError('inline encode refused');
                expect(quality, kReencodeJpegQuality);
                return Uint8List.fromList(tinyJpegBytes);
              },
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(2800, 2800);

        unawaited(
          controller.preloadImages(
            items: rawItems(['a']),
            selectedItemId: 'a',
            notifyLoaded: () {},
          ),
        );

        await waitForState(
          controller.progress,
          () => controller.debugPayloadFor('a') is EncodedPayload,
          reason: 'the deferred job landed',
        );
        final payload = controller.debugPayloadFor('a')! as EncodedPayload;
        expect(payload.width, 6000);
        expect(payload.height, 4000);
        // The encoder was handed the full-resolution buffer, both times.
        expect(encodedSizes.last, '6000x4000');
      },
    );

    test(
      'TC-1235 (abandonment) each failure mode leaves the slot exactly as it '
      'was, counts ONE abandonment, and never schedules a second job for the '
      'same payload object',
      () async {
        Future<void> check(
          String label, {
          DngFullDecoder? decoder,
          required PayloadEncoder encoder,
        }) async {
          final progress = PipelineProgress();
          final lane = DecodeLane(width: 1, onBodySettled: progress.markSettled);
          final payload = _pixels(4, 4);
          final cache = <String, SourcePayload>{'a': payload};
          var replacements = 0;
          final deferred = DeferredFullSizeEncoder(
            lane: lane,
            dngDecoder: () => decoder,
            encoder: encoder,
            exifOrientationFor: (id) => 1,
            currentPayloadFor: (id) => cache[id],
            isRetained: (id) => cache.containsKey(id),
            onEncoded: (id, previous, replacement) {
              replacements++;
              cache[id] = replacement;
            },
            awaitIdleSlot: () async {},
          );

          deferred.schedule(
            rawItems(['a']).single,
            previous: payload,
            distance: 0,
          );
          await waitForState(
            progress,
            () => deferred.debugAbandonedCount == 1,
            reason: '$label abandons exactly once',
          );
          expect(identical(cache['a'], payload), isTrue, reason: label);
          expect(replacements, 0, reason: label);

          // A second schedule for the SAME payload object is refused: failure
          // is never retried in a loop (the discipline TierTwoRegistry's
          // `_fullResFailures` memo already follows -- it dies with the
          // payload, and so does this one).
          deferred.schedule(
            rawItems(['a']).single,
            previous: payload,
            distance: 0,
          );
          expect(deferred.debugScheduledCount, 1, reason: label);
        }

        Future<Uint8List> goodEncoder(
          Uint8List rgba, {
          required int width,
          required int height,
          required int quality,
        }) async => Uint8List.fromList(tinyJpegBytes);

        await check('no decoder', decoder: null, encoder: goodEncoder);
        await check(
          'decoder throws',
          decoder: (path) async => throw StateError('decode failed'),
          encoder: goodEncoder,
        );
        await check(
          'encoder throws',
          decoder: (path) async => opaqueRgba(4, 4),
          encoder: throwingPayloadEncoder,
        );
        await check(
          'empty JPEG',
          decoder: (path) async => opaqueRgba(4, 4),
          encoder:
              (rgba, {required width, required height, required quality}) async =>
                  Uint8List(0),
        );
      },
    );

    test(
      'TC-1239 with an encoder that throws on EVERY call the slot still '
      'renders: the payload survives the deferred abandonment and no id '
      'leaves the retention window',
      () async {
        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: needsRawDecodeLoader,
          dngDecoder: _decode60x40,
          deferredEncodeDecoder: () => _decode60x40,
          payloadEncoder: throwingPayloadEncoder,
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(32, 32);

        unawaited(
          controller.preloadImages(
            items: rawItems(['a']),
            selectedItemId: 'a',
            notifyLoaded: () {},
          ),
        );
        await waitForState(
          controller.progress,
          () => controller.debugPayloadFor('a') is PixelPayload,
          reason: 'the temporary pixel payload is retained',
        );
        final previous = controller.debugPayloadFor('a')!;
        await waitForState(
          controller.progress,
          () => controller.debugDeferredAbandonedCount == 1,
          reason: 'the deferred job abandoned on the throwing encoder',
        );

        // The slot keeps EXACTLY what it had: an abandonment must never turn
        // an encode failure into a blank slot.
        expect(identical(controller.debugPayloadFor('a'), previous), isTrue);
        expect(controller.debugRetentionIds, contains('a'));
      },
    );

    test(
      'TC-1294 (SR-8) the deferred re-encode CHARGES the in-flight ledger: the '
      'budget is non-zero while its body runs, and the charge is attributed to '
      "this path's own counter",
      () async {
        final budget = InflightBytesBudget(maxBytes: 4 * kNominalFullFrameBytes);
        final progress = PipelineProgress();
        final lane = DecodeLane(
          width: 1,
          budget: budget,
          onBodySettled: progress.markSettled,
        );
        final payload = _pixels(4, 4);
        final cache = <String, SourcePayload>{'a': payload};
        // Parks the body mid-decode so the ledger can be read WHILE the task
        // is in flight. Reading it after completion would pass against a
        // release-to-zero and prove nothing.
        final decodeGate = Completer<void>();
        final decodeEntered = Completer<void>();

        final deferred = DeferredFullSizeEncoder(
          lane: lane,
          dngDecoder: () => (path) async {
            decodeEntered.complete();
            await decodeGate.future;
            return opaqueRgba(4, 4);
          },
          encoder:
              (rgba, {required width, required height, required quality}) async =>
                  Uint8List.fromList(tinyJpegBytes),
          exifOrientationFor: (id) => 1,
          currentPayloadFor: (id) => cache[id],
          isRetained: (id) => cache.containsKey(id),
          onEncoded: (id, previous, replacement) => cache[id] = replacement,
          awaitIdleSlot: () async {},
        );

        // The charge is taken at ENQUEUE, so this counter is already correct
        // before the body has run at all.
        deferred.schedule(
          rawItems(['a']).single,
          previous: payload,
          distance: 0,
        );
        expect(deferred.debugChargedBytes, kNominalFullFrameBytes);

        // The lane admits a task's bytes before its body starts, so the body
        // reaching the decoder means the admission was taken.
        await decodeEntered.future;
        // The exact figure, not merely "non-zero": a wrong-sized charge is a
        // wrong ledger, and `greaterThan(0)` would accept one byte.
        expect(budget.inFlightBytes, kNominalFullFrameBytes);

        decodeGate.complete();
        await waitForState(
          progress,
          () => deferred.debugCompletedCount == 1,
          reason: 'the deferred job finished',
        );
        // Released on the way out -- a charge that is never released is a leak
        // that would wedge the gate after a few background jobs.
        expect(budget.inFlightBytes, 0);
        expect(deferred.debugChargedBytes, kNominalFullFrameBytes);
      },
    );

    test(
      'TC-1296 (SR-8 consequence) a charged background task WAITS for budget '
      'rather than over-committing, and the wait is the BYTE gate rather than '
      'the lane slot',
      () async {
        // One frame of budget, but TWO lane slots. The width is the
        // discrimination: at width 1 this test would pass even with the charge
        // reverted, because the slot alone would serialise the two tasks.
        final budget = InflightBytesBudget(maxBytes: kNominalFullFrameBytes);
        final progress = PipelineProgress();
        final lane = DecodeLane(
          width: 2,
          budget: budget,
          onBodySettled: progress.markSettled,
        );

        // A foreground decode holding the whole budget, charged exactly as
        // `ImagePreloadController._enqueueSerialLoad` charges it.
        final foregroundGate = Completer<void>();
        final foregroundRan = Completer<void>();
        lane.enqueue(
          (LaneTaskKind.payload, 'foreground'),
          priority: 0,
          estimatedBytes: kNominalFullFrameBytes,
          body: () async {
            foregroundRan.complete();
            await foregroundGate.future;
          },
        );
        await foregroundRan.future;
        expect(budget.inFlightBytes, kNominalFullFrameBytes);

        final payload = _pixels(4, 4);
        final cache = <String, SourcePayload>{'a': payload};
        var deferredDecodeStarted = false;
        final deferred = DeferredFullSizeEncoder(
          lane: lane,
          dngDecoder: () => (path) async {
            deferredDecodeStarted = true;
            return opaqueRgba(4, 4);
          },
          encoder:
              (rgba, {required width, required height, required quality}) async =>
                  Uint8List.fromList(tinyJpegBytes),
          exifOrientationFor: (id) => 1,
          currentPayloadFor: (id) => cache[id],
          isRetained: (id) => cache.containsKey(id),
          onEncoded: (id, previous, replacement) => cache[id] = replacement,
          awaitIdleSlot: () async {},
        );
        deferred.schedule(
          rawItems(['a']).single,
          previous: payload,
          distance: 0,
        );

        // Given every pending event-loop turn to dispatch, and it does not --
        // the free lane slot is there for the taking, so only the byte gate
        // can be holding it.
        final blockedBefore = lane.debugByteBlockedPumps;
        await pumpEventLoop(8);
        expect(
          lane.debugByteBlockedPumps,
          greaterThan(blockedBefore),
          reason: 'the lane tried to dispatch the background task',
        );
        expect(
          deferredDecodeStarted,
          isFalse,
          reason: 'the byte gate refused admission while the budget was held',
        );
        expect(deferred.debugCompletedCount, 0);

        foregroundGate.complete();
        await waitForState(
          progress,
          () => deferred.debugCompletedCount == 1,
          reason: 'releasing the foreground admission lets the background task '
              'through',
        );
        expect(deferredDecodeStarted, isTrue);
      },
    );

  });
}

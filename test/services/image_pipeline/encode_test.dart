import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/jpeg_encoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_reencoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';

import '../../support/loader_stubs.dart';
import '../../support/event_loop.dart';
import '../../support/preload_fixtures.dart';
import '../../support/fake_display_surface.dart';

void main() {
  group('image preload encode stage', () {
    // Plan Task 10 (S4): the JPEG re-encode runs OFF the DecodeLane.
    //
    // TC-828 / TC-829 / TC-830 (docs/logs/2026-09-03/plan-decode-optimizations.md).
    //
    // The lane body used to end after `PhotoSource.load`, which was decode THEN
    // encode -- so a ~89ms encode held a decode slot for all of it and lane
    // occupancy meant "decode + encode" rather than "decode". After this task the
    // lane body ends at `decodePhase` and the encode runs on `EncodeStage`.
    //
    // Every assertion here is about ORDER and OBJECT IDENTITY, never about
    // wall-clock time: the encoder is held open by a `Completer` the test controls,
    // so a build that still encodes inside the lane cannot pass by being fast.
    //
    // The fake decoder's buffer is OPAQUE (alpha 0xFF) because the identity
    // short-circuit in decoded_rgba_image_provider.dart asserts sampled alpha --
    // a zero-filled fixture would fail in debug for a reason unrelated to this
    // task.

    /// A 4x4 OPAQUE RGBA frame, orientation 1 -- so the source's full-res path
    /// takes the identity short-circuit and no `ui.Image` handle is created.
    DecodedRgba decodedFixture() {
      final rgba = Uint8List(4 * 4 * 4);
      for (var i = 0; i < rgba.length; i += 4) {
        rgba[i] = 0x40;
        rgba[i + 1] = 0x80;
        rgba[i + 2] = 0xC0;
        rgba[i + 3] = 0xFF;
      }
      return DecodedRgba(rgba: rgba, width: 4, height: 4);
    }

    List<PhotoItem> twoRawItems() => rawItems(['a', 'b']);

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
    }) {
      return ImagePreloadController(
        createDisplaySurface: fakeDisplaySurfaceFactory,
        imageLoader: needsRawDecodeLoader,
        dngDecoder: (path) => decoder(path),
        payloadEncoder: encoder,
        decodeLaneWidth: decodeLaneWidth,
      );
    }

    TestWidgetsFlutterBinding.ensureInitialized();

    // TC-886 -- dispose() while an off-lane encode is in flight must not make the
    // continuation's byte release over-release the budget.
    //
    // The interleaving is FORCED, not raced: the encoder parks on a Completer the
    // test controls, so `dispose()` -> `InflightBytesBudget.clear()` provably
    // happens between the continuation's `acquire` and its `release`. Before the
    // epoch fix that release fired the `'_inFlight >= gave'` assertion, and
    // because it is an unawaited continuation the failure was attributed to
    // whichever test ran next.
    test(
      'dispose during an in-flight off-lane encode does not over-release the '
      'byte budget',
      () async {
        final encodeGate = Completer<void>();
        final encodeEntered = Completer<void>();
        final controller = buildController(
          decoder: (path) async => decodedFixture(),
          encoder:
              (rgba, {required width, required height, required quality}) async {
                if (!encodeEntered.isCompleted) encodeEntered.complete();
                await encodeGate.future;
                return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
              },
          decodeLaneWidth: 1,
        );
        controller.updateTargetSize(32, 32);

        unawaited(
          controller.preloadImages(
            items: twoRawItems(),
            selectedItemId: 'a',
            notifyLoaded: () {},
          ),
        );
        // The encode is now parked: bytes are acquired and not yet released.
        await encodeEntered.future;
        expect(controller.debugInflightBytes, greaterThan(0));

        controller.dispose();
        encodeGate.complete();
        // The continuation resumes here and runs its `finally` release.
        await waitForState(controller.progress, () => controller.debugInflightBytes == 0);
        await pumpEventLoop(24);
      },
    );

    // R2b (docs/logs/2026-09-06/gc-remediation-plan.md, production wiring):
    // a native-backed IDENTITY decode must be re-encoded through the pointer
    // entry, with the exact address/keepAlive `DecodedRgba` carried, and must
    // NOT touch the byte-copy encoder at all.
    test(
      'a native-backed identity decode uses the pointer encoder, not the '
      'byte-copy encoder',
      () async {
        final keeper = Object();
        var pointerCalls = 0;
        var copyCalls = 0;
        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: needsRawDecodeLoader, // orientation 1 == identity
          dngDecoder: (path) async => DecodedRgba(
            rgba: decodedFixture().rgba,
            width: 4,
            height: 4,
            nativeAddress: 0x1234,
            nativeKeepAlive: keeper,
          ),
          payloadEncoder:
              (rgba, {required width, required height, required quality}) async {
                copyCalls++;
                return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
              },
          pointerPayloadEncoder:
              ({
                required nativeAddress,
                required width,
                required height,
                required quality,
                keepAlive,
              }) async {
                pointerCalls++;
                expect(nativeAddress, 0x1234);
                expect(identical(keepAlive, keeper), isTrue);
                return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
              },
          decodeLaneWidth: 1,
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(32, 32);

        await controller.preloadImages(
          items: rawItems(['a']),
          selectedItemId: 'a',
          notifyLoaded: () {},
        );
        await waitForState(controller.progress, () => pointerCalls + copyCalls > 0);
        await waitForState(controller.progress, () => controller.payloadFor('a') != null);
        await pumpEventLoop(24);

        expect(pointerCalls, 1);
        expect(copyCalls, 0);
        expect(controller.payloadFor('a'), isA<EncodedPayload>());
      },
    );

    // R2b -- the gate must re-check `fullRes.image`, not just trust a
    // non-zero address: a ROTATED decode's `fullRes.rgba` is a fresh GPU
    // readback with no relation to the native address the decoder reported,
    // so even a native-backed decode must fall back to the byte-copy encoder
    // once orientation forces a GPU pass.
    test(
      'a native-backed ROTATED decode still uses the byte-copy encoder',
      () async {
        var pointerCalls = 0;
        var copyCalls = 0;
        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: needsRawDecodeLoaderOrientation3,
          dngDecoder: (path) async => DecodedRgba(
            rgba: decodedFixture().rgba,
            width: 4,
            height: 4,
            nativeAddress: 0x1234,
            nativeKeepAlive: Object(),
          ),
          payloadEncoder:
              (rgba, {required width, required height, required quality}) async {
                copyCalls++;
                return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
              },
          pointerPayloadEncoder:
              ({
                required nativeAddress,
                required width,
                required height,
                required quality,
                keepAlive,
              }) async {
                pointerCalls++;
                return Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
              },
          decodeLaneWidth: 1,
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(32, 32);

        await controller.preloadImages(
          items: rawItems(['a']),
          selectedItemId: 'a',
          notifyLoaded: () {},
        );
        await waitForState(controller.progress, () => controller.payloadFor('a') != null);
        await pumpEventLoop(24);

        expect(pointerCalls, 0);
        expect(copyCalls, 1);
        expect(controller.payloadFor('a'), isA<EncodedPayload>());
      },
    );
  });

  group('jpeg encoder', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    // TC-360
    test('encodes RGBA8 to a JPEG bitstream of the same dimensions', () async {
      const w = 16, h = 16;
      final rgba = Uint8List(w * h * 4);
      for (var i = 0; i < rgba.length; i += 4) {
        rgba[i] = 0xFF; // R
        rgba[i + 3] = 0xFF; // A
      }

      final jpeg = await encodeJpegFromRgba(rgba, width: w, height: h, quality: 80);

      expect(jpeg.length, greaterThan(2));
      expect(jpeg[0], 0xFF, reason: 'JPEG SOI byte 0');
      expect(jpeg[1], 0xD8, reason: 'JPEG SOI byte 1');

      final codec = await ui.instantiateImageCodec(jpeg);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, w);
      expect(frame.image.height, h);
      frame.image.dispose();
    });
  });

  group('payload reencoder', () {
    PixelPayload pixelsRe(int w, int h) =>
        PixelPayload(rgba: Uint8List(w * h * 4), width: w, height: h);

    Future<Uint8List> okEncoderRe(
      Uint8List rgba, {
      required int width,
      required int height,
      required int quality,
    }) async => Uint8List(width * height); // 1 byte/pixel stand-in

    setUp(resetReencodeCounters);

    // TC-361
    test('encodes the FULL-RESOLUTION pixels into a plain EncodedPayload', () async {
      final result = await reencodePayload(
        encoder: okEncoderRe,
        fallback: () async => pixelsRe(10, 10),
        fullRes: (rgba: Uint8List(40 * 40 * 4), width: 40, height: 40),
      );
      expect(result, isA<EncodedPayload>());
      final encoded = result as EncodedPayload;
      expect(encoded.bytes.length, 1600, reason: 'full-res 40x40, not window 10x10');
      expect(encoded.byteCost, 1600);
      expect(reencodeFallbacks, 0);
    });

    // TC-368
    test('rgba shorter than width*height*4 falls back without calling the encoder',
        () async {
      final fallback = pixelsRe(10, 10);
      var encoderCalled = false;
      final result = await reencodePayload(
        encoder: (rgba, {required width, required height, required quality}) {
          encoderCalled = true;
          return okEncoderRe(rgba, width: width, height: height, quality: quality);
        },
        fallback: () async => fallback,
        // Claims 4x4 (needs 64 bytes) but only supplies 16 -- the native
        // encoder has no way to catch this itself (encode_ffi_api.cpp only
        // has the pointer + claimed dimensions), so the guard must be here.
        fullRes: (rgba: Uint8List(16), width: 4, height: 4),
      );
      expect(identical(result, fallback), isTrue);
      expect(encoderCalled, isFalse, reason: 'must not reach the native encoder');
      expect(reencodeFallbacks, 1);
    });

  });
}

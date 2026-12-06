import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/jpeg_encoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_reencoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';

void main() {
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
    EncodedPayload fallbackRe(int w, int h) =>
        EncodedPayload(Uint8List(w * h));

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
        fallback: () async => fallbackRe(10, 10),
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
      final fallback = fallbackRe(10, 10);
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

    test('reencodeFullSize returns null on a short buffer and counts it', () async {
      final result = await reencodeFullSize(
        encoder: okEncoderRe,
        fullRes: (rgba: Uint8List(16), width: 4, height: 4),
      );
      expect(result, isNull);
      expect(reencodeFallbacks, 1);
    });
  });
}

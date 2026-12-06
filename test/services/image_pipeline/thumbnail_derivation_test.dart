import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/jpeg_encoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/thumbnail_derivation.dart';
import 'package:image/image.dart' as img;

const int _kWorkerDeaths = 10; // the pool replaces every dead worker, with no limit

Uint8List _rgbaFrame(int width, int height) {
  final rgba = Uint8List(width * height * 4);
  for (var i = 0; i < rgba.length; i += 4) {
    rgba[i] = (i >> 6) & 0xFF;
    rgba[i + 3] = 0xFF;
  }
  return rgba;
}

img.Image _decodeTile(EncodedPayload tile) {
  final decoded = img.decodeJpg(tile.bytes);
  expect(decoded, isNotNull, reason: 'tile bytes must be a JPEG');
  return decoded!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(disposeJpegEncoderPool);

  test('4000x3000 JPEG shrinks to a JPEG with long edge 200', () async {
    final source = await encodeJpegFromRgba(
      _rgbaFrame(4000, 3000),
      width: 4000,
      height: 3000,
      quality: kDisplayJpegQuality,
    );
    final tile = await deriveThumbnail(EncodedPayload(source));
    final decoded = _decodeTile(tile);
    expect(decoded.width, 200);
    expect(decoded.height, 150);
    expect(tile.width, 200);
    expect(tile.height, 150);
  });

  test('PixelPayload shrinks to a JPEG with long edge 200', () async {
    final tile = await deriveThumbnail(
      PixelPayload(rgba: _rgbaFrame(300, 600), width: 300, height: 600),
    );
    final decoded = _decodeTile(tile);
    expect(decoded.height, 200);
    expect(decoded.width, 100);
  });

  test('undecodable bytes throw and never come back as a tile', () async {
    final garbage = Uint8List.fromList(List<int>.filled(64, 7));
    await expectLater(
      deriveThumbnail(EncodedPayload(garbage)),
      throwsA(
        isA<PayloadDecodeError>().having((e) => '$e', 'message', contains('64 bytes')),
      ),
    );
  });

  test('broken payload bytes and an encoder that cannot start pass through as their own types', () async {
    final garbage = Uint8List.fromList(List<int>.filled(64, 7));
    await expectLater(deriveThumbnail(EncodedPayload(garbage)), throwsA(isA<PayloadDecodeError>()));

    final source = await encodeJpegFromRgba(_rgbaFrame(40, 30), width: 40, height: 30, quality: kDisplayJpegQuality);
    await disposeJpegEncoderPool(); // no live worker: the next encode must spawn
    addTearDown(() async {
      debugJpegSpawnOverride = null;
      await disposeJpegEncoderPool();
    });
    debugJpegSpawnOverride = (responses, index) => Future.error(StateError('no isolates'));
    await expectLater(deriveThumbnail(EncodedPayload(source)), throwsA(isA<JpegEncoderUnavailable>()));
  });

  test('encoder pool keeps encoding after non-consecutive worker deaths', () async {
    final frame = _rgbaFrame(8, 8);
    Future<void> encodeOk() async {
      final jpeg = await encodeJpegFromRgba(
        frame,
        width: 8,
        height: 8,
        quality: kDisplayJpegQuality,
      );
      expect(jpeg, isNotEmpty);
    }

    await encodeOk();
    for (var death = 0; death < _kWorkerDeaths; death++) {
      await debugKillJpegEncoderWorker();
      await encodeOk();
    }
  });
}

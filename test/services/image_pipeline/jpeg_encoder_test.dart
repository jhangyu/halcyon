import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/jpeg_encoder.dart';

const int _kFailedBursts = 12; // more than the old 8-death cap

void main() {
  tearDown(() async {
    debugJpegSpawnOverride = null;
    await disposeJpegEncoderPool();
  });

  test('encoder pool recovers after repeated spawn failures', () async {
    final frame = Uint8List(8 * 8 * 4);
    Future<Uint8List> encode() => encodeJpegFromRgba(
      frame,
      width: 8,
      height: 8,
      quality: kDisplayJpegQuality,
    );

    // Other files in the same process may have left a live shared pool.
    await disposeJpegEncoderPool();
    var attempts = 0;
    debugJpegSpawnOverride = (responses, index) {
      attempts++;
      return Future.error(StateError('no isolates'));
    };
    for (var burst = 0; burst < _kFailedBursts; burst++) {
      final before = attempts;
      await expectLater(encode(), throwsA(isA<JpegEncoderUnavailable>()));
      expect(attempts - before, 1, reason: 'one spawn per request, no burst');
    }

    debugJpegSpawnOverride = null;
    expect(await encode(), isNotEmpty);
  });
}

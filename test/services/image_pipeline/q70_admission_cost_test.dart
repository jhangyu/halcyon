import 'dart:typed_data';

import 'package:ceyx/ceyx.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_source.dart';

// TC-1394..TC-1396 (q70-decouple AC5). Replaces TC-1387, whose subject
// (the old planar+w*h*4 peak-sizing helper) was deleted with the converter it sized for.
void main() {
  DecodedRgba planarFrame(int w, int h) => DecodedRgba(
    rgba: Uint8List(ceyxOutputFormatByteCount(CeyxOutputFormat.yuv420, w, h)),
    width: w,
    height: h,
    format: CeyxOutputFormat.yuv420,
    nativeAddress: 1,
  );

  SourceDecode deferredDecodeOf(DecodedRgba frame) => (
    encodedPayload: null,
    pixelFallback: null,
    rawDecodeRan: true,
    fullRes: null,
    observedCost: SourceCost.expensive,
    deferred: false,
    exifOrientation: null,
    failureCode: null,
    nativeAddress: 1,
    nativeKeepAlive: null,
    pendingPlanarEncode: (frame: frame, exifOrientation: 1, longEdge: 2800),
  );

  test('TC-1394 (AC5): a deferred decode is charged its PLANAR bytes', () {
    final frame = planarFrame(100, 50);
    expect(
      ImagePreloadController.deferredPlanarBytes(deferredDecodeOf(frame)),
      frame.rgba.lengthInBytes,
    );
  });

}

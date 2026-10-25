import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:ceyx/ceyx.dart';
import 'package:ffi/ffi.dart' show malloc;
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/decoded_rgba_image_provider.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';

/// mem8 T15a (SR-12) — the yuv420 flip's Halcyon-side seam, default and
/// constant split.
void main() {
  CeyxNativeBufferPool.shared;

  tearDown(debugResetUpconvertSeam);

  /// A spy converter that writes a recognisable pattern into the destination,
  /// so "did the caller get the CONVERTED bytes or the source bytes?" is
  /// decidable from the returned buffer alone.
  ///
  /// It is an injection point for T13's native entry, never an alternative
  /// implementation: Dart must not open-code the colour maths (SR-11).
  final calls = <({int srcCapacity, int dstCapacity, int width, int height})>[];
  void spyConverter({
    required int srcAddress,
    required int srcCapacity,
    required int dstAddress,
    required int dstCapacity,
    required int width,
    required int height,
  }) {
    calls.add((
      srcCapacity: srcCapacity,
      dstCapacity: dstCapacity,
      width: width,
      height: height,
    ));
    ffi.Pointer<ffi.Uint8>.fromAddress(
      dstAddress,
    ).asTypedList(dstCapacity).fillRange(0, dstCapacity, 0xFF);
  }

  DecodedRgba yuvFrame(int w, int h, {void Function()? releaseNative}) {
    final bytes = ceyxOutputFormatByteCount(CeyxOutputFormat.yuv420, w, h);
    // Native memory: the converter reads the source by address (a frame
    // without one is refused). Freed when the test ends.
    final native = malloc<ffi.Uint8>(bytes);
    addTearDown(() => malloc.free(native));
    return DecodedRgba(
      rgba: native.asTypedList(bytes),
      width: w,
      height: h,
      format: CeyxOutputFormat.yuv420,
      nativeAddress: native.address,
      releaseNative: releaseNative,
    );
  }

  setUp(calls.clear);

  group('TC-1330..1334: the seam', () {
    test(
      'TC-1330: neither short-circuit returns unconverted bytes — the seam is '
      'at the conversion points, not at _imageFromPixels alone',
      () async {
        // BOTH identity short-circuits bypass `_imageFromPixels` entirely and
        // hand `decoded.rgba` back (one as an owned copy, one verbatim). A
        // seam placed at that private helper would emit planar yuv from both
        // arms — plausible-looking garbage rather than a crash, which is the
        // exact defect that nearly shipped in v2.
        debugUpconvertConverter = spyConverter;

        final payload = await decodedRgbaToPixelPayload(
          yuvFrame(8, 8),
          exifOrientation: 1,
          longEdge: 0, // forces the identity short-circuit
        );
        expect(
          payload.rgba.length,
          ceyxOutputFormatByteCount(CeyxOutputFormat.rgba8, 8, 8),
          reason: 'short-circuit 1 returned a buffer sized for the SOURCE '
              'format, i.e. unconverted planar yuv',
        );
        expect(
          payload.rgba.every((b) => b == 0xFF),
          isTrue,
          reason: 'short-circuit 1 returned the source bytes, not the '
              "converter's output",
        );

        final fullRes = await decodedRgbaToOrientedFullRes(
          yuvFrame(8, 8),
          exifOrientation: 1, // identity -> short-circuit 2
        );
        expect(
          fullRes.rgba.length,
          ceyxOutputFormatByteCount(CeyxOutputFormat.rgba8, 8, 8),
          reason: 'short-circuit 2 returned unconverted planar yuv',
        );
        expect(fullRes.rgba.every((b) => b == 0xFF), isTrue);
        expect(calls.length, 2, reason: 'one conversion per frame');
        fullRes.releaseNative?.call();
      },
    );

    test(
      'TC-1333: pool slots are sized via ceyxOutputFormatByteCount, including '
      'at ODD dimensions where (w/2)*(h/2) under-allocates',
      () async {
        debugUpconvertConverter = spyConverter;
        // 3x3: the contract layout puts Cb at 256 and Cr at 512 (planes start
        // at 256-byte multiples) and rounds the total up to 768. The open-coded
        // tight (w/2)*(h/2) form says 9 + 2*(1*1) = 11 — an under-allocation
        // the converter would read past.
        expect(ceyxOutputFormatByteCount(CeyxOutputFormat.yuv420, 3, 3), 768);

        final out = await materialiseRgba(yuvFrame(3, 3));
        expect(calls.single.srcCapacity, 768);
        expect(
          calls.single.dstCapacity,
          ceyxOutputFormatByteCount(CeyxOutputFormat.rgba8, 3, 3),
        );
        expect(out.rgba.length, 36);
        out.releaseNative!.call();

        // The discriminator: a source sized by the under-allocating form is
        // REFUSED rather than handed to the converter.
        expect(
          () => materialiseRgba(
            DecodedRgba(
              rgba: Uint8List(11),
              width: 3,
              height: 3,
              format: CeyxOutputFormat.yuv420,
            ),
          ),
          throwsA(isA<ArgumentError>()),
        );
      },
    );

  });

}

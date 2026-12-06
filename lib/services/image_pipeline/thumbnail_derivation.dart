import 'dart:ui' as ui;

import 'jpeg_encoder.dart';
import 'photo_payload.dart';

/// The sidebar tile's long edge -- the ONE definition of 200 (user ruling).
const int kSidebarThumbnailLongEdge = 200;

/// Shrinks an already-produced payload to a [kSidebarThumbnailLongEdge] JPEG
/// tile: engine-sized decode, RGBA read-back, pool JPEG encode at
/// [kDisplayJpegQuality]. No file is opened and no orientation is applied --
/// payload pixels are already oriented.
///
/// Fails loudly and never returns the input bytes in place of a tile. Payload
/// bytes that do not decode throw [PayloadDecodeError] (the stored payload is
/// broken and must be remade); an encoder that cannot start throws
/// [JpegEncoderUnavailable]; every other failure (read-back, encode) throws a
/// [StateError] naming the input kind and size.
Future<EncodedPayload> deriveThumbnail(SourcePayload payload) async {
  try {
    return await _shrink(payload);
  } on PayloadDecodeError {
    rethrow;
  } on JpegEncoderUnavailable {
    rethrow;
  } catch (e) {
    throw StateError(
      'thumbnail shrink failed for ${payload.kind} payload of '
      '${payload.byteCost} bytes (target long edge '
      '$kSidebarThumbnailLongEdge): $e',
    );
  }
}

/// The payload's own bytes do not decode: the stored payload is broken, not
/// the encoder. The caller discards the payload and remakes it from the
/// original (user ruling 2026-12-06), so this is never a transient failure.
class PayloadDecodeError implements Exception {
  PayloadDecodeError(this.message);

  final String message;

  @override
  String toString() => 'PayloadDecodeError: $message';
}

Future<EncodedPayload> _shrink(SourcePayload payload) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(switch (payload) {
      EncodedPayload(:final bytes) => bytes,
      PixelPayload(:final rgba) => rgba,
    });
    // Only the decode of the payload's own bytes can prove them broken.
    try {
      descriptor = switch (payload) {
        EncodedPayload() => await ui.ImageDescriptor.encoded(buffer),
        PixelPayload(:final width, :final height) => ui.ImageDescriptor.raw(
          buffer,
          width: width,
          height: height,
          pixelFormat: ui.PixelFormat.rgba8888,
        ),
      };
      final width = descriptor.width;
      final height = descriptor.height;
      final longEdge = width >= height ? width : height;
      // Never upscale: an already-small source keeps its size.
      final scale = longEdge <= kSidebarThumbnailLongEdge
          ? 1.0
          : kSidebarThumbnailLongEdge / longEdge;
      codec = await descriptor.instantiateCodec(
        targetWidth: (width * scale).round().clamp(1, width),
        targetHeight: (height * scale).round().clamp(1, height),
      );
      image = (await codec.getNextFrame()).image;
    } catch (e) {
      throw PayloadDecodeError(
        '${payload.kind} payload of ${payload.byteCost} bytes did not decode '
        '(expected a decodable image to shrink to long edge '
        '$kSidebarThumbnailLongEdge): $e',
      );
    }
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) {
      throw StateError('toByteData returned null for ${image.width}x${image.height}');
    }
    final outWidth = image.width;
    final outHeight = image.height;
    final jpeg = await encodeJpegFromRgba(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      width: outWidth,
      height: outHeight,
      quality: kDisplayJpegQuality,
    );
    return EncodedPayload(jpeg, width: outWidth, height: outHeight);
  } finally {
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

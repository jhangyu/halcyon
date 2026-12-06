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
/// Fails loudly: any failure throws a [StateError] naming the input kind and
/// size. It never returns the input bytes in place of a tile.
Future<EncodedPayload> deriveThumbnail(SourcePayload payload) async {
  try {
    return await _shrink(payload);
  } catch (e) {
    throw StateError(
      'thumbnail shrink failed for ${payload.kind} payload of '
      '${payload.byteCost} bytes (target long edge '
      '$kSidebarThumbnailLongEdge): $e',
    );
  }
}

Future<EncodedPayload> _shrink(SourcePayload payload) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    switch (payload) {
      case EncodedPayload(:final bytes):
        buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        descriptor = await ui.ImageDescriptor.encoded(buffer);
      case PixelPayload(:final rgba, :final width, :final height):
        buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
        descriptor = ui.ImageDescriptor.raw(
          buffer,
          width: width,
          height: height,
          pixelFormat: ui.PixelFormat.rgba8888,
        );
    }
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

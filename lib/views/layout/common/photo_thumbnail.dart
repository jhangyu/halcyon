import 'dart:async';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../../../services/image_pipeline/photo_payload.dart';

/// A single gallery thumbnail chip: `width` x `height` logical pixels,
/// `fit: cover`.
///
/// The [payload] is the 200 px tile the sidebar controller produced. It is
/// decoded at its own size, exactly once per tile object, by [ThumbnailImage]:
/// the chip's width never enters the decode, so a column-width change repaints
/// the existing image and starts no new decode. A tile is never displayed
/// larger than its source (INV-35) -- the layout caps the chip width; this
/// widget does not resample.
///
/// A `null` [payload] draws the placeholder box.
class PhotoThumbnail extends StatelessWidget {
  const PhotoThumbnail({
    super.key,
    required this.payload, // null -> placeholder box
    required this.width,
    required this.height,
    this.borderRadius = 0,
  });

  final SourcePayload? payload;
  final double width;
  final double height;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final payload = this.payload;
    if (payload == null) {
      return _ThumbnailPlaceholder(
        width: width,
        height: height,
        borderRadius: borderRadius,
      );
    }
    return ThumbnailImage(
      key: ObjectKey(payload),
      tile: payload,
      width: width,
      height: height,
      borderRadius: borderRadius,
    );
  }
}

class _ThumbnailPlaceholder extends StatelessWidget {
  const _ThumbnailPlaceholder({
    required this.width,
    required this.height,
    required this.borderRadius,
  });

  final double width;
  final double height;
  final double borderRadius;

  @override
  Widget build(BuildContext context) => Container(
    width: width,
    height: height,
    decoration: BoxDecoration(
      color: Theme.of(context).dividerColor.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(borderRadius),
    ),
  );
}

/// Decodes one tile into a [ui.Image] the caller owns and must dispose.
typedef ThumbnailDecoder = Future<ui.Image> Function(SourcePayload tile);

/// The default [ThumbnailDecoder]: the tile at its own size, never through the
/// global ImageCache.
Future<ui.Image> decodeThumbnailTile(SourcePayload tile) async {
  switch (tile) {
    case EncodedPayload(:final bytes):
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    case PixelPayload(:final rgba, :final width, :final height):
      final decoded = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        rgba,
        width,
        height,
        ui.PixelFormat.rgba8888,
        decoded.complete,
      );
      return decoded.future;
  }
}

/// One tile, decoded once in [State.initState] into an image this state owns.
/// Keyed by the tile object by [PhotoThumbnail]: a new tile object is a new
/// state (new decode), the same object keeps this state (no decode). The image
/// is disposed with the state, and an image that arrives after the state is
/// gone is disposed on arrival.
class ThumbnailImage extends StatefulWidget {
  const ThumbnailImage({
    super.key,
    required this.tile,
    required this.width,
    required this.height,
    this.borderRadius = 0,
    this.decode = decodeThumbnailTile,
  });

  final SourcePayload tile;
  final double width;
  final double height;
  final double borderRadius;
  final ThumbnailDecoder decode;

  @override
  State<ThumbnailImage> createState() => _ThumbnailImageState();
}

class _ThumbnailImageState extends State<ThumbnailImage> {
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final ui.Image image;
    try {
      image = await widget.decode(widget.tile);
    } catch (error, stack) {
      // A tile that cannot be decoded stays a placeholder; report it loudly.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'halcyon thumbnail',
          context: ErrorDescription(
            'while decoding a ${widget.tile.kind.name} sidebar tile '
            '(${widget.tile.byteCost} bytes)',
          ),
        ),
      );
      return;
    }
    if (!mounted) {
      image.dispose();
      return;
    }
    setState(() => _image = image);
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null) {
      return _ThumbnailPlaceholder(
        width: widget.width,
        height: widget.height,
        borderRadius: widget.borderRadius,
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.borderRadius),
      child: RawImage(
        image: image,
        width: widget.width,
        height: widget.height,
        fit: BoxFit.cover,
      ),
    );
  }
}

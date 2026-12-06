import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

/// A single gallery thumbnail chip: `width` x `height` logical pixels,
/// `fit: cover`.
///
/// The [image] is the decoded row image of the sidebar (queue 4); the
/// controller owns it, this widget paints a clone ([HeldImage]). A tile is
/// never displayed larger than its source (INV-35) -- the layout caps the
/// chip width; this widget does not resample.
///
/// A `null` [image] draws the placeholder box.
class PhotoThumbnail extends StatelessWidget {
  const PhotoThumbnail({
    super.key,
    required this.image, // null -> placeholder box
    required this.width,
    required this.height,
    this.borderRadius = 0,
  });

  final ui.Image? image;
  final double width;
  final double height;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final image = this.image;
    if (image == null) {
      return _ThumbnailPlaceholder(
        width: width,
        height: height,
        borderRadius: borderRadius,
      );
    }
    return HeldImage(
      image: image,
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

/// Paints a [ui.Image] owned by someone else (the controller): holds its own
/// clone, so the owner can dispose its handle at any time without this widget
/// painting a disposed image. The clone is replaced when [image] changes and
/// disposed with the state.
class HeldImage extends StatefulWidget {
  const HeldImage({
    super.key,
    required this.image,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.borderRadius = 0,
  });

  final ui.Image image;
  final double? width;
  final double? height;
  final BoxFit fit;
  final double borderRadius;

  @override
  State<HeldImage> createState() => _HeldImageState();
}

class _HeldImageState extends State<HeldImage> {
  late ui.Image _clone = widget.image.clone();

  @override
  void didUpdateWidget(HeldImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.image, widget.image)) {
      _clone.dispose();
      _clone = widget.image.clone();
    }
  }

  @override
  void dispose() {
    _clone.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(widget.borderRadius),
    child: RawImage(
      image: _clone,
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
    ),
  );
}

import 'package:material_ui/material_ui.dart';

import 'package:halcyon_flutter/models/rename_rule.dart' show ExifMetadata;

import '../gallery/gallery_palette.dart';
import 'adaptive_geometry.dart' show LayoutRegion, TextLine;

/// The EXIF corner caption (ruling R4), drawn in the museum-label manner: no
/// panel, no fill, type only, over the photo's corner.
///
/// Lives in `common/`, not `gallery/`, because all three themes' mockups carry
/// a caption; it takes its colours from the ambient theme slots
/// ([ThemeData.colorScheme].`onSurfaceVariant`, `.`outline` and
/// [GalleryPalette].`textFaint`), so it needs no theme-specific branch.
///
/// Every length comes from the layout's caption region ([captionRegion]): each
/// line's font size and line height are those of the region's line with the
/// same name (`fileName`, `rule`, `camera`, `exposure`), the gap before a line
/// is the region's gap before it, and the rule is the region's `rule` line
/// rectangle. So the drawn block is the region's block.
///
/// [ExifCaptionVariant.museum] (gallery, `.exif`,
/// `c1-desktop-{light,dark}.html:367-384`): NAME, rule, camera, exposure. The
/// file name is letterSpacing 0.03em in `onSurface`, the only full-ink item;
/// camera letterSpacing 0.14em in `textFaint`; exposure letterSpacing 0.1em in
/// `onSurfaceVariant`. The rule is a single separator: with a file name it sits
/// under the name, with no name it separates camera from exposure.
///
/// An unread or unreadable photo renders nothing: `exif == null` or every
/// present field being null produces [SizedBox.shrink] — no placeholder text,
/// no dashes, no skeleton.
/// Which structure the caption draws.
///
/// [museum] is gallery's own mockup shape — title, rule, camera on its own
/// line, then the exposure line. [joined] is what the darkroom
/// (`.caption`, `docs/logs/2026-09-01/mockup/darkroom/c2-desktop-dark.html:210-217`)
/// and paper (`.overcap`,
/// `docs/logs/2026-09-01/mockup/paper/c1-desktop-dark.html:246-249`) mockups
/// draw instead: two lines, no rule, the camera folded into the exposure line.
enum ExifCaptionVariant { museum, joined }

class ExifCaption extends StatelessWidget {
  const ExifCaption({
    super.key,
    required this.exif,
    required this.captionRegion,
    this.fileName,
    this.alignment = CrossAxisAlignment.end,
    this.variant = ExifCaptionVariant.museum,
    this.titleStyle,
    this.detailStyle,
    this.titleFontSize,
    this.detailFontSize,
    this.metaFontSize,
    this.lineGap,
    this.detailGap,
  });

  final ExifMetadata? exif;

  /// `layout['caption']`: every caption length comes from its lines.
  final LayoutRegion captionRegion;

  /// Unused (the sizes and gaps come from [captionRegion]); callers drop
  /// them, then they are deleted.
  final double? titleFontSize;
  final double? detailFontSize;
  final double? metaFontSize;
  final double? lineGap;
  final double? detailGap;

  /// The photo's display name, drawn as the label's title line. Null (or
  /// empty) draws no title.
  final String? fileName;

  /// Text-column alignment. Gallery keeps the default right-aligned museum
  /// label (bottom-right corner); paper's mockup places the caption bottom-left
  /// with left-aligned text, so themes may pass [CrossAxisAlignment.start].
  final CrossAxisAlignment alignment;

  /// Which structure to draw.
  final ExifCaptionVariant variant;

  /// Merged ON TOP of the variant's own file-name style, so a theme overrides
  /// only the fields its mockup differs on. [ExifCaptionVariant.joined] only.
  final TextStyle? titleStyle;

  /// Merged ON TOP of the variant's own EXIF-line style.
  /// [ExifCaptionVariant.joined] only.
  final TextStyle? detailStyle;

  /// The region line named [name]. Throws when the layout's caption has none.
  TextLine _line(String name) {
    final lines = captionRegion.lines!;
    return lines.firstWhere(
      (line) => line.name == name,
      orElse: () => throw StateError(
        'ExifCaption: expected a caption line "$name" in the layout, got '
        '${lines.map((line) => line.name).toList()}',
      ),
    );
  }

  /// The region's gap above line [name]: zero for the first line.
  double _gapBefore(String name) {
    final lines = captionRegion.lines!;
    final index = lines.indexOf(_line(name));
    if (index == 0) return 0;
    final previous = lines[index - 1].rect;
    return lines[index].rect.y - (previous.y + previous.height);
  }

  /// Font size and line height of the region line [name]; [tracking] is the
  /// letter spacing in em.
  TextStyle _metrics(String name, double tracking) {
    final line = _line(name);
    final fontSize = line.fontSize!;
    return TextStyle(
      fontSize: fontSize,
      height: line.rect.height / fontSize,
      letterSpacing: tracking * fontSize,
    );
  }

  @override
  Widget build(BuildContext context) {
    final exif = this.exif;
    final name = _blankToNull(fileName);
    final camera = exif?.camera;
    final body = exif == null ? null : _bodyLine(exif);
    // Nothing to show at all — not even a name. A photo whose EXIF is unread
    // or unreadable still gets its title line.
    if (name == null && camera == null && body == null) {
      return const SizedBox.shrink();
    }

    final scheme = Theme.of(context).colorScheme;
    final faint = GalleryPalette.of(context).textFaint;

    // (region line name, widget) in drawing order.
    final List<(String, Widget)> lines;
    if (variant == ExifCaptionVariant.joined) {
      // Two lines, no rule, camera inline — both theme mockups' shape.
      final line = _joinedLine(camera, body);
      lines = [
        if (name != null)
          (
            'fileName',
            _text(
              name,
              _metrics(
                'fileName',
                0,
              ).copyWith(color: scheme.onSurface).merge(titleStyle),
            ),
          ),
        if (line != null)
          (
            'exposure',
            _text(
              line,
              _metrics(
                'exposure',
                0,
              ).copyWith(color: scheme.onSurfaceVariant).merge(detailStyle),
            ),
          ),
      ];
    } else {
      // One rule, drawn under the title when there is one, otherwise between
      // camera and exposure — never when nothing is on both sides of it.
      final ruleAfterName = name != null && (camera != null || body != null);
      final ruleAfterCamera = name == null && camera != null && body != null;
      lines = [
        if (name != null)
          (
            'fileName',
            _text(
              name,
              _metrics('fileName', 0.03).copyWith(color: scheme.onSurface),
            ),
          ),
        if (ruleAfterName) ('rule', _rule(scheme)),
        if (camera != null)
          (
            'camera',
            _text(camera, _metrics('camera', 0.14).copyWith(color: faint)),
          ),
        if (ruleAfterCamera) ('rule', _rule(scheme)),
        if (body != null)
          (
            'exposure',
            _text(
              body,
              _metrics(
                'exposure',
                0.1,
              ).copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
      ];
    }
    return Column(
      crossAxisAlignment: alignment,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 0; index < lines.length; index++) ...[
          if (index > 0) SizedBox(height: _gapBefore(lines[index].$1)),
          // Each text line is the region line's box: the engine may round a
          // paragraph's height, the layout's line height is authoritative.
          if (lines[index].$1 == 'rule')
            lines[index].$2
          else
            SizedBox(
              height: _line(lines[index].$1).rect.height,
              child: lines[index].$2,
            ),
        ],
      ],
    );
  }

  static Widget _text(String text, TextStyle style) =>
      Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);

  /// The hairline at the region's `rule` line size (`.exif .rule`).
  Widget _rule(ColorScheme scheme) {
    final rule = _line('rule').rect;
    return Container(
      width: rule.width,
      height: rule.height,
      color: scheme.outline,
    );
  }

  static String? _blankToNull(String? value) =>
      (value == null || value.isEmpty) ? null : value;

  /// `camera · focal · aperture · shutter · ISO`, PRESENT fields only.
  static String? _joinedLine(String? camera, String? body) {
    final parts = <String>[if (camera != null) camera, if (body != null) body];
    if (parts.isEmpty) return null;
    return parts.join(' · ');
  }

  /// The shooting-parameters line: focal, aperture, shutter, ISO joined with
  /// `' · '` between PRESENT fields only — no leading, trailing, or doubled
  /// separators when a field is missing. Null (every field absent) when none
  /// is present.
  String? _bodyLine(ExifMetadata exif) {
    final focal = exif.focalLength;
    final aperture = exif.aperture;
    final shutter = exif.shutter;
    final iso = exif.iso;

    final parts = <String>[
      if (focal != null) '${focal.round()} mm',
      if (aperture != null) 'ƒ/${_trimAperture(aperture)}',
      if (shutter != null) shutter,
      if (iso != null) 'ISO $iso',
    ];
    if (parts.isEmpty) return null;
    return parts.join(' · ');
  }

  /// `5.6` stays `5.6`; `8.0` becomes `8` (the mockup writes `ƒ/5.6`, `ƒ/8`).
  static String _trimAperture(double aperture) =>
      aperture == aperture.roundToDouble()
      ? aperture.round().toString()
      : aperture.toString();
}

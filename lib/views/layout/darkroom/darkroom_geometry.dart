import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';

/// The `darkroom` row of the spec §6 table; equals `THEMES.darkroom` in
/// adaptive-geometry.js. Every adaptive size of the theme derives from it.
const ThemeGeometryParameters darkroomGeometryParameters =
    ThemeGeometryParameters(
      chromeInsetStep: 5,
      pointerButton: 32,
      buttonGapStep: 0,
      titleFont: 13,
      detailFont: 11,
      metaFont: 9.5,
      stripPadding: 6,
      stripGap: 12,
      twoColumnWidth: 180,
      floorChipWidth: 31,
      columnHeader: ColumnHeader(buttons: ['openFolder', 'menu']),
      columnFooter: ColumnFooter(
        order: [FooterPart.buttons],
        texts: [],
        buttons: ['options'],
        rowOnlyAboveRest: false,
      ),
      caption: CaptionSpec(
        corner: CaptionCorner.bottomLeft,
        lines: [
          CaptionLine('fileName', TypeRole.title),
          CaptionLine('exposure', TypeRole.detail),
        ],
      ),
      corner: CornerSpec(
        text: 'markedCounter',
        typeRole: TypeRole.meta,
        progress: HeaderText(
          'progressCounter',
          RegionRole.counter,
          TypeRole.detail,
        ),
      ),
      verdict: ['star', 'trash'],
      verdictKeyHint: HeaderText(
        'verdictKeyHint',
        RegionRole.overlay,
        TypeRole.meta,
      ),
    );

/// Every geometry literal of the `darkroom` theme, in one table. Values are the
/// ones the surfaces used before this table existed (mockup references stay in
/// the surfaces). Widgets read from here; no surface holds a size, inset or
/// gap literal of its own.
abstract final class DarkroomGeometryTokens {
  static const double chipAspect = 3 / 2;

  // --- Column: grid.
  static const double columnElevation = 8.0;

  /// Constant thumbnail decode edge, independent of the chip paint size.
  static final double chipDecodeEdge = kSidebarThumbnailLongEdge.toDouble();
  static const double chipBorderRadius = 2.0;
  static const double chipSelectedBorderWidth = 2.0;
  static const double chipBorderWidth = 1.0;
  static const double chipStatusDotInset = 4.0;
  static const double chipStatusDotSize = 8.0;

  // --- Column: resize handle.
  static const double handleHitWidth = 12.0;

  // --- Column: rail.
  /// `.raildiv` hairline between header and strip, and strip and footer:
  /// thickness, and the inset from both column edges (scaled by s).
  static const double railDividerThickness = 1.0;
  static const double railDividerInset = 6.0;
  static const double railDividerAlpha = 0.55;

  /// Glyph size as a fraction of the (layout-sized) rail or cluster button.
  static const double railIconToButtonRatio = 0.5;

  static const double railButtonRadius = 5.0;

  // --- Caption type tracking, as a fraction of the font size (mockup `.fn`,
  // `.exifcap`).
  static const double captionTitleTracking = 0.005;
  static const double captionDetailTracking = 0.01;

  // --- Desktop verdict cluster.
  static const double verdictRadius = 7.0;

  // --- Progress counter (`37 / 412`) and verdict key hint (`S · X`).
  static const double progressTracking = 0.04;
  static const double keyHintTracking = 0.08;
  static const double keyHintSeparatorThickness = 1.0;
  static const double keyHintSeparatorHeight = 18.0;
  static const double verdictButtonSize = 34.0;
  static const double verdictIconSize = 17.0;
  static const double verdictButtonRadius = 5.0;

  // --- Desktop welcome.
  static const double welcomeMountWidth = 288.0;
  static const double welcomeMountHeight = 192.0;
  static const double welcomeMountToKickerGap = 24.0;
  static const double welcomeKickerToHeadlineGap = 8.0;
  static const double welcomeHeadlineToSentenceGap = 6.0;
  static const double welcomeSentenceToDividerGap = 18.0;
  static const double welcomeDividerToButtonGap = 18.0;
  static const double welcomeButtonToHintGap = 10.0;
  static const double welcomeDividerWidth = 44.0;

  // --- Mobile welcome.
  static const double mobileWelcomePaddingHorizontal = 28.0;
  static const double mobileWelcomeMountWidth = 300.0;
  static const double mobileWelcomeMountHeight = 200.0;
  static const double mobileWelcomeMountToKickerGap = 30.0;
  static const double mobileWelcomeKickerToHeadlineGap = 10.0;
  static const double mobileWelcomeHeadlineToSentenceGap = 8.0;
  static const double mobileWelcomeSentenceToDividerGap = 18.0;
  static const double mobileWelcomeDividerToButtonGap = 18.0;
  static const double mobileWelcomeDividerWidth = 40.0;
  static const double mobileWelcomeButtonMinimumHeight = 44.0;
  static const double mobileWelcomeButtonRadius = 8.0;
}

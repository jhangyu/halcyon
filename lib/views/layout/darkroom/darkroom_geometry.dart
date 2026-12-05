import 'dart:math' as math;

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
      corner: CornerSpec(text: 'markedCounter', typeRole: TypeRole.meta),
      verdict: ['star', 'trash'],
    );

/// Every geometry literal of the `darkroom` theme, in one table. Values are the
/// ones the surfaces used before this table existed (mockup references stay in
/// the surfaces). Widgets read from here; no surface holds a size, inset or
/// gap literal of its own.
abstract final class DarkroomGeometryTokens {
  // --- Column: drag range (NOTES.md R9: range 40-200, resting 90; the floor
  // is clamped at the drawn 90).
  static const double columnMinWidth = 90.0;
  static const double columnMaxWidth = 200.0;

  static const double chipAspect = 3 / 2;

  // --- Column: grid.
  static const double railPaddingTop = 10.0;
  static const double railPaddingBottom = 8.0;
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
  static const double handleGripWidth = 5.0;

  // --- Column: rail.
  static const double railButtonSize = 32.0;
  static const double railIconSize = 16.0;
  static const double railButtonRadius = 5.0;
  static const double railTopGap = 4.0;
  static const double railDividerThickness = 1.0;
  static const double railDividerVerticalPadding = 1.0;

  // --- Desktop surface.
  static const double captionInsetLeft = 22.0;
  static const double captionBottom = 20.0;
  static const double captionDetailGap = 4.0;
  static const double counterRight = 24.0;
  static const double counterBottom = 20.0;
  static const double counterLineGap = 3.0;
  static const double toastInsetLeft = 16.0;
  static const double toastTop = 20.0;
  static const double verdictInset = 24.0;
  static const double verdictRadius = 7.0;
  static const double verdictPadding = 4.0;
  static const double verdictSpacing = 4.0;
  static const double verdictButtonSize = 34.0;
  static const double verdictIconSize = 17.0;
  static const double verdictButtonRadius = 5.0;
  static const double verdictSeparatorWidth = 1.0;
  static const double verdictSeparatorHeight = 18.0;
  static const double verdictSeparatorHorizontalPadding = 3.0;
  static const double verdictKeyHintPaddingLeft = 2.0;
  static const double verdictKeyHintPaddingRight = 6.0;

  // --- Mobile surface.
  static const double mobileCaptionInsetHorizontal = 12.0;
  static const double mobileCaptionBottom = 8.0;
  static const double mobileToastInset = 12.0;
  static const double mobileStripHeight = 150.0;
  static const double mobileStripPaddingHorizontal = 12.0;
  static const double mobileStripPaddingTop = 10.0;
  static const double mobileActionButtonSize = 30.0;
  static const double mobileActionIconSize = 15.0;
  static const double mobileActionRowGap = 9.0;
  static const double mobileTileSelectedWidth = 78.0;
  static const double mobileTileSelectedHeight = 52.0;
  static const double mobileTileWidth = 66.0;
  static const double mobileTileHeight = 44.0;
  static const double mobileTileRadius = 3.0;
  static const double mobileTileSelectedBorderWidth = 1.0;
  static const double mobileTileDecodeEdge = 200.0;
  static const double mobileTileStatusDotInset = 3.0;
  static const double mobileTileStatusDotSize = 6.0;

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

  /// The chip grid's column count at a given (clamped) column width.
  static int gridColumnsForWidth(double width) {
    return width < darkroomGeometryParameters.twoColumnWidth ? 1 : 2;
  }

  /// The pixel height of one grid ROW at a given column width, including the
  /// spacing that follows it. Built from the same numbers the grid delegate
  /// uses, so the anchoring arithmetic cannot drift from the layout.
  static double rowExtentForWidth(double width) {
    final columns = gridColumnsForWidth(width);
    final padding = darkroomGeometryParameters.stripPadding;
    final gap = darkroomGeometryParameters.stripGap;
    final cross = width - 2 * padding - gap * (columns - 1);
    final cell = math.max(1.0, cross) / columns;
    return cell / chipAspect + gap;
  }
}

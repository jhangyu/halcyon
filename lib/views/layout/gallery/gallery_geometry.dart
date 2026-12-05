import '../common/adaptive_geometry.dart';

/// The gallery row of the adaptive-layout parameter table (`THEMES.gallery`
/// in `adaptive-geometry.js` ae4feae3). Lengths are the scale-1.0 values;
/// `computeLayout` scales them.
const ThemeGeometryParameters galleryGeometryParameters =
    ThemeGeometryParameters(
      chromeInsetStep: 4,
      pointerButton: 34,
      buttonGapStep: 0,
      titleFont: 13,
      detailFont: 10.5,
      metaFont: 9.5,
      stripPadding: 8,
      stripGap: 6,
      twoColumnWidth: double.infinity,
      floorChipWidth: 31,
      columnHeader: ColumnHeader(
        texts: [
          HeaderText('folderCap', RegionRole.gutterChrome, TypeRole.meta),
        ],
      ),
      columnFooter: ColumnFooter(
        order: [FooterPart.texts, FooterPart.buttons],
        texts: [HeaderText('counter', RegionRole.counter, TypeRole.meta)],
        buttons: ['star', 'trash', 'openFolder', 'menu'],
        rowOnlyAboveRest: true,
      ),
      caption: CaptionSpec(
        corner: CaptionCorner.bottomRight,
        lines: [
          CaptionLine('fileName', TypeRole.title),
          CaptionLine('rule', null),
          CaptionLine('camera', TypeRole.detail),
          CaptionLine('exposure', TypeRole.detail),
        ],
      ),
      corner: null,
      verdict: null,
    );

/// Every geometry literal of the `gallery` theme, in one table.
///
/// Values are the ones the surfaces used before they were hoisted here; the
/// adaptive-layout round replaces constants with formulas in this one place.
abstract final class GalleryGeometryTokens {
  // --- Desktop gutter ---
  static const double columnMinWidth = 90.0;
  static const double columnMaxWidth = 200.0;
  static const double seamWidth = 1;

  /// Pointer target of the resize handle at the gutter's right edge.
  static const double handleHitWidth = 12;

  /// How far the handle's dead zone extends past the gutter over the photo.
  static const double handleOverhang = 4;
  static const double gripWidth = 1;
  static const double gripHeight = 26;
  static const double gripRightInset = 2;

  // --- Desktop overlays ---
  static const double captionRight = 20;
  static const double captionBottom = 16;
  static const double toastLeft = 106;
  static const double toastBottom = 20;
  static const double widthBadgeTop = 14;
  static const double widthBadgeRight = 14;
  static const double widthBadgeHorizontalPadding = 10;
  static const double widthBadgeVerticalPadding = 3;
  static const double widthBadgeRadius = 20;
  static const double widthBadgeFontSize = 10;
  static const double widthBadgeLetterSpacingEm = 0.08;

  // --- Desktop column chip ---
  static const double chipRestingWidth = 74;
  static const double chipAspect = 3 / 2;
  static const double chipRadius = 2;
  static const double chipSelectedBorderWidth = 2;
  static const double chipBorderWidth = 1;
  static const double chipDotSize = 6;
  static const double chipDotInset = 4;

  /// Requested bitmap long edge, constant at every drawn chip size.
  static const double chipDecodeWidth = 200;
  static const double filmstripHorizontalPadding = 8.0;
  static const double filmstripRestingGap = 6.0;
  static const double filmstripDraggedGap = 8.0;

  /// Width above which the gutter counts as dragged.
  static const double restingGutterWidth = 90;

  // --- Desktop column sections ---
  static const double columnMinContentHeight = 320;
  static const double capTopPadding = 12;
  static const double capHorizontalPadding = 10;
  static const double capBottomPadding = 8;
  static const double capRestingFontSize = 9;
  static const double capDraggedFontSize = 12;
  static const double capRestingLetterSpacingEm = 0.14;
  static const double capDraggedLetterSpacingEm = 0.18;
  static const double plateTopPadding = 9;
  static const double plateHorizontalPadding = 8;
  static const double plateBottomPadding = 7;
  static const double plateRestingFontSize = 10;
  static const double plateDraggedFontSize = 11;
  static const double plateRestingLetterSpacingEm = 0.12;
  static const double plateDraggedLetterSpacingEm = 0.14;
  static const double marksTopPadding = 6;
  static const double marksBottomPadding = 12;
  static const double marksGap = 2;
  static const double separatorRestingWidth = 22;
  static const double separatorRestingHeight = 1;
  static const double separatorDraggedWidth = 1;
  static const double separatorDraggedHeight = 20;
  static const double markButtonSize = 34;
  static const double markButtonRadius = 5;
  static const double markIconSize = 17;

  // --- Mobile strip ---
  static const double mobileChipWidth = 60;
  static const double mobileChipHeight = 46;
  static const double mobileChipWidthSelected = 78;
  static const double mobileChipHeightSelected = 62;
  static const double mobileChipDecodeWidth = 200;
  static const double mobileStripHeight = 92;
  static const double mobileStripHorizontalPadding = 14;
  static const double mobileChipSelectedBorderWidth = 2;
  static const double mobileChipBorderWidth = 1;

  // --- Mobile wall label ---
  static const double mobileLabelLeft = 22;
  static const double mobileLabelBottom = 34;
  static const double mobileLabelWidth = 250;
  static const double mobileLabelLeftPadding = 11;
  static const double mobileLabelNameFontSize = 12.5;
  static const double mobileLabelNameLetterSpacingEm = 0.02;
  static const double mobileLabelCountFontSize = 9.5;
  static const double mobileLabelCountLetterSpacingEm = 0.1;
  static const double mobileLabelLineGap = 4;
  static const double mobileLabelMarksGap = 3;
  static const double mobileToastLeft = 22;
  static const double mobileToastBottom = 12;
  static const double mobileToastRight = 22;
  static const double mobileMarkIconSize = 18;
  static const double mobileMarkGap = 10;

  // --- Mobile welcome ---
  static const double welcomeHorizontalPadding = 28;
  static const double welcomeMountWidth = 300;
  static const double welcomeMountHeight = 200;
  static const double welcomeMountInset = 9;
  static const double welcomeAfterMountGap = 28;
  static const double welcomeBrandFontSize = 9;
  static const double welcomeBrandLetterSpacingEm = 0.22;
  static const double welcomeBrandGap = 10;
  static const double welcomeTitleFontSize = 18;
  static const double welcomeTitleLetterSpacingEm = 0.01;
  static const double welcomeTitleGap = 8;
  static const double welcomeBodyFontSize = 12;
  static const double welcomeBodyLineHeight = 1.6;
  static const double welcomeBodyLetterSpacingEm = 0.02;
  static const double welcomeRuleGap = 18;
  static const double welcomeRuleWidth = 40;
  static const double welcomeButtonMinHeight = 44;
  static const double welcomeButtonHorizontalPadding = 20;
  static const double welcomeButtonRadius = 5;
  static const double welcomeButtonIconSize = 15;
}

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
  static const double seamWidth = 1;

  /// Pointer target of the resize handle at the gutter's right edge.
  static const double handleHitWidth = 12;

  /// How far the handle's dead zone extends past the gutter over the photo.
  static const double handleOverhang = 4;
  static const double gripWidth = 1;
  static const double gripHeight = 26;
  static const double gripRightInset = 2;

  // --- Desktop overlays ---
  static const double widthBadgeLetterSpacingEm = 0.08;

  // --- Desktop column chip ---
  static const double chipRadius = 2;
  static const double chipSelectedBorderWidth = 2;
  static const double chipBorderWidth = 1;
  static const double chipDotSize = 6;
  static const double chipDotInset = 4;

  // --- Desktop column sections ---
  static const double capRestingLetterSpacingEm = 0.14;
  static const double plateRestingLetterSpacingEm = 0.12;
  static const double markButtonRadius = 5;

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

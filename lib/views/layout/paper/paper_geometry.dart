import '../common/adaptive_geometry.dart';

/// The `paper` row of the shared geometry table (spec-scaling.md §6). Equal to
/// `THEMES.paper` in adaptive-geometry.js. Lengths are the scale-1.0 values;
/// `computeLayout` multiplies them by the chrome scale.
const ThemeGeometryParameters paperGeometryParameters = ThemeGeometryParameters(
  chromeInsetStep: 5,
  pointerButton: 32,
  buttonGapStep: 1,
  titleFont: 15,
  detailFont: 11,
  metaFont: 10.5,
  stripPadding: 8,
  stripGap: 7,
  twoColumnWidth: 171,
  floorChipWidth: 31,
  columnHeader: ColumnHeader(buttons: ['openFolder', 'menu']),
  columnFooter: ColumnFooter(
    order: [FooterPart.buttons, FooterPart.texts],
    texts: [HeaderText('counter', RegionRole.counter, TypeRole.meta)],
    buttons: ['star', 'trash'],
    rowOnlyAboveRest: false,
  ),
  caption: CaptionSpec(
    corner: CaptionCorner.bottomLeft,
    lines: [
      CaptionLine('fileName', TypeRole.title),
      CaptionLine('exposure', TypeRole.detail),
    ],
  ),
  corner: CornerSpec(text: 'counter', typeRole: TypeRole.detail),
  verdict: null,
);

/// Every geometry literal of the `paper` theme in one table. Values are the
/// ones the surfaces drew before the table existed; the adaptive layout round
/// replaces constants here, in one place.
abstract final class PaperGeometryTokens {
  // Gutter drag range and handle hit widths.
  static const double columnMinWidth = 40.0;
  static const double columnRestWidth = 90.0;
  static const double columnMaxWidth = 200.0;
  static const double narrowColumnWidth = 60.0;
  static const double innerHandleWidth = 5.0;
  static const double outerHandleWidth = 6.0;

  // Chip grid.
  static const double chipRestWidth = 74.0;
  static const double chipAspect = 74 / 49;
  static const double chipFloorWidth = 31.0;
  static const double chipFloorHeight = 21.0;
  static const double twoColumnWidth = 171.0;
  static const double stripGap = 7.0;
  static const double gridPadding = 8.0;
  static const double chipSourceWidth = 200.0;
  static const double chipCornerRadius = 3.0;
  static const double chipSelectedBorderWidth = 2.0;
  static const double chipStatusDotSize = 11.0;
  static const double chipStatusDotOffset = -3.0;

  // Desktop overlays on the photo.
  static const double captionLeftInset = 26.0;
  static const double captionBottomInset = 20.0;
  static const double captionTitleFontSize = 15.0;
  static const double captionDetailFontSize = 11.0;
  static const double captionDetailGap = 5.0;
  static const double overCountRightInset = 26.0;
  static const double overCountBottomInset = 22.0;
  static const double overCountFontSize = 13.0;
  static const double toastLeftInset = 16.0;
  static const double toastBottomInset = 20.0;
  static const double widthBadgeTopInset = 16.0;
  static const double widthBadgeLeftInset = 16.0;
  static const double widthBadgeHorizontalPadding = 13.0;
  static const double widthBadgeVerticalPadding = 7.0;
  static const double widthBadgeCornerRadius = 8.0;
  static const double widthBadgeFontSize = 14.0;

  // Desktop column chrome.
  static const double columnHeadHeight = 44.0;
  static const double columnHeadFolderLeftInset = 12.0;
  static const double columnHeadMenuRightInset = 11.0;
  static const double columnToolsTopPadding = 10.0;
  static const double columnToolsBottomPadding = 12.0;
  static const double columnToolsSidePadding = 8.0;
  static const double columnCounterTopPadding = 2.0;
  static const double columnCounterFontSize = 11.0;

  // Phone triage surface.
  static const double mobileLabelLeftPadding = 20.0;
  static const double mobileLabelTopPadding = 14.0;
  static const double mobileLabelRightPadding = 20.0;
  static const double mobileLabelBottomPadding = 10.0;
  static const double mobileLabelTitleFontSize = 15.0;
  static const double mobileLabelTitleGap = 5.0;
  static const double mobileLabelCounterGap = 6.0;
  static const double mobileLabelCounterFontSize = 10.5;

  // Phone welcome screen.
  static const double mobileWelcomeSidePadding = 28.0;
  static const double mobileWelcomeMountWidth = 300.0;
  static const double mobileWelcomeMountHeight = 200.0;
  static const double mobileWelcomeMountInnerPadding = 9.0;
  static const double mobileWelcomeTitleTopGap = 28.0;
  static const double mobileWelcomeTitleFontSize = 19.0;
  static const double mobileWelcomeBodyTopGap = 8.0;
  static const double mobileWelcomeBodyFontSize = 12.0;
  static const double mobileWelcomeBodyLineHeight = 1.6;
  static const double mobileWelcomeRuleWidth = 40.0;
  static const double mobileWelcomeRuleVerticalMargin = 16.0;
  static const double mobileWelcomeButtonMinimumHeight = 44.0;
  static const double mobileWelcomeHintTopGap = 14.0;
  static const double mobileWelcomeHintFontSize = 10.5;

  // Desktop welcome screen.
  static const double welcomeMountWidth = 432.0;
  static const double welcomeMountHeight = 288.0;
  static const double welcomeMountInnerPadding = 12.0;
  static const double welcomeTitleTopGap = 36.0;
  static const double welcomeTitleFontSize = 21.0;
  static const double welcomeBodyTopGap = 9.0;
  static const double welcomeBodyWidth = 392.0;
  static const double welcomeBodyFontSize = 12.5;
  static const double welcomeBodyLineHeight = 1.65;
  static const double welcomeRuleWidth = 44.0;
  static const double welcomeRuleVerticalMargin = 20.0;
  static const double welcomeHintTopGap = 14.0;
  static const double welcomeHintFontSize = 10.5;

  // Shared hairlines.
  static const double ruleHeight = 1.0;
}

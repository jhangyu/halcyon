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
  corner: CornerSpec(text: 'starredCounter', typeRole: TypeRole.detail),
  verdict: null,
);

/// Every geometry literal of the `paper` theme in one table. Values are the
/// ones the surfaces drew before the table existed; the adaptive layout round
/// replaces constants here, in one place.
abstract final class PaperGeometryTokens {
  // Chip grid.
  static const double chipCornerRadius = 3.0;
  static const double chipSelectedBorderWidth = 2.0;
  static const double chipStatusDotSize = 11.0;
  static const double chipStatusDotOffset = -3.0;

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

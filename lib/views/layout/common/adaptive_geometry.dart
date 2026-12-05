/// The single shared geometry module of the adaptive layout: a line-for-line
/// port of `adaptive-geometry.js` (spec-scaling.md §2–§8).
///
/// Pure Dart: `dart:math` only, so a plain `dart` script can compare it with
/// the JavaScript module. It holds no theme names: each theme passes its own
/// [ThemeGeometryParameters]. Coordinates are logical px, origin top-left.
/// The thumbnail source size is an input ([computeLayout]'s
/// `thumbnailSourceLongEdge`), so the one definition of 200 stays in
/// `kSidebarThumbnailLongEdge` (`thumbnail_derivation.dart`, not pure Dart).
library;

import 'dart:math' as math;

// --- constants (§3, §6, §9) --------------------------------------------------

/// Drag range of the column at chrome scale 1.0 (user ruling: 40–200, rest 90).
/// Every layout length, including this range, is multiplied by the chrome scale.
const double columnWidthMinimum = 40.0;
const double columnWidthRest = 90.0;
const double columnWidthMaximum = 200.0;

/// Minimum touch target on touch input; also the touch column floor (D7).
const double touchTarget = 48.0;

/// Fewest chips the strip shows at rest (design lead 2026-12-06).
const int minimumChipsAtRest = 3;

/// Smallest window the column layout is specified for (§9).
const ({double width, double height}) minimumWindow = (
  width: 480.0,
  height: 420.0,
);

/// The photo the layout is designed around (frozen spec rule 1: 3:2).
const double referencePhotoAspect = 3 / 2;

/// Logical short edge that maps to chrome scale 1.0 (user ruling 2026-12-06).
const double referenceShortEdge = 1080.0;

/// Never smaller than today; the cap 2.0 keeps the resting chip under the
/// thumbnail source size.
const double minimumChromeScale = 1.0;
const double maximumChromeScale = 2.0;

const double _lineHeightFactor = 1.3;

/// Text width estimate: average glyph advance as a fraction of font size.
const double _averageGlyphWidthFactor = 0.55;

/// Smallest side padding a button row may leave inside the column (at scale 1).
const double _columnRowSidePadding = 4.0;

/// Base spacing scale (logical px at chrome scale 1.0).
const List<double> _spacingBase = [4, 8, 12, 16, 20, 24];
const double _toastBaseWidth = 320.0;

/// Status toast height at chrome scale 1.0 (region `statusToast` = this × s).
const double statusToastBaseHeight = 32.0;
const double _widthBadgeBaseWidth = 64.0;
const double _widthBadgeBaseHeight = 22.0;

/// Caption rule width at chrome scale 1.0 (the rule line = round(this × s), at
/// most the caption width).
const double captionRuleBaseWidth = 44.0;

/// The longest real string each text kind must fit (stage3-review.md B2):
/// four-digit folders, a long camera file name, the joined camera + exposure
/// line. A text region gets the available width at its alignment edge; when
/// even that is too narrow for its string, its font shrinks until it fits.
/// ponytail: four-digit counts; a 10 000+ folder relies on the widget's
/// single-line scale-down.
const Map<String, String> _sampleText = {
  'fileName': 'IMG_20241105_183012.CR3',
  'camera': 'Canon EOS R5 Mark II',
  'exposure': 'NIKON Z 8 · 85 mm · ƒ/5.6 · 1/500 · ISO 200',
  'counter': '1234 / 5678',
  // Darkroom tallies wording (fdd001b darkroom_desktop.dart:175).
  'markedCounter': '1234 starred · 567 marked',
  'progressCounter': '1234 / 5678',
  // Paper over-photo counter format (paper_desktop.dart `_overCount`).
  'starredCounter': '1234 / 5678 · 567 starred',
  'verdictKeyHint': 'S · X',
  'folderCap': 'FOLDER',
};

// --- public types ---------------------------------------------------------------

enum InputKind { pointer, touch }

/// width >= height -> column; otherwise stack, the persistent bottom bar (D1).
enum LayoutMode { column, stack }

enum RegionRole {
  viewport,
  photo,
  strip,
  chip,
  gutterChrome,
  overlay,
  caption,
  counter,
  touchTarget,
}

enum TypeRole { title, detail, meta }

enum TextAlignment { left, right }

enum StripAxis { vertical, horizontal }

enum CaptionCorner { bottomLeft, bottomRight }

enum FooterPart { texts, buttons }

class LayoutRect {
  const LayoutRect(this.x, this.y, this.width, this.height);

  final double x;
  final double y;
  final double width;
  final double height;

  double get right => x + width;
  double get bottom => y + height;
}

class SizeClass {
  const SizeClass({
    required this.mode,
    required this.aspect,
    required this.shortEdge,
    required this.chromeScale,
    required this.input,
  });

  final LayoutMode mode;
  final double aspect;
  final double shortEdge;
  final double chromeScale;
  final InputKind input;
}

class Spacing {
  const Spacing({
    required this.space1,
    required this.space2,
    required this.space3,
    required this.space4,
    required this.space5,
    required this.space6,
    required this.chromeInset,
  });

  final double space1;
  final double space2;
  final double space3;
  final double space4;
  final double space5;
  final double space6;
  final double chromeInset;

  double get min => space1;
  double get max => space6;
}

class TypeScale {
  const TypeScale({
    required this.title,
    required this.detail,
    required this.meta,
  });

  final double title;
  final double detail;
  final double meta;

  double of(TypeRole role) => switch (role) {
    TypeRole.title => title,
    TypeRole.detail => detail,
    TypeRole.meta => meta,
  };
}

class TextLine {
  const TextLine({
    required this.name,
    required this.isRule,
    required this.typeRole,
    required this.fontSize,
    required this.text,
    required this.align,
    required this.rect,
  });

  final String name;
  final bool isRule;
  final TypeRole? typeRole;
  final double? fontSize;
  final String? text;
  final TextAlignment align;
  final LayoutRect rect;
}

class LayoutRegion {
  const LayoutRegion({
    required this.name,
    required this.role,
    required this.rect,
    this.parent,
    this.floating = false,
    this.transient = false,
    this.action,
    this.align,
    this.alignGroup,
    this.siblingGroup,
    this.hierarchyRank,
    this.fontSize,
    this.text,
    this.textAlign,
    this.lines,
    this.arrangement,
    this.selected,
    this.tapCell,
  });

  /// Stable id, e.g. `viewport`, `photo`, `column`, `controlsColumn`,
  /// `filmstrip`, `chip.<row>.<index>`, `columnHeader.openFolder`,
  /// `columnFooter.menu`, `caption`, `cornerText`, `cornerProgress`,
  /// `verdict.star`, `verdict.keyHint`, `statusToast`, `widthBadge`, `bar`,
  /// `stripRow`, `controlsRow`.
  final String name;
  final RegionRole role;
  final LayoutRect rect;
  final String? parent;
  final bool floating;
  final bool transient;

  /// star | trash | openFolder | menu | options (button regions only).
  final String? action;
  final String? align;
  final String? alignGroup;
  final String? siblingGroup;
  final int? hierarchyRank;
  final double? fontSize;
  final String? text;
  final TextAlignment? textAlign;
  final List<TextLine>? lines;

  /// `row` or `stack` for a button container.
  final String? arrangement;
  final bool? selected;

  /// A chip's tap area: the cell around the chip (line pitch, outer lines
  /// extended to the strip edge).
  final LayoutRect? tapCell;
}

class StripGeometry {
  const StripGeometry({
    required this.axis,
    required this.columns,
    required this.rows,
    required this.chipWidth,
    required this.chipHeight,
    required this.padding,
    required this.gap,
    required this.capped,
    required this.visibleCount,
  });

  final StripAxis axis;
  final int columns;
  final int rows;
  final double chipWidth;
  final double chipHeight;
  final double padding;
  final double gap;

  /// The chip hit the thumbnail-source cap (extra room adds lines, not size).
  final bool capped;
  final int visibleCount;
}

/// The portrait bottom bar: the strip row plus, when the controls do not fit
/// beside the strip, a controls row.
class BarGeometry {
  const BarGeometry({
    required this.height,
    required this.stripRowHeight,
    required this.controlsRowHeight,
    required this.controlsInline,
  });

  final double height;
  final double stripRowHeight;
  final double controlsRowHeight;
  final bool controlsInline;
}

class ChipLawResult {
  const ChipLawResult({
    required this.width,
    required this.columns,
    required this.chipWidth,
    required this.chipHeight,
    required this.padding,
    required this.gap,
    required this.capped,
  });

  final double width;
  final int columns;
  final double chipWidth;
  final double chipHeight;
  final double padding;
  final double gap;
  final bool capped;
}

class HeaderText {
  const HeaderText(this.name, this.role, this.typeRole);

  final String name;
  final RegionRole role;
  final TypeRole typeRole;
}

class ColumnHeader {
  const ColumnHeader({this.texts = const [], this.buttons = const []});

  final List<HeaderText> texts;
  final List<String> buttons;
}

class ColumnFooter {
  const ColumnFooter({
    required this.order,
    required this.texts,
    required this.buttons,
    required this.rowOnlyAboveRest,
  });

  final List<FooterPart> order;
  final List<HeaderText> texts;
  final List<String> buttons;
  final bool rowOnlyAboveRest;
}

/// One caption line. A null [typeRole] draws the thin rule.
class CaptionLine {
  const CaptionLine(this.name, this.typeRole);

  final String name;
  final TypeRole? typeRole;
}

class CaptionSpec {
  const CaptionSpec({required this.corner, required this.lines});

  final CaptionCorner corner;
  final List<CaptionLine> lines;
}

class CornerSpec {
  const CornerSpec({
    required this.text,
    required this.typeRole,
    this.buttons = const [],
    this.progress,
  });

  final String text;
  final TypeRole typeRole;
  final List<String> buttons;

  /// The progress line (`37 / 412`) above [text], region `cornerProgress`.
  final HeaderText? progress;
}

/// The only per-theme data (spec §6 table). Every formula is shared.
/// Lengths are the scale-1.0 values; the module multiplies them by the chrome
/// scale.
class ThemeGeometryParameters {
  const ThemeGeometryParameters({
    required this.chromeInsetStep,
    required this.pointerButton,
    required this.buttonGapStep,
    required this.titleFont,
    required this.detailFont,
    required this.metaFont,
    required this.stripPadding,
    required this.stripGap,
    required this.twoColumnWidth,
    required this.floorChipWidth,
    required this.columnHeader,
    required this.columnFooter,
    required this.caption,
    required this.corner,
    required this.verdict,
    this.verdictKeyHint,
  });

  /// Index into the six-step spacing scale.
  final int chromeInsetStep;
  final double pointerButton;
  final int buttonGapStep;
  final double titleFont;
  final double detailFont;
  final double metaFont;
  final double stripPadding;
  final double stripGap;

  /// Strip width from which chips use two columns; `double.infinity` = never.
  final double twoColumnWidth;
  final double floorChipWidth;
  final ColumnHeader columnHeader;
  final ColumnFooter columnFooter;
  final CaptionSpec caption;
  final CornerSpec? corner;
  final List<String>? verdict;

  /// The key hint (`S · X`) after the verdict buttons, region
  /// `verdict.keyHint`, on pointer input only.
  final HeaderText? verdictKeyHint;
}

class AdaptiveLayout {
  AdaptiveLayout({
    required this.sizeClass,
    required this.devicePixelRatio,
    required this.windowWidth,
    required this.windowHeight,
    required this.columnWidth,
    required this.dragMinimum,
    required this.dragMaximum,
    required this.sideWidth,
    required this.controlsInline,
    required this.bar,
    required this.spacing,
    required this.type,
    required this.buttonSize,
    required this.strip,
    required this.regions,
  }) : _byName = {for (final region in regions) region.name: region};

  final SizeClass sizeClass;
  final double devicePixelRatio;
  final double windowWidth;
  final double windowHeight;

  /// The dragged strip size: the column width in column mode, the strip-row
  /// height in stack mode (same drag range).
  final double columnWidth;

  /// Drag floor and ceiling at this chrome scale (the floor rises to the touch
  /// target on touch input).
  final double dragMinimum;
  final double dragMaximum;

  /// Column mode: everything left of the viewport (controls column + strip).
  /// Null in stack mode.
  final double? sideWidth;
  final bool controlsInline;

  /// Null in column mode.
  final BarGeometry? bar;
  final Spacing spacing;
  final TypeScale type;
  final double buttonSize;
  final StripGeometry strip;
  final List<LayoutRegion> regions;
  final Map<String, LayoutRegion> _byName;

  bool has(String name) => _byName.containsKey(name);

  LayoutRegion operator [](String name) {
    final region = _byName[name];
    if (region == null) {
      throw StateError(
        'AdaptiveLayout: expected a region named "$name" in ${sizeClass.mode.name} mode, '
        'got ${_byName.keys.toList()}',
      );
    }
    return region;
  }
}

// --- helpers --------------------------------------------------------------------

double _clamp(double value, double minimum, double maximum) =>
    math.min(maximum, math.max(minimum, value));

/// JavaScript `Math.round`: halves round toward positive infinity.
double _roundHalfUp(double value) => (value + 0.5).floorToDouble();

double _roundToHalf(double value) => _roundHalfUp(value * 2) / 2;

double _roundTo(double value, int places) {
  final factor = math.pow(10, places).toDouble();
  return _roundHalfUp(value * factor) / factor;
}

LayoutRect _box(double x, double y, double width, double height) => LayoutRect(
  _roundTo(x, 3),
  _roundTo(y, 3),
  _roundTo(width, 3),
  _roundTo(height, 3),
);

double _textWidth(String text, double fontSize) =>
    text.length * fontSize * _averageGlyphWidthFactor;

/// The font size at which [text] fits [availableWidth], never above [fontSize].
double _fitFont(String text, double fontSize, double availableWidth) => math
    .min(fontSize, availableWidth / (text.length * _averageGlyphWidthFactor));

double _lineHeight(double fontSize) => fontSize * _lineHeightFactor;

typedef _Origin = ({double x, double y});
typedef _Placer = _Origin Function(double width, double height);

LayoutRegion _region(
  String name,
  RegionRole role,
  double x,
  double y,
  double width,
  double height, {
  String? parent,
  bool floating = false,
  bool transient = false,
  String? action,
  String? align,
  String? alignGroup,
  String? siblingGroup,
  int? hierarchyRank,
  double? fontSize,
  String? text,
  TextAlignment? textAlign,
  List<TextLine>? lines,
  String? arrangement,
  bool? selected,
  LayoutRect? tapCell,
}) => LayoutRegion(
  name: name,
  role: role,
  rect: _box(x, y, width, height),
  parent: parent,
  floating: floating,
  transient: transient,
  action: action,
  align: align,
  alignGroup: alignGroup,
  siblingGroup: siblingGroup,
  hierarchyRank: hierarchyRank,
  fontSize: fontSize,
  text: text,
  textAlign: textAlign,
  lines: lines,
  arrangement: arrangement,
  selected: selected,
  tapCell: tapCell,
);

// --- §4 size class ---------------------------------------------------------------

/// The size class of a window: layout mode, short edge and the one chrome scale
/// `clamp(shortEdge / 1080, 1, 2)` that multiplies every layout length.
SizeClass sizeClassFor(double width, double height, InputKind input) {
  final shortEdge = math.min(width, height);
  return SizeClass(
    mode: width >= height ? LayoutMode.column : LayoutMode.stack,
    aspect: _roundTo(width / height, 4),
    shortEdge: shortEdge,
    chromeScale: _roundTo(
      _clamp(
        shortEdge / referenceShortEdge,
        minimumChromeScale,
        maximumChromeScale,
      ),
      4,
    ),
    input: input,
  );
}

// --- §5 tokens ---------------------------------------------------------------------

class _Tokens {
  const _Tokens({
    required this.spacing,
    required this.type,
    required this.buttonSize,
    required this.buttonGap,
  });

  final Spacing spacing;
  final TypeScale type;
  final double buttonSize;
  final double buttonGap;
}

_Tokens _tokensFor(
  ThemeGeometryParameters theme,
  double chromeScale,
  InputKind input,
) {
  final steps = [
    for (final base in _spacingBase) _roundHalfUp(base * chromeScale),
  ];
  final pointerButton = _roundHalfUp(theme.pointerButton * chromeScale);
  return _Tokens(
    spacing: Spacing(
      space1: steps[0],
      space2: steps[1],
      space3: steps[2],
      space4: steps[3],
      space5: steps[4],
      space6: steps[5],
      chromeInset: steps[theme.chromeInsetStep],
    ),
    type: TypeScale(
      title: _roundToHalf(theme.titleFont * chromeScale),
      detail: _roundToHalf(theme.detailFont * chromeScale),
      meta: _roundToHalf(theme.metaFont * chromeScale),
    ),
    buttonSize: input == InputKind.touch
        ? math.max(touchTarget, pointerButton)
        : pointerButton,
    buttonGap: steps[theme.buttonGapStep],
  );
}

// --- §6 chip law: ONE law for every theme (D6) ------------------------------------

/// The column range at one chrome scale.
({double minimum, double rest, double maximum}) columnRange(
  double chromeScale,
) => (
  minimum: columnWidthMinimum * chromeScale,
  rest: columnWidthRest * chromeScale,
  maximum: columnWidthMaximum * chromeScale,
);

/// The one chip rule. Every length is multiplied by [chromeScale], so the law
/// at scale s is the scale-1 law drawn s times larger. Above the rest width
/// chips fill the strip; below it they shrink linearly from the rest chip to
/// the floor chip. A [crossCap] limits the cross-axis size: extra room adds
/// lines, never size.
ChipLawResult chipLaw(
  double stripWidth,
  ThemeGeometryParameters theme, {
  double chromeScale = 1.0,
  double? crossCap,
}) {
  final range = columnRange(chromeScale);
  final padding = theme.stripPadding * chromeScale;
  final gap = theme.stripGap * chromeScale;
  final twoColumnWidth = theme.twoColumnWidth * chromeScale;
  final floorChipWidth = theme.floorChipWidth * chromeScale;
  final width = _clamp(stripWidth, range.minimum, range.maximum);
  var columns = width >= twoColumnWidth ? 2 : 1;
  double chipWidth;
  if (width >= range.rest) {
    chipWidth = (width - 2 * padding - gap * (columns - 1)) / columns;
  } else {
    final restChipWidth = range.rest - 2 * padding;
    final progress = (width - range.minimum) / (range.rest - range.minimum);
    chipWidth = floorChipWidth + progress * (restChipWidth - floorChipWidth);
  }
  var capped = false;
  if (crossCap != null && chipWidth > crossCap) {
    chipWidth = crossCap;
    columns = math.max(
      columns,
      ((width - 2 * padding + gap) / (crossCap + gap)).floor(),
    );
    capped = true;
  }
  return ChipLawResult(
    width: width,
    columns: columns,
    chipWidth: chipWidth,
    chipHeight: chipWidth / referencePhotoAspect,
    padding: padding,
    gap: gap,
    capped: capped,
  );
}

/// The cap on the strip's cross axis: a chip's long edge is at most the
/// thumbnail source long edge divided by the device pixel ratio. The column's
/// cross axis is the chip width (long edge); the bar's is the chip height.
double crossAxisCap(
  double devicePixelRatio,
  StripAxis axis,
  int thumbnailSourceLongEdge,
) {
  final longEdge = thumbnailSourceLongEdge / devicePixelRatio;
  return axis == StripAxis.horizontal
      ? longEdge / referencePhotoAspect
      : longEdge;
}

({double width, double height}) _fitPhoto(double boxWidth, double boxHeight) {
  final width = math.min(boxWidth, boxHeight * referencePhotoAspect);
  return (width: width, height: width / referencePhotoAspect);
}

// --- shared builders -----------------------------------------------------------------

class _Context {
  const _Context({
    required this.width,
    required this.height,
    required this.theme,
    required this.inputKind,
    required this.devicePixelRatio,
    required this.thumbnailSourceLongEdge,
    required this.chromeScale,
    required this.columnFloor,
    required this.restColumnWidth,
    required this.columnWidthExplicit,
    required this.columnWidth,
    required this.tokens,
  });

  final double width;
  final double height;
  final ThemeGeometryParameters theme;
  final InputKind inputKind;
  final double devicePixelRatio;
  final int thumbnailSourceLongEdge;
  final double chromeScale;
  final double columnFloor;
  final double restColumnWidth;
  final bool columnWidthExplicit;
  final double columnWidth;
  final _Tokens tokens;

  Spacing get spacing => tokens.spacing;
  TypeScale get type => tokens.type;
  double get buttonSize => tokens.buttonSize;
  double get buttonGap => tokens.buttonGap;
  bool get touch => inputKind == InputKind.touch;
}

class _ButtonRow {
  const _ButtonRow(
    this.all,
    this.width,
    this.height, {
    required this.buttonsWidth,
    required this.gap,
    required this.x,
    required this.y,
  });

  final List<LayoutRegion> all;
  final double width;
  final double height;
  final double buttonsWidth;
  final double gap;
  final double x;
  final double y;
}

/// A row or stack of buttons inside one container region: a row when it fits
/// [availableWidth] and is allowed, else a vertical stack.
_ButtonRow _buttonRow(
  String name,
  List<String> actions,
  _Context context, {
  required String parent,
  required double availableWidth,
  required _Placer place,
  double? gap,
  bool rowAllowed = true,
  RegionRole role = RegionRole.gutterChrome,
  bool floating = false,
  String? align,
  String? alignGroup,
  double trailingWidth = 0,
}) {
  // trailingWidth: room the container keeps right of the buttons (the verdict
  // key hint).
  final buttonSize = context.buttonSize;
  final effectiveGap = gap ?? context.buttonGap;
  final rowWidth =
      actions.length * buttonSize + (actions.length - 1) * effectiveGap;
  final asRow = rowAllowed && rowWidth <= availableWidth;
  final buttonsWidth = asRow ? rowWidth : buttonSize;
  final width = buttonsWidth + trailingWidth;
  final height = asRow
      ? buttonSize
      : actions.length * buttonSize + (actions.length - 1) * effectiveGap;
  final origin = place(width, height);
  final container = _region(
    name,
    role,
    origin.x,
    origin.y,
    width,
    height,
    parent: parent,
    floating: floating,
    arrangement: asRow ? 'row' : 'stack',
    align: align,
    alignGroup: alignGroup,
  );
  final buttons = [
    for (var index = 0; index < actions.length; index++)
      _region(
        '$name.${actions[index]}',
        RegionRole.touchTarget,
        asRow ? origin.x + index * (buttonSize + effectiveGap) : origin.x,
        asRow ? origin.y : origin.y + index * (buttonSize + effectiveGap),
        buttonSize,
        buttonSize,
        parent: name,
        floating: floating,
        action: actions[index],
        siblingGroup: '$name.buttons',
        align: asRow ? 'top' : 'centerX',
        alignGroup: asRow ? '$name.buttons' : null,
      ),
  ];
  return _ButtonRow(
    [container, ...buttons],
    width,
    height,
    buttonsWidth: buttonsWidth,
    gap: effectiveGap,
    x: origin.x,
    y: origin.y,
  );
}

class _BuiltLine {
  const _BuiltLine({
    required this.name,
    required this.isRule,
    required this.typeRole,
    required this.fontSize,
    required this.text,
    required this.relativeY,
    required this.width,
    required this.height,
  });

  final String name;
  final bool isRule;
  final TypeRole? typeRole;
  final double? fontSize;
  final String? text;
  final double relativeY;
  final double width;
  final double height;
}

/// A text block (caption): lines laid top-down, aligned left or right inside
/// the block.
class _TextBlock {
  _TextBlock._(
    this.width,
    this.height,
    this.fontSize,
    this._built,
    this._horizontalAlign,
  );

  factory _TextBlock(
    List<CaptionLine> lines,
    _Context context,
    TypeScale type,
    double maximumWidth,
    TextAlignment horizontalAlign,
    double lineGap,
  ) {
    final built = <_BuiltLine>[];
    var cursor = 0.0;
    var blockWidth = 0.0;
    var largestFont = 0.0;
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index];
      if (index > 0) cursor += lineGap;
      final typeRole = line.typeRole;
      if (typeRole == null) {
        final ruleWidth = math.min(
          _roundHalfUp(captionRuleBaseWidth * context.chromeScale),
          maximumWidth,
        );
        built.add(
          _BuiltLine(
            name: line.name,
            isRule: true,
            typeRole: null,
            fontSize: null,
            text: null,
            relativeY: cursor,
            width: ruleWidth,
            height: 1,
          ),
        );
        cursor += 1;
        blockWidth = math.max(blockWidth, ruleWidth);
        continue;
      }
      final text = _sampleText[line.name]!;
      final fontSize = _fitFont(text, type.of(typeRole), maximumWidth);
      largestFont = math.max(largestFont, fontSize);
      final width = _textWidth(text, fontSize);
      built.add(
        _BuiltLine(
          name: line.name,
          isRule: false,
          typeRole: typeRole,
          fontSize: fontSize,
          text: text,
          relativeY: cursor,
          width: width,
          height: _lineHeight(fontSize),
        ),
      );
      cursor += _lineHeight(fontSize);
    }
    // The block takes the whole available width; lines sit at its alignment
    // edge.
    blockWidth = maximumWidth;
    return _TextBlock._(
      blockWidth,
      cursor,
      largestFont,
      built,
      horizontalAlign,
    );
  }

  final double width;
  final double height;
  final double fontSize;
  final List<_BuiltLine> _built;
  final TextAlignment _horizontalAlign;

  List<TextLine> linesAt(double x, double y) => [
    for (final line in _built)
      TextLine(
        name: line.name,
        isRule: line.isRule,
        typeRole: line.typeRole,
        fontSize: line.fontSize,
        text: line.text,
        align: _horizontalAlign,
        rect: _box(
          switch (_horizontalAlign) {
            TextAlignment.right => x + width - line.width,
            TextAlignment.left => x,
          },
          y + line.relativeY,
          line.width,
          line.height,
        ),
      ),
  ];
}

/// A one-line text region that takes [availableWidth] (anchored by [place]);
/// its font shrinks when the longest real string would not fit.
LayoutRegion _textRegion(
  String name,
  RegionRole role,
  String text,
  double roleFontSize,
  double availableWidth,
  _Placer place, {
  required String parent,
  bool floating = false,
  String? align,
  String? alignGroup,
  int? hierarchyRank,
}) {
  final fontSize = _fitFont(text, roleFontSize, availableWidth);
  final height = _lineHeight(fontSize);
  final origin = place(availableWidth, height);
  return _region(
    name,
    role,
    origin.x,
    origin.y,
    availableWidth,
    height,
    parent: parent,
    floating: floating,
    align: align,
    alignGroup: alignGroup,
    hierarchyRank: hierarchyRank,
    fontSize: fontSize,
    text: text,
  );
}

/// A strip's rectangle as the chip placers read it (a region's rounded values,
/// or an unrounded probe box).
class _StripBox {
  const _StripBox(this.name, this.x, this.y, this.width, this.height);

  final String name;
  final double x;
  final double y;
  final double width;
  final double height;
}

_StripBox _stripBoxOf(LayoutRegion region) => _StripBox(
  region.name,
  region.rect.x,
  region.rect.y,
  region.rect.width,
  region.rect.height,
);

/// Tap cell on the cross axis for line [index] of [lines]: the line pitch
/// (chip + gap) around the chip, the outer lines extended to the strip edge.
({double start, double size}) _crossCell(
  int index,
  int lines,
  double chipStart,
  double chipSize,
  double gap,
  double stripStart,
  double stripSize,
) {
  final start = index == 0 ? stripStart : chipStart - gap / 2;
  final end = index == lines - 1
      ? stripStart + stripSize
      : chipStart + chipSize + gap / 2;
  return (start: start, size: end - start);
}

/// Main-axis gap: on touch the pitch is at least the touch target (the tap area
/// is the cell, so a small capped chip still gets >= 48).
double _mainAxisGap(double chipMain, double gap, bool touch) =>
    touch ? math.max(gap, touchTarget - chipMain) : gap;

class _PlacedVerticalChips {
  const _PlacedVerticalChips(this.rows, this.chips);

  final int rows;
  final List<LayoutRegion> chips;
}

_PlacedVerticalChips _verticalChips(
  _StripBox filmstrip,
  ChipLawResult law,
  bool touch,
) {
  final usableHeight = filmstrip.height - 2 * law.padding;
  final rowGap = _mainAxisGap(law.chipHeight, law.gap, touch);
  final rows = math.max(
    0,
    ((usableHeight + rowGap) / (law.chipHeight + rowGap)).floor(),
  );
  final contentWidth =
      law.columns * law.chipWidth + (law.columns - 1) * law.gap;
  final left = filmstrip.x + (filmstrip.width - contentWidth) / 2;
  final chips = <LayoutRegion>[];
  for (var row = 0; row < rows; row++) {
    for (var column = 0; column < law.columns; column++) {
      final y = filmstrip.y + law.padding + row * (law.chipHeight + rowGap);
      final x = left + column * (law.chipWidth + law.gap);
      final cross = _crossCell(
        column,
        law.columns,
        x,
        law.chipWidth,
        law.gap,
        filmstrip.x,
        filmstrip.width,
      );
      chips.add(
        _region(
          'chip.$row.$column',
          RegionRole.chip,
          x,
          y,
          law.chipWidth,
          law.chipHeight,
          parent: filmstrip.name,
          siblingGroup: 'chips',
          selected: row == 0 && column == 0,
          tapCell: _box(
            cross.start,
            y - rowGap / 2,
            cross.size,
            law.chipHeight + rowGap,
          ),
        ),
      );
    }
  }
  return _PlacedVerticalChips(rows, chips);
}

/// Chrome floating over the viewport (photo or letterbox), identical in column
/// mode and in the portrait bar mode: caption at the theme corner, corner
/// counter, darkroom verdict row top-right, toast top centre, width badge
/// top-left. All insets are measured from the viewport.
void _addViewportChrome(
  _Context context,
  LayoutRegion viewportRegion,
  List<LayoutRegion> regions,
) {
  final theme = context.theme;
  final spacing = context.spacing;
  final type = context.type;
  final chromeScale = context.chromeScale;
  final viewport = viewportRegion.rect;
  final viewportRight = viewport.x + viewport.width;
  final viewportBottom = viewport.y + viewport.height;
  final inset = spacing.chromeInset;
  final halfWidth = (viewport.width - 3 * inset) / 2;
  // Bottom row: the corner takes the width of its longest string, the caption
  // the rest. When both longest strings do not fit side by side, the corner
  // moves above the caption and each gets the full row. Only when a string
  // does not fit even the full row does every font of the row shrink, by one
  // factor, so the hierarchy caption > counter holds.
  double neededWidth(List<(String, TypeRole?)> lines) => lines
      .where((line) => line.$2 != null)
      .map((line) => _textWidth(_sampleText[line.$1]!, type.of(line.$2!)))
      .fold(0.0, math.max);
  final corner = theme.corner;
  final cornerProgress = corner?.progress;
  final cornerNeeded = neededWidth([
    if (corner != null) (corner.text, corner.typeRole),
    if (cornerProgress != null) (cornerProgress.name, cornerProgress.typeRole),
  ]);
  final captionNeeded = neededWidth([
    for (final line in theme.caption.lines) (line.name, line.typeRole),
  ]);
  final fullRowWidth = viewport.width - 2 * inset;
  final sideBySide =
      corner == null || captionNeeded + cornerNeeded <= fullRowWidth - inset;
  final rowFactor = sideBySide
      ? 1.0
      : math.min(1.0, fullRowWidth / math.max(captionNeeded, cornerNeeded));
  final rowType = TypeScale(
    title: type.title * rowFactor,
    detail: type.detail * rowFactor,
    meta: type.meta * rowFactor,
  );
  final cornerWidth = cornerNeeded * rowFactor;
  final captionWidth = corner != null && sideBySide
      ? fullRowWidth - inset - cornerWidth
      : fullRowWidth;
  final captionAlign = theme.caption.corner == CaptionCorner.bottomRight
      ? TextAlignment.right
      : TextAlignment.left;
  final caption = _TextBlock(
    theme.caption.lines,
    context,
    rowType,
    captionWidth,
    captionAlign,
    spacing.space1,
  );
  final captionX = captionAlign == TextAlignment.right
      ? viewportRight - inset - caption.width
      : viewport.x + inset;
  final captionY = viewportBottom - inset - caption.height;
  regions.add(
    _region(
      'caption',
      RegionRole.caption,
      captionX,
      captionY,
      caption.width,
      caption.height,
      parent: 'viewport',
      floating: true,
      hierarchyRank: 2,
      fontSize: caption.fontSize,
      textAlign: captionAlign,
      lines: caption.linesAt(captionX, captionY),
    ),
  );

  if (corner != null) {
    var bottomEdge = sideBySide
        ? viewportBottom - inset
        : captionY - spacing.space1;
    if (corner.buttons.isNotEmpty) {
      final row = _buttonRow(
        'corner',
        corner.buttons,
        context,
        parent: 'viewport',
        floating: true,
        role: RegionRole.overlay,
        availableWidth: halfWidth,
        place: (w, h) => (x: viewportRight - inset - w, y: bottomEdge - h),
        align: 'right',
        alignGroup: 'corner',
      );
      regions.addAll(row.all);
      bottomEdge -= row.height + spacing.space1;
    }
    final edge = bottomEdge;
    final cornerText = _textRegion(
      'cornerText',
      RegionRole.counter,
      _sampleText[corner.text]!,
      rowType.of(corner.typeRole),
      cornerWidth,
      (w, h) => (x: viewportRight - inset - w, y: edge - h),
      parent: 'viewport',
      floating: true,
      align: 'right',
      alignGroup: 'corner',
      hierarchyRank: 3,
    );
    regions.add(cornerText);
    final progressEdge =
        edge - (_lineHeight(cornerText.fontSize!) + spacing.space1);
    final progress = corner.progress;
    if (progress != null) {
      regions.add(
        _textRegion(
          'cornerProgress',
          progress.role,
          _sampleText[progress.name]!,
          rowType.of(progress.typeRole),
          cornerWidth,
          (w, h) => (x: viewportRight - inset - w, y: progressEdge - h),
          parent: 'viewport',
          floating: true,
          align: 'right',
          alignGroup: 'corner',
          hierarchyRank: 3,
        ),
      );
    }
  }

  var topRightWidth = 0.0;
  var topRightHeight = 0.0;
  final verdict = theme.verdict;
  if (verdict != null) {
    // Pointer input only: the hint names keyboard keys (lead ruling, an
    // input-kind rule, not a platform branch). Its cell holds the separator and
    // padding.
    final keyHint = context.touch ? null : theme.verdictKeyHint;
    final keyHintFont = keyHint == null ? 0.0 : type.of(keyHint.typeRole);
    final keyHintWidth = keyHint == null
        ? 0.0
        : _textWidth(_sampleText[keyHint.name]!, keyHintFont) +
              2 * spacing.space2;
    final row = _buttonRow(
      'verdict',
      verdict,
      context,
      parent: 'viewport',
      floating: true,
      role: RegionRole.overlay,
      availableWidth: halfWidth,
      trailingWidth: keyHint == null ? 0 : context.buttonGap + keyHintWidth,
      place: (w, _) => (x: viewportRight - inset - w, y: viewport.y + inset),
    );
    regions.addAll(row.all);
    if (keyHint != null) {
      // A sibling of the buttons: same top edge, same gap after the last one.
      regions.add(
        _region(
          'verdict.keyHint',
          keyHint.role,
          row.x + row.buttonsWidth + row.gap,
          row.y,
          keyHintWidth,
          context.buttonSize,
          parent: 'verdict',
          floating: true,
          fontSize: keyHintFont,
          text: _sampleText[keyHint.name],
          siblingGroup: 'verdict.buttons',
          align: 'top',
          alignGroup: 'verdict.buttons',
        ),
      );
    }
    topRightWidth = row.width;
    topRightHeight = row.height;
  }
  final badgeWidth = _widthBadgeBaseWidth * chromeScale;
  final badgeHeight = _widthBadgeBaseHeight * chromeScale;
  final fullToastWidth = _toastBaseWidth * chromeScale;
  final sideReserve = 2 * inset + math.max(badgeWidth, topRightWidth);
  // The toast sits in the top row between the badge and the verdict row when
  // its full width fits there; otherwise it moves under that row (space1 below
  // the taller of the two), where only the viewport insets bound it.
  final toastInTopRow = viewport.width - 2 * sideReserve >= fullToastWidth;
  final toastWidth = toastInTopRow
      ? fullToastWidth
      : math.min(fullToastWidth, viewport.width - 2 * inset);
  final toastY = toastInTopRow
      ? viewport.y + inset
      : viewport.y +
            inset +
            math.max(badgeHeight, topRightHeight) +
            spacing.space1;
  regions
    ..add(
      _region(
        'statusToast',
        RegionRole.overlay,
        viewport.x + (viewport.width - toastWidth) / 2,
        toastY,
        toastWidth,
        statusToastBaseHeight * chromeScale,
        parent: 'viewport',
        floating: true,
        align: 'centerX',
        transient: true,
      ),
    )
    ..add(
      _region(
        'widthBadge',
        RegionRole.overlay,
        viewport.x + inset,
        viewport.y + inset,
        badgeWidth,
        badgeHeight,
        parent: 'viewport',
        floating: true,
        transient: true,
      ),
    );
}

class _Body {
  const _Body({
    required this.regions,
    required this.strip,
    required this.controlsInline,
    required this.dragValue,
    this.sideWidth,
    this.bar,
  });

  final List<LayoutRegion> regions;
  final StripGeometry strip;
  final bool controlsInline;

  /// Column width (column mode) or strip-row height (stack mode).
  final double dragValue;
  final double? sideWidth;
  final BarGeometry? bar;
}

// --- §7 column mode (landscape) -------------------------------------------------------

/// Places the column's header group at [top] and its footer group so it ends at
/// [bottom], centred on [centreX] within [laneWidth]. Returns the free span.
({double headerBottom, double footerTop}) _placeColumnControls(
  _Context context,
  List<LayoutRegion> regions,
  String parent,
  double centreX,
  double laneWidth,
  double top,
  double bottom,
  bool rowAllowedForFooter,
) {
  final theme = context.theme;
  final spacing = context.spacing;
  final type = context.type;
  final innerWidth =
      laneWidth - 2 * _columnRowSidePadding * context.chromeScale;
  _Placer centred(double y) =>
      (w, _) => (x: centreX - w / 2, y: y);
  var cursor = top;
  for (final text in theme.columnHeader.texts) {
    final line = _textRegion(
      text.name,
      text.role,
      _sampleText[text.name]!,
      type.of(text.typeRole),
      innerWidth,
      centred(cursor),
      parent: parent,
      align: 'centerX',
    );
    regions.add(line);
    cursor += line.rect.height;
  }
  if (theme.columnHeader.buttons.isNotEmpty) {
    final row = _buttonRow(
      'columnHeader',
      theme.columnHeader.buttons,
      context,
      parent: parent,
      availableWidth: innerWidth,
      place: centred(cursor),
      align: 'centerX',
    );
    regions.addAll(row.all);
    cursor += row.height;
  }
  final footer = theme.columnFooter;
  final parts =
      <({List<LayoutRegion> regions, double height}) Function(double)>[
        for (final part in footer.order)
          if (part == FooterPart.texts
              ? footer.texts.isNotEmpty
              : footer.buttons.isNotEmpty)
            (double y) {
              if (part == FooterPart.buttons) {
                final row = _buttonRow(
                  'columnFooter',
                  footer.buttons,
                  context,
                  parent: parent,
                  availableWidth: innerWidth,
                  rowAllowed: rowAllowedForFooter,
                  place: centred(y),
                  align: 'centerX',
                );
                return (regions: row.all, height: row.height);
              }
              var lineTop = y;
              final lines = <LayoutRegion>[];
              for (final text in footer.texts) {
                final line = _textRegion(
                  text.name,
                  text.role,
                  _sampleText[text.name]!,
                  type.of(text.typeRole),
                  innerWidth,
                  centred(lineTop),
                  parent: parent,
                  align: 'centerX',
                );
                lineTop += line.rect.height;
                lines.add(line);
              }
              return (regions: lines, height: lineTop - y);
            },
      ];
  final footerHeight =
      parts.fold<double>(0, (sum, place) => sum + place(0).height) +
      math.max(0, parts.length - 1) * spacing.space2;
  var footerCursor = bottom - footerHeight;
  final footerTop = footerCursor;
  for (var index = 0; index < parts.length; index++) {
    if (index > 0) footerCursor += spacing.space2;
    final placed = parts[index](footerCursor);
    regions.addAll(placed.regions);
    footerCursor += placed.height;
  }
  return (headerBottom: cursor, footerTop: footerTop);
}

/// Column mode. Rule (b): when fewer than [minimumChipsAtRest] chips fit in the
/// column at rest, the controls leave the strip for a laid-out controls column
/// at the window edge (button + 2·space2 wide); the photo yields.
_Body _buildColumnLayout(_Context context) {
  final width = context.width;
  final height = context.height;
  final theme = context.theme;
  final spacing = context.spacing;
  final chromeScale = context.chromeScale;
  final stripWidth = context.columnWidth;
  final cap = crossAxisCap(
    context.devicePixelRatio,
    StripAxis.vertical,
    context.thumbnailSourceLongEdge,
  );
  bool rowAllowedFor(double w) => theme.columnFooter.rowOnlyAboveRest
      ? w > columnWidthRest * chromeScale
      : true;

  int inlineChipsAt(double w) {
    final span = _placeColumnControls(
      context,
      <LayoutRegion>[],
      'column',
      w / 2,
      w,
      spacing.space3,
      height - spacing.space3,
      rowAllowedFor(w),
    );
    final law = chipLaw(w, theme, chromeScale: chromeScale, crossCap: cap);
    final top = span.headerBottom + spacing.space2;
    final strip = _StripBox(
      'filmstrip',
      0,
      top,
      w,
      math.max(0, span.footerTop - spacing.space2 - top),
    );
    return _verticalChips(strip, law, context.touch).chips.length;
  }

  final controlsInline =
      inlineChipsAt(columnWidthRest * chromeScale) >= minimumChipsAtRest;
  final controlsWidth = controlsInline
      ? 0.0
      : context.buttonSize + 2 * spacing.space2;
  final sideWidth = controlsWidth + stripWidth;

  final regions = <LayoutRegion>[];
  final column = _region(
    'column',
    RegionRole.gutterChrome,
    0,
    0,
    sideWidth,
    height,
  );
  final viewport = _region(
    'viewport',
    RegionRole.viewport,
    sideWidth,
    0,
    width - sideWidth,
    height,
  );
  final fitted = _fitPhoto(viewport.rect.width, height);
  final photo = _region(
    'photo',
    RegionRole.photo,
    math.max(sideWidth, (width - fitted.width) / 2),
    (height - fitted.height) / 2,
    fitted.width,
    fitted.height,
    parent: 'viewport',
    hierarchyRank: 1,
  );
  regions.addAll([column, viewport, photo]);

  LayoutRegion filmstrip;
  if (controlsInline) {
    final span = _placeColumnControls(
      context,
      regions,
      'column',
      stripWidth / 2,
      stripWidth,
      spacing.space3,
      height - spacing.space3,
      rowAllowedFor(stripWidth),
    );
    final top = span.headerBottom + spacing.space2;
    filmstrip = _region(
      'filmstrip',
      RegionRole.strip,
      0,
      top,
      stripWidth,
      math.max(0, span.footerTop - spacing.space2 - top),
      parent: 'column',
    );
  } else {
    regions.add(
      _region(
        'controlsColumn',
        RegionRole.gutterChrome,
        0,
        0,
        controlsWidth,
        height,
        parent: 'column',
      ),
    );
    _placeColumnControls(
      context,
      regions,
      'controlsColumn',
      controlsWidth / 2,
      controlsWidth,
      spacing.space3,
      height - spacing.space3,
      false,
    );
    filmstrip = _region(
      'filmstrip',
      RegionRole.strip,
      controlsWidth,
      0,
      stripWidth,
      height,
      parent: 'column',
    );
  }
  final law = chipLaw(
    stripWidth,
    theme,
    chromeScale: chromeScale,
    crossCap: cap,
  );
  final placedChips = _verticalChips(
    _stripBoxOf(filmstrip),
    law,
    context.touch,
  );
  regions
    ..add(filmstrip)
    ..addAll(placedChips.chips);

  _addViewportChrome(context, viewport, regions);
  return _Body(
    regions: regions,
    sideWidth: sideWidth,
    controlsInline: controlsInline,
    dragValue: stripWidth,
    strip: StripGeometry(
      axis: StripAxis.vertical,
      padding: _roundTo(law.padding, 3),
      gap: _roundTo(law.gap, 3),
      columns: law.columns,
      rows: placedChips.rows,
      chipWidth: _roundTo(law.chipWidth, 3),
      chipHeight: _roundTo(law.chipHeight, 3),
      capped: law.capped,
      visibleCount: placedChips.chips.length,
    ),
  );
}

// --- §8 portrait mode: the column turned 90° into a persistent bottom bar --------------

class _ControlGroup {
  const _ControlGroup(this.regions, this.width);

  final List<LayoutRegion> regions;
  final double width;
}

/// Lays out one control group (optional label text, then buttons) as a row of
/// regions starting at [x] (ending at [x] when [rightAligned]), vertically
/// centred on [centreY].
_ControlGroup _controlGroupRow(
  String name,
  List<HeaderText> texts,
  List<String> buttons,
  _Context context,
  double x,
  double centreY,
  String parent,
  bool rightAligned,
) {
  final type = context.type;
  final buttonSize = context.buttonSize;
  final buttonGap = context.buttonGap;
  final spacing = context.spacing;
  // Each part: a text (with its measured size) or the button row.
  final parts =
      <({HeaderText? text, double width, double height, double fontSize})>[
        for (final text in texts)
          (
            text: text,
            width: _textWidth(_sampleText[text.name]!, type.of(text.typeRole)),
            height: _lineHeight(type.of(text.typeRole)),
            fontSize: type.of(text.typeRole),
          ),
        if (buttons.isNotEmpty)
          (
            text: null,
            width:
                buttons.length * buttonSize + (buttons.length - 1) * buttonGap,
            height: buttonSize,
            fontSize: 0.0,
          ),
      ];
  final width =
      parts.fold<double>(0, (sum, part) => sum + part.width) +
      math.max(0, parts.length - 1) * spacing.space2;
  final regions = <LayoutRegion>[];
  var cursor = rightAligned ? x - width : x;
  for (final part in parts) {
    final text = part.text;
    if (text != null) {
      regions.add(
        _region(
          text.name,
          text.role,
          cursor,
          centreY - part.height / 2,
          part.width,
          part.height,
          parent: parent,
          fontSize: part.fontSize,
          text: _sampleText[text.name],
          align: 'centerY',
        ),
      );
    } else {
      final left = cursor;
      final row = _buttonRow(
        name,
        buttons,
        context,
        parent: parent,
        availableWidth: double.infinity,
        place: (w, h) => (x: left, y: centreY - h / 2),
        align: 'centerY',
      );
      regions.addAll(row.all);
    }
    cursor += part.width + spacing.space2;
  }
  return _ControlGroup(regions, width);
}

class _PlacedBarChips {
  const _PlacedBarChips(this.chips, this.perRow, this.rows, this.chipWidth);

  final List<LayoutRegion> chips;
  final int perRow;
  final int rows;
  final double chipWidth;
}

_PlacedBarChips _horizontalStripChips(
  LayoutRegion filmstripRegion,
  ChipLawResult law,
  double chipHeight,
  bool touch,
) {
  final filmstrip = filmstripRegion.rect;
  final chipWidth = chipHeight * referencePhotoAspect;
  final indexGap = _mainAxisGap(chipWidth, law.gap, touch);
  final perRow = math.max(
    0,
    ((filmstrip.width - 2 * law.padding + indexGap) / (chipWidth + indexGap))
        .floor(),
  );
  final rows = law.columns; // the law's cross-axis count = rows in the bar
  final contentHeight = rows * chipHeight + (rows - 1) * law.gap;
  final top = filmstrip.y + (filmstrip.height - contentHeight) / 2;
  final chips = <LayoutRegion>[];
  for (var row = 0; row < rows; row++) {
    for (var index = 0; index < perRow; index++) {
      final x = filmstrip.x + law.padding + index * (chipWidth + indexGap);
      final y = top + row * (chipHeight + law.gap);
      final cross = _crossCell(
        row,
        rows,
        y,
        chipHeight,
        law.gap,
        filmstrip.y,
        filmstrip.height,
      );
      chips.add(
        _region(
          'chip.$row.$index',
          RegionRole.chip,
          x,
          y,
          chipWidth,
          chipHeight,
          parent: 'filmstrip',
          siblingGroup: 'chips',
          selected: row == 0 && index == 0,
          tapCell: _box(
            x - indexGap / 2,
            cross.start,
            chipWidth + indexGap,
            cross.size,
          ),
        ),
      );
    }
  }
  return _PlacedBarChips(chips, perRow, rows, chipWidth);
}

_Body _buildStackLayout(_Context context) {
  final width = context.width;
  final height = context.height;
  final theme = context.theme;
  final spacing = context.spacing;
  final buttonSize = context.buttonSize;
  final chromeScale = context.chromeScale;
  final inset = spacing.chromeInset;
  final regions = <LayoutRegion>[];
  final cap = crossAxisCap(
    context.devicePixelRatio,
    StripAxis.horizontal,
    context.thumbnailSourceLongEdge,
  );

  /// Chips that fit in a strip row of height [row] across [stripWidth] (all lines).
  int chipsAt(double row, double stripWidth) {
    final law = chipLaw(row, theme, chromeScale: chromeScale, crossCap: cap);
    final chipWidth =
        law.chipWidth *
        referencePhotoAspect; // law.chipWidth is the chip HEIGHT in the bar
    final indexGap = _mainAxisGap(chipWidth, law.gap, context.touch);
    return law.columns *
        math.max(
          0,
          ((stripWidth - 2 * law.padding + indexGap) / (chipWidth + indexGap))
              .floor(),
        );
  }

  final headerTexts = theme.columnHeader.texts;
  final headerButtons = theme.columnHeader.buttons;
  // footer mirrored: the counter sits left of the footer buttons
  final footerTexts = theme.columnFooter.texts;
  final footerButtons = theme.columnFooter.buttons;

  // Measure both groups once (positions do not matter for the width).
  final headerWidth = _controlGroupRow(
    'columnHeader',
    headerTexts,
    headerButtons,
    context,
    0,
    0,
    'bar',
    false,
  ).width;
  final footerWidth = _controlGroupRow(
    'columnFooter',
    footerTexts,
    footerButtons,
    context,
    0,
    0,
    'bar',
    true,
  ).width;

  // Controls stay inline unless fewer than minimumChipsAtRest chips fit at
  // REST (decided at rest so a drag never moves the controls between rows).
  final inlineStripWidth =
      width -
      2 * inset -
      headerWidth -
      footerWidth -
      (headerWidth > 0 ? spacing.space2 : 0) -
      (footerWidth > 0 ? spacing.space2 : 0);
  final controlsInline =
      chipsAt(context.restColumnWidth, inlineStripWidth) >= minimumChipsAtRest;
  final stripWidthAvailable = controlsInline ? inlineStripWidth : width;
  // Rule (a): at rest, the strip row lowers to the tallest height at which
  // minimumChipsAtRest capped chips fit, never below the drag floor.
  var stripRowHeight =
      context.columnWidth; // the column width, mirrored onto the vertical axis
  if (!context.columnWidthExplicit &&
      chipsAt(stripRowHeight, stripWidthAvailable) < minimumChipsAtRest) {
    var low = context.columnFloor;
    var high = stripRowHeight;
    for (var step = 0; step < 40; step++) {
      final middle = (low + high) / 2;
      if (chipsAt(middle, stripWidthAvailable) >= minimumChipsAtRest) {
        low = middle;
      } else {
        high = middle;
      }
    }
    stripRowHeight = math.max(context.columnFloor, low.floorToDouble());
  }
  final controlsRowHeight = controlsInline
      ? 0.0
      : buttonSize + 2 * spacing.space2;
  final barHeight = stripRowHeight + controlsRowHeight;
  final barTop =
      height -
      barHeight; // the caller's size already excludes the safe-area insets

  final viewport = _region(
    'viewport',
    RegionRole.viewport,
    0,
    0,
    width,
    barTop,
  );
  final fitted = _fitPhoto(width, viewport.rect.height);
  final photo = _region(
    'photo',
    RegionRole.photo,
    (width - fitted.width) / 2,
    (viewport.rect.height - fitted.height) / 2,
    fitted.width,
    fitted.height,
    parent: 'viewport',
    hierarchyRank: 1,
  );
  final bar = _region(
    'bar',
    RegionRole.gutterChrome,
    0,
    barTop,
    width,
    barHeight,
  );
  final stripRow = _region(
    'stripRow',
    RegionRole.gutterChrome,
    0,
    barTop,
    width,
    stripRowHeight,
    parent: 'bar',
  );
  regions.addAll([viewport, photo, bar, stripRow]);

  var filmstripLeft = 0.0;
  var filmstripRight = width;
  var controlsParent = 'stripRow';
  var controlsCentreY = barTop + stripRowHeight / 2;
  if (!controlsInline) {
    regions.add(
      _region(
        'controlsRow',
        RegionRole.gutterChrome,
        0,
        barTop + stripRowHeight,
        width,
        controlsRowHeight,
        parent: 'bar',
      ),
    );
    controlsParent = 'controlsRow';
    controlsCentreY = barTop + stripRowHeight + controlsRowHeight / 2;
  } else {
    filmstripLeft =
        inset + headerWidth + (headerWidth > 0 ? spacing.space2 : 0);
    filmstripRight =
        width - inset - footerWidth - (footerWidth > 0 ? spacing.space2 : 0);
  }
  if (headerWidth > 0) {
    regions.addAll(
      _controlGroupRow(
        'columnHeader',
        headerTexts,
        headerButtons,
        context,
        inset,
        controlsCentreY,
        controlsParent,
        false,
      ).regions,
    );
  }
  if (footerWidth > 0) {
    regions.addAll(
      _controlGroupRow(
        'columnFooter',
        footerTexts,
        footerButtons,
        context,
        width - inset,
        controlsCentreY,
        controlsParent,
        true,
      ).regions,
    );
  }

  final filmstrip = _region(
    'filmstrip',
    RegionRole.strip,
    filmstripLeft,
    barTop,
    filmstripRight - filmstripLeft,
    stripRowHeight,
    parent: 'stripRow',
  );
  final law = chipLaw(
    stripRowHeight,
    theme,
    chromeScale: chromeScale,
    crossCap: cap,
  );
  final chipHeight = law.chipWidth; // cross-axis size of the turned law
  final placed = _horizontalStripChips(
    filmstrip,
    law,
    chipHeight,
    context.touch,
  );
  regions
    ..add(filmstrip)
    ..addAll(placed.chips);

  _addViewportChrome(context, viewport, regions);
  return _Body(
    regions: regions,
    controlsInline: controlsInline,
    dragValue: stripRowHeight,
    bar: BarGeometry(
      height: barHeight,
      stripRowHeight: stripRowHeight,
      controlsRowHeight: controlsRowHeight,
      controlsInline: controlsInline,
    ),
    strip: StripGeometry(
      axis: StripAxis.horizontal,
      padding: _roundTo(law.padding, 3),
      gap: _roundTo(law.gap, 3),
      columns: placed.perRow,
      rows: placed.rows,
      capped: law.capped,
      chipWidth: _roundTo(placed.chipWidth, 3),
      chipHeight: _roundTo(chipHeight, 3),
      visibleCount: placed.chips.length,
    ),
  );
}

// --- public entry -----------------------------------------------------------------------

/// Computes every region rectangle for one theme, window size and input kind.
///
/// The caller passes the window size minus the safe-area insets, so the module
/// subtracts no inset itself. Throws [ArgumentError] on a non-positive size,
/// device pixel ratio or thumbnail source size: the caller parses at the
/// boundary, inner code trusts the result.
///
/// [columnWidth] is the dragged strip size: the column width (column mode) or
/// the strip-row height (stack mode); null = rest. The drag range is
/// 40–200 × chrome scale, and its floor rises to the touch target on touch
/// input. [thumbnailSourceLongEdge] is the sidebar thumbnail source long edge
/// in physical px (`kSidebarThumbnailLongEdge`).
AdaptiveLayout computeLayout(
  ThemeGeometryParameters theme, {
  required double logicalWidth,
  required double logicalHeight,
  required double devicePixelRatio,
  required InputKind inputKind,
  required int thumbnailSourceLongEdge,
  double? columnWidth,
}) {
  if (!(logicalWidth > 0 && logicalHeight > 0 && devicePixelRatio > 0)) {
    throw ArgumentError(
      'computeLayout: expected positive width/height/devicePixelRatio, '
      'got $logicalWidth, $logicalHeight, $devicePixelRatio',
    );
  }
  if (thumbnailSourceLongEdge <= 0) {
    throw ArgumentError(
      'computeLayout: expected a positive thumbnailSourceLongEdge, '
      'got $thumbnailSourceLongEdge',
    );
  }
  final sizeClass = sizeClassFor(logicalWidth, logicalHeight, inputKind);
  final scale = sizeClass.chromeScale;
  final tokens = _tokensFor(theme, scale, inputKind);
  // §6: range 40s-200s, rest 90s; on touch the floor is max(48, 40s, button size).
  final columnFloor = math.max(
    columnWidthMinimum * scale,
    inputKind == InputKind.touch
        ? math.max(touchTarget, tokens.buttonSize)
        : 0.0,
  );
  final columnCeiling = columnWidthMaximum * scale;
  double clampColumn(double value) =>
      _roundHalfUp(_clamp(value, columnFloor, columnCeiling));
  final context = _Context(
    width: logicalWidth,
    height: logicalHeight,
    theme: theme,
    inputKind: inputKind,
    devicePixelRatio: devicePixelRatio,
    thumbnailSourceLongEdge: thumbnailSourceLongEdge,
    chromeScale: scale,
    columnFloor: columnFloor,
    restColumnWidth: clampColumn(columnWidthRest * scale),
    columnWidthExplicit: columnWidth != null,
    columnWidth: clampColumn(columnWidth ?? columnWidthRest * scale),
    tokens: tokens,
  );
  final body = sizeClass.mode == LayoutMode.column
      ? _buildColumnLayout(context)
      : _buildStackLayout(context);
  return AdaptiveLayout(
    sizeClass: sizeClass,
    devicePixelRatio: devicePixelRatio,
    windowWidth: logicalWidth,
    windowHeight: logicalHeight,
    columnWidth: body.dragValue,
    dragMinimum: columnFloor,
    dragMaximum: columnCeiling,
    sideWidth: body.sideWidth,
    controlsInline: body.controlsInline,
    bar: body.bar,
    spacing: tokens.spacing,
    type: tokens.type,
    buttonSize: tokens.buttonSize,
    strip: body.strip,
    regions: body.regions,
  );
}

/// The single shared geometry module of the adaptive layout: a line-for-line
/// port of `adaptive-geometry.js` (spec-scaling.md §2–§8).
///
/// Pure Dart: `dart:math` only, so a plain `dart run` script can compare it
/// with the JavaScript module. It holds no theme names: each theme passes its
/// own [ThemeGeometryParameters]. Coordinates are logical px, origin top-left.
library;

import 'dart:math' as math;

// --- constants (§3, §6, §9) --------------------------------------------------

/// Drag range of the column (user ruling: 40–200, rest 90). Never scaled.
const double columnWidthMinimum = 40.0;
const double columnWidthRest = 90.0;
const double columnWidthMaximum = 200.0;

/// Minimum touch target on touch input; also the touch column floor (D7).
const double touchTarget = 48.0;

/// Smallest window the column layout is specified for (§9).
const ({double width, double height}) minimumWindow = (
  width: 480.0,
  height: 420.0,
);

/// The photo the layout is designed around (frozen spec rule 1: 3:2).
const double referencePhotoAspect = 3 / 2;

/// Logical short edge of the frozen 1440x900 contract window.
const double referenceShortEdge = 900.0;

/// Chrome never shrinks below today's sizes and grows at most 25 %.
const double minimumChromeScale = 1.0;
const double maximumChromeScale = 1.25;

const double _lineHeightFactor = 1.3;

/// Text width estimate: average glyph advance as a fraction of font size.
const double _averageGlyphWidthFactor = 0.55;

/// Smallest side padding a button row may leave inside the column.
const double _columnRowSidePadding = 4.0;

/// Base spacing scale (logical px at chrome scale 1.0).
const List<double> _spacingBase = [4, 8, 12, 16, 20, 24];
const double _toastBaseWidth = 320.0;
const double _toastBaseHeight = 32.0;
const double _widthBadgeBaseWidth = 64.0;
const double _widthBadgeBaseHeight = 22.0;
const double _captionRuleBaseWidth = 44.0;

/// Sample strings the layout reserves space for (estimates only; widgets size
/// real text by real layout).
const Map<String, String> _sampleText = {
  'fileName': 'DSC_4471.NEF',
  'camera': 'NIKON Z 8',
  'exposure': '85 mm · ƒ/5.6 · 1/500 · ISO 200',
  'counter': '24 / 318',
  'markedCounter': '★ 12 · ✕ 3',
  'folderCap': 'FOLDER',
};

// --- public types ---------------------------------------------------------------

enum InputKind { pointer, touch }

/// width >= height -> column; otherwise stack (D1).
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

enum TextAlignment { left, right, centre }

enum StripAxis { vertical, horizontal }

enum CaptionCorner { bottomLeft, bottomRight }

enum FooterPart { texts, buttons }

enum StackBand { wallLabel, centredLabel, pictureRow }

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
  });

  /// Stable id, e.g. `viewport`, `photo`, `column`, `filmstrip`,
  /// `columnHeader.openFolder`, `caption`, `cornerText`, `verdict.star`,
  /// `statusToast`, `widthBadge`, `band`, `label`, `stackActions.menu`,
  /// `pictureRow`, `summonedStrip`.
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
    required this.visibleCount,
    required this.summoned,
  });

  final StripAxis axis;
  final int columns;
  final int rows;
  final double chipWidth;
  final double chipHeight;
  final double padding;
  final double gap;
  final int visibleCount;
  final bool summoned;
}

class ChipLawResult {
  const ChipLawResult({
    required this.width,
    required this.columns,
    required this.chipWidth,
    required this.chipHeight,
  });

  final double width;
  final int columns;
  final double chipWidth;
  final double chipHeight;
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

/// One caption or label line. A null [typeRole] draws the thin rule.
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
  });

  final String text;
  final TypeRole typeRole;
  final List<String> buttons;
}

/// The only per-theme data (spec §6 table). Every formula is shared.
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
    required this.stackBand,
    required this.summonedTopStrip,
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
  final StackBand stackBand;
  final bool summonedTopStrip;
}

class AdaptiveLayout {
  AdaptiveLayout({
    required this.sizeClass,
    required this.devicePixelRatio,
    required this.windowWidth,
    required this.windowHeight,
    required this.columnWidth,
    required this.spacing,
    required this.type,
    required this.buttonSize,
    required this.strip,
    required this.regions,
    required this.summonedRegions,
  }) : _byName = {
         for (final region in [...regions, ...summonedRegions])
           region.name: region,
       };

  final SizeClass sizeClass;
  final double devicePixelRatio;
  final double windowWidth;
  final double windowHeight;

  /// Null in stack mode.
  final double? columnWidth;
  final Spacing spacing;
  final TypeScale type;
  final double buttonSize;
  final StripGeometry? strip;
  final List<LayoutRegion> regions;

  /// Shown only after a centre tap (stack mode, themes with a summoned strip).
  final List<LayoutRegion> summonedRegions;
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

LayoutRect _box(double x, double y, double width, double height) =>
    LayoutRect(_roundTo(x, 3), _roundTo(y, 3), _roundTo(width, 3), _roundTo(height, 3));

double _textWidth(String text, double fontSize) =>
    text.length * fontSize * _averageGlyphWidthFactor;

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
);

// --- §4 size class ---------------------------------------------------------------

SizeClass _sizeClassFor(double width, double height, InputKind input) {
  final shortEdge = math.min(width, height);
  return SizeClass(
    mode: width >= height ? LayoutMode.column : LayoutMode.stack,
    aspect: _roundTo(width / height, 4),
    shortEdge: shortEdge,
    chromeScale: _roundTo(
      _clamp(shortEdge / referenceShortEdge, minimumChromeScale, maximumChromeScale),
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

/// The one chip rule. Above the rest width chips fill the strip; below it they
/// shrink linearly from the rest chip to [ThemeGeometryParameters.floorChipWidth].
ChipLawResult chipLaw(double stripWidth, ThemeGeometryParameters theme) {
  final width = _clamp(stripWidth, columnWidthMinimum, columnWidthMaximum);
  final columns = width >= theme.twoColumnWidth ? 2 : 1;
  double chipWidth;
  if (width >= columnWidthRest) {
    chipWidth =
        (width - 2 * theme.stripPadding - theme.stripGap * (columns - 1)) /
        columns;
  } else {
    final restChipWidth = columnWidthRest - 2 * theme.stripPadding;
    final progress =
        (width - columnWidthMinimum) / (columnWidthRest - columnWidthMinimum);
    chipWidth =
        theme.floorChipWidth + progress * (restChipWidth - theme.floorChipWidth);
  }
  return ChipLawResult(
    width: width,
    columns: columns,
    chipWidth: chipWidth,
    chipHeight: chipWidth / referencePhotoAspect,
  );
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
    required this.chromeScale,
    required this.columnWidth,
    required this.tokens,
  });

  final double width;
  final double height;
  final ThemeGeometryParameters theme;
  final double chromeScale;
  final double columnWidth;
  final _Tokens tokens;

  Spacing get spacing => tokens.spacing;
  TypeScale get type => tokens.type;
  double get buttonSize => tokens.buttonSize;
  double get buttonGap => tokens.buttonGap;
}

class _ButtonRow {
  const _ButtonRow(this.all, this.width, this.height);

  final List<LayoutRegion> all;
  final double width;
  final double height;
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
  int? hierarchyRank,
}) {
  final buttonSize = context.buttonSize;
  final effectiveGap = gap ?? context.buttonGap;
  final rowWidth =
      actions.length * buttonSize + (actions.length - 1) * effectiveGap;
  final asRow = rowAllowed && rowWidth <= availableWidth;
  final width = asRow ? rowWidth : buttonSize;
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
    hierarchyRank: hierarchyRank,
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
  return _ButtonRow([container, ...buttons], width, height);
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

/// A text block (caption / label): lines laid top-down, aligned left, right or
/// centre inside the block.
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
          _roundHalfUp(_captionRuleBaseWidth * context.chromeScale),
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
      final fontSize = context.type.of(typeRole);
      largestFont = math.max(largestFont, fontSize);
      final text = _sampleText[line.name]!;
      final width = math.min(_textWidth(text, fontSize), maximumWidth);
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
      blockWidth = math.max(blockWidth, width);
    }
    return _TextBlock._(blockWidth, cursor, largestFont, built, horizontalAlign);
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
            TextAlignment.centre => x + (width - line.width) / 2,
            TextAlignment.left => x,
          },
          y + line.relativeY,
          line.width,
          line.height,
        ),
      ),
  ];
}

LayoutRegion _textRegion(
  String name,
  RegionRole role,
  String text,
  double fontSize,
  double maximumWidth,
  _Placer place, {
  required String parent,
  bool floating = false,
  String? align,
  String? alignGroup,
  int? hierarchyRank,
}) {
  final width = math.min(_textWidth(text, fontSize), maximumWidth);
  final height = _lineHeight(fontSize);
  final origin = place(width, height);
  return _region(
    name,
    role,
    origin.x,
    origin.y,
    width,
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

class _PlacedChips {
  const _PlacedChips(this.rows, this.chips, [this.chipWidth = 0]);

  final int rows;
  final List<LayoutRegion> chips;
  final double chipWidth;
}

_PlacedChips _verticalChips(
  LayoutRegion filmstrip,
  ChipLawResult law,
  ThemeGeometryParameters theme,
) {
  final strip = filmstrip.rect;
  final usableHeight = strip.height - 2 * theme.stripPadding;
  final rows = math.max(
    0,
    ((usableHeight + theme.stripGap) / (law.chipHeight + theme.stripGap))
        .floor(),
  );
  final contentWidth =
      law.columns * law.chipWidth + (law.columns - 1) * theme.stripGap;
  final left = strip.x + (strip.width - contentWidth) / 2;
  final chips = <LayoutRegion>[];
  for (var row = 0; row < rows; row++) {
    for (var column = 0; column < law.columns; column++) {
      chips.add(
        _region(
          'chip.$row.$column',
          RegionRole.chip,
          left + column * (law.chipWidth + theme.stripGap),
          strip.y + theme.stripPadding + row * (law.chipHeight + theme.stripGap),
          law.chipWidth,
          law.chipHeight,
          parent: filmstrip.name,
          siblingGroup: 'chips',
          floating: filmstrip.floating,
          selected: row == 0 && column == 0,
        ),
      );
    }
  }
  return _PlacedChips(rows, chips);
}

_PlacedChips _horizontalChips(
  LayoutRegion strip,
  double chipHeight,
  double gap,
  double padding,
  String prefix,
) {
  final bounds = strip.rect;
  final chipWidth = chipHeight * referencePhotoAspect;
  final count = math.max(
    0,
    ((bounds.width - 2 * padding + gap) / (chipWidth + gap)).floor(),
  );
  final chips = <LayoutRegion>[
    for (var index = 0; index < count; index++)
      _region(
        '$prefix$index',
        RegionRole.chip,
        bounds.x + padding + index * (chipWidth + gap),
        bounds.y + (bounds.height - chipHeight) / 2,
        chipWidth,
        chipHeight,
        parent: strip.name,
        siblingGroup: '${prefix}chips',
        floating: strip.floating,
        selected: index == 0,
      ),
  ];
  return _PlacedChips(1, chips, chipWidth);
}

// --- §7 column mode (landscape) -------------------------------------------------------

class _Body {
  const _Body(this.regions, this.summonedRegions, this.strip);

  final List<LayoutRegion> regions;
  final List<LayoutRegion> summonedRegions;
  final StripGeometry? strip;
}

_Body _buildColumnLayout(_Context context) {
  final width = context.width;
  final height = context.height;
  final theme = context.theme;
  final spacing = context.spacing;
  final type = context.type;
  final chromeScale = context.chromeScale;
  final columnWidth = context.columnWidth;
  final regions = <LayoutRegion>[];
  final column = _region(
    'column',
    RegionRole.gutterChrome,
    0,
    0,
    columnWidth,
    height,
  );
  final viewport = _region(
    'viewport',
    RegionRole.viewport,
    columnWidth,
    0,
    width - columnWidth,
    height,
  );
  final fitted = _fitPhoto(viewport.rect.width, height);
  final photo = _region(
    'photo',
    RegionRole.photo,
    math.max(columnWidth, (width - fitted.width) / 2),
    (height - fitted.height) / 2,
    fitted.width,
    fitted.height,
    parent: 'viewport',
    hierarchyRank: 1,
  );
  regions.addAll([column, viewport, photo]);

  final centreX = columnWidth / 2;
  final innerWidth = columnWidth - 2 * _columnRowSidePadding;
  _Placer centred(double top) =>
      (w, _) => (x: centreX - w / 2, y: top);

  // header, from the top
  var cursor = spacing.space3;
  for (final text in theme.columnHeader.texts) {
    final line = _textRegion(
      text.name,
      text.role,
      _sampleText[text.name]!,
      type.of(text.typeRole),
      innerWidth,
      centred(cursor),
      parent: 'column',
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
      parent: 'column',
      availableWidth: innerWidth,
      place: centred(cursor),
      align: 'centerX',
    );
    regions.addAll(row.all);
    cursor += row.height;
  }
  final filmstripTop = cursor + spacing.space2;

  // footer: measure every part, then place from the bottom up
  final footer = theme.columnFooter;
  final rowAllowed = footer.rowOnlyAboveRest
      ? columnWidth > columnWidthRest
      : true;
  final parts = <({List<LayoutRegion> regions, double height}) Function(double)>[
    for (final part in footer.order)
      if (part == FooterPart.texts
          ? footer.texts.isNotEmpty
          : footer.buttons.isNotEmpty)
        (double top) {
          if (part == FooterPart.buttons) {
            final row = _buttonRow(
              'columnFooter',
              footer.buttons,
              context,
              parent: 'column',
              availableWidth: innerWidth,
              rowAllowed: rowAllowed,
              place: centred(top),
              align: 'centerX',
            );
            return (regions: row.all, height: row.height);
          }
          var lineTop = top;
          final lines = <LayoutRegion>[];
          for (final text in footer.texts) {
            final line = _textRegion(
              text.name,
              text.role,
              _sampleText[text.name]!,
              type.of(text.typeRole),
              innerWidth,
              centred(lineTop),
              parent: 'column',
              align: 'centerX',
            );
            lineTop += line.rect.height;
            lines.add(line);
          }
          return (regions: lines, height: lineTop - top);
        },
  ];
  final footerHeight =
      parts.fold<double>(0, (sum, place) => sum + place(0).height) +
      math.max(0, parts.length - 1) * spacing.space2;
  var footerCursor = height - spacing.space3 - footerHeight;
  final filmstripBottom = footerCursor - spacing.space2;
  for (var index = 0; index < parts.length; index++) {
    if (index > 0) footerCursor += spacing.space2;
    final placed = parts[index](footerCursor);
    regions.addAll(placed.regions);
    footerCursor += placed.height;
  }

  final filmstrip = _region(
    'filmstrip',
    RegionRole.strip,
    0,
    filmstripTop,
    columnWidth,
    math.max(0, filmstripBottom - filmstripTop),
    parent: 'column',
  );
  final law = chipLaw(columnWidth, theme);
  final placedChips = _verticalChips(filmstrip, law, theme);
  regions
    ..add(filmstrip)
    ..addAll(placedChips.chips);

  // chrome floating over the viewport (photo or letterbox)
  final inset = spacing.chromeInset;
  final halfWidth = (viewport.rect.width - 3 * inset) / 2;
  final captionAlign = theme.caption.corner == CaptionCorner.bottomRight
      ? TextAlignment.right
      : TextAlignment.left;
  final caption = _TextBlock(
    theme.caption.lines,
    context,
    halfWidth,
    captionAlign,
    spacing.space1,
  );
  final captionX = captionAlign == TextAlignment.right
      ? width - inset - caption.width
      : viewport.rect.x + inset;
  final captionY = height - inset - caption.height;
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

  final corner = theme.corner;
  if (corner != null) {
    var bottomEdge = height - inset;
    if (corner.buttons.isNotEmpty) {
      final row = _buttonRow(
        'corner',
        corner.buttons,
        context,
        parent: 'viewport',
        floating: true,
        role: RegionRole.overlay,
        availableWidth: halfWidth,
        place: (w, h) => (x: width - inset - w, y: bottomEdge - h),
        align: 'right',
        alignGroup: 'corner',
      );
      regions.addAll(row.all);
      bottomEdge -= row.height + spacing.space1;
    }
    final edge = bottomEdge;
    regions.add(
      _textRegion(
        'cornerText',
        RegionRole.counter,
        _sampleText[corner.text]!,
        type.of(corner.typeRole),
        halfWidth,
        (w, h) => (x: width - inset - w, y: edge - h),
        parent: 'viewport',
        floating: true,
        align: 'right',
        alignGroup: 'corner',
        hierarchyRank: 3,
      ),
    );
  }

  // top-right verdict row (darkroom), top-left width badge, top-centre toast
  var topRightWidth = 0.0;
  final verdict = theme.verdict;
  if (verdict != null) {
    final row = _buttonRow(
      'verdict',
      verdict,
      context,
      parent: 'viewport',
      floating: true,
      role: RegionRole.overlay,
      availableWidth: halfWidth,
      place: (w, _) => (x: width - inset - w, y: inset),
    );
    regions.addAll(row.all);
    topRightWidth = row.width;
  }
  final badgeWidth = _widthBadgeBaseWidth * chromeScale;
  final sideReserve = 2 * inset + math.max(badgeWidth, topRightWidth);
  final toastWidth = math.min(
    _toastBaseWidth * chromeScale,
    viewport.rect.width - 2 * sideReserve,
  );
  regions
    ..add(
      _region(
        'statusToast',
        RegionRole.overlay,
        viewport.rect.x + (viewport.rect.width - toastWidth) / 2,
        inset,
        toastWidth,
        _toastBaseHeight * chromeScale,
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
        viewport.rect.x + inset,
        inset,
        badgeWidth,
        _widthBadgeBaseHeight * chromeScale,
        parent: 'viewport',
        floating: true,
        transient: true,
      ),
    );

  return _Body(
    regions,
    const [],
    StripGeometry(
      axis: StripAxis.vertical,
      columns: law.columns,
      rows: placedChips.rows,
      chipWidth: _roundTo(law.chipWidth, 3),
      chipHeight: _roundTo(law.chipHeight, 3),
      padding: theme.stripPadding,
      gap: theme.stripGap,
      visibleCount: placedChips.chips.length,
      summoned: false,
    ),
  );
}

// --- §8 stack mode (portrait) ---------------------------------------------------------

_Body _buildStackLayout(_Context context) {
  final width = context.width;
  final height = context.height;
  final theme = context.theme;
  final spacing = context.spacing;
  final buttonSize = context.buttonSize;
  final chromeScale = context.chromeScale;
  final inset = spacing.chromeInset;
  final regions = <LayoutRegion>[];
  final bandRegions = <LayoutRegion>[];
  const stackActions = ['star', 'trash', 'menu'];
  double bandHeight;
  StripGeometry? strip;

  if (theme.stackBand == StackBand.wallLabel ||
      theme.stackBand == StackBand.centredLabel) {
    final centredBand = theme.stackBand == StackBand.centredLabel;
    const fileName = CaptionLine('fileName', TypeRole.title);
    const counter = CaptionLine('counter', TypeRole.meta);
    const exposure = CaptionLine('exposure', TypeRole.detail);
    final lines = centredBand
        ? const [fileName, exposure, counter]
        : const [fileName, counter, exposure];
    final padding = centredBand ? spacing.space3 : inset;
    final label = _TextBlock(
      lines,
      context,
      width - 2 * inset,
      centredBand ? TextAlignment.centre : TextAlignment.left,
      spacing.space1,
    );
    bandHeight = padding + label.height + spacing.space2 + buttonSize + padding;
    final bandTop = height - bandHeight;
    final labelX = centredBand ? (width - label.width) / 2 : inset;
    final labelY = bandTop + padding;
    bandRegions.add(
      _region(
        'label',
        RegionRole.caption,
        labelX,
        labelY,
        label.width,
        label.height,
        parent: 'band',
        hierarchyRank: 1,
        fontSize: label.fontSize,
        textAlign: centredBand ? TextAlignment.centre : TextAlignment.left,
        lines: label.linesAt(labelX, labelY),
        align: centredBand ? 'centerX' : 'left',
        alignGroup: centredBand ? null : 'bandLeft',
      ),
    );
    final row = _buttonRow(
      'stackActions',
      stackActions,
      context,
      parent: 'band',
      gap: spacing.space2,
      availableWidth: width - 2 * inset,
      place: (w, _) => (
        x: centredBand ? (width - w) / 2 : inset,
        y: labelY + label.height + spacing.space2,
      ),
      hierarchyRank: 2,
      align: centredBand ? 'centerX' : 'left',
      alignGroup: centredBand ? null : 'bandLeft',
    );
    bandRegions.addAll(row.all);
  } else {
    // pictureRow: the persistent darkroom strip band
    final padding = spacing.space3;
    final chipHeight = chipLaw(columnWidthRest, theme).chipHeight * chromeScale;
    bandHeight = padding + buttonSize + spacing.space2 + chipHeight + padding;
    final bandTop = height - bandHeight;
    final start = _buttonRow(
      'stackActions',
      const ['star', 'trash'],
      context,
      parent: 'band',
      availableWidth: width / 2 - padding,
      place: (_, _) => (x: padding, y: bandTop + padding),
    );
    final end = _buttonRow(
      'stackActionsEnd',
      const ['menu'],
      context,
      parent: 'band',
      availableWidth: width / 2 - padding,
      place: (w, _) => (x: width - padding - w, y: bandTop + padding),
    );
    final pictureRow = _region(
      'pictureRow',
      RegionRole.strip,
      0,
      bandTop + padding + buttonSize + spacing.space2,
      width,
      chipHeight,
      parent: 'band',
    );
    final placed = _horizontalChips(
      pictureRow,
      chipHeight,
      theme.stripGap,
      padding,
      'chip.',
    );
    bandRegions
      ..addAll(start.all)
      ..addAll(end.all)
      ..add(pictureRow)
      ..addAll(placed.chips);
    strip = StripGeometry(
      axis: StripAxis.horizontal,
      columns: placed.chips.length,
      rows: 1,
      chipWidth: _roundTo(placed.chipWidth, 3),
      chipHeight: _roundTo(chipHeight, 3),
      padding: padding,
      gap: theme.stripGap,
      visibleCount: placed.chips.length,
      summoned: false,
    );
  }

  final viewport = _region(
    'viewport',
    RegionRole.viewport,
    0,
    0,
    width,
    height - bandHeight,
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
  final band = _region(
    'band',
    RegionRole.gutterChrome,
    0,
    height - bandHeight,
    width,
    bandHeight,
  );
  regions
    ..addAll([viewport, photo, band])
    ..addAll(bandRegions);

  if (theme.stackBand == StackBand.pictureRow) {
    final caption = _TextBlock(
      theme.caption.lines,
      context,
      width - 2 * inset,
      TextAlignment.left,
      spacing.space1,
    );
    final captionY = viewport.rect.height - inset - caption.height;
    regions.add(
      _region(
        'caption',
        RegionRole.caption,
        inset,
        captionY,
        caption.width,
        caption.height,
        parent: 'viewport',
        floating: true,
        hierarchyRank: 2,
        fontSize: caption.fontSize,
        textAlign: TextAlignment.left,
        lines: caption.linesAt(inset, captionY),
      ),
    );
  }
  // The toast keeps clear of the summoned top strip: bottom of the viewport
  // when the theme summons a top strip, top otherwise.
  final toastWidth = math.min(
    _toastBaseWidth * chromeScale,
    viewport.rect.width - 2 * inset,
  );
  final toastHeight = _toastBaseHeight * chromeScale;
  final toastY = theme.summonedTopStrip
      ? viewport.rect.height - inset - toastHeight
      : inset;
  regions.add(
    _region(
      'statusToast',
      RegionRole.overlay,
      (width - toastWidth) / 2,
      toastY,
      toastWidth,
      toastHeight,
      parent: 'viewport',
      floating: true,
      align: 'centerX',
      transient: true,
    ),
  );

  final summonedRegions = <LayoutRegion>[];
  if (theme.summonedTopStrip) {
    final chipHeight = chipLaw(columnWidthRest, theme).chipHeight * chromeScale;
    final summoned = _region(
      'summonedStrip',
      RegionRole.strip,
      0,
      0,
      width,
      chipHeight + 2 * spacing.space3,
      parent: 'viewport',
      floating: true,
      transient: true,
    );
    final placed = _horizontalChips(
      summoned,
      chipHeight,
      theme.stripGap,
      spacing.space3,
      'summonedChip.',
    );
    summonedRegions
      ..add(summoned)
      ..addAll(placed.chips);
    strip = StripGeometry(
      axis: StripAxis.horizontal,
      columns: placed.chips.length,
      rows: 1,
      chipWidth: _roundTo(placed.chipWidth, 3),
      chipHeight: _roundTo(chipHeight, 3),
      padding: spacing.space3,
      gap: theme.stripGap,
      visibleCount: placed.chips.length,
      summoned: true,
    );
  }
  return _Body(regions, summonedRegions, strip);
}

// --- public entry -----------------------------------------------------------------------

/// Computes every region rectangle for one theme, window size and input kind.
///
/// Throws [ArgumentError] on a non-positive size or device pixel ratio: the
/// caller parses at the boundary, inner code trusts the result.
/// [columnWidth] is the dragged column width (column mode only); the rest width
/// is used when null. On touch input the drag floor rises to the button size.
AdaptiveLayout computeLayout(
  ThemeGeometryParameters theme, {
  required double logicalWidth,
  required double logicalHeight,
  required double devicePixelRatio,
  required InputKind inputKind,
  double? columnWidth,
}) {
  if (!(logicalWidth > 0 && logicalHeight > 0 && devicePixelRatio > 0)) {
    throw ArgumentError(
      'computeLayout: expected positive width/height/devicePixelRatio, '
      'got $logicalWidth, $logicalHeight, $devicePixelRatio',
    );
  }
  final sizeClass = _sizeClassFor(logicalWidth, logicalHeight, inputKind);
  final tokens = _tokensFor(theme, sizeClass.chromeScale, inputKind);
  final context = _Context(
    width: logicalWidth,
    height: logicalHeight,
    theme: theme,
    chromeScale: sizeClass.chromeScale,
    // §6: on touch the drag floor rises to the button size so a 48 px target fits the column.
    columnWidth: _roundHalfUp(
      _clamp(
        columnWidth ?? columnWidthRest,
        math.max(columnWidthMinimum, tokens.buttonSize),
        columnWidthMaximum,
      ),
    ),
    tokens: tokens,
  );
  final column = sizeClass.mode == LayoutMode.column;
  final body = column ? _buildColumnLayout(context) : _buildStackLayout(context);
  return AdaptiveLayout(
    sizeClass: sizeClass,
    devicePixelRatio: devicePixelRatio,
    windowWidth: logicalWidth,
    windowHeight: logicalHeight,
    columnWidth: column ? context.columnWidth : null,
    spacing: tokens.spacing,
    type: tokens.type,
    buttonSize: tokens.buttonSize,
    strip: body.strip,
    regions: body.regions,
    summonedRegions: body.summonedRegions,
  );
}

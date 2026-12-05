import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../common/adaptive_geometry.dart';
import '../common/anchored_scroll.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_thumbnail.dart';
import '../common/visible_range_reporter.dart';
import '../main_surface.dart';
import 'darkroom_geometry.dart';
import 'darkroom_palette.dart';

/// The `darkroom` column's backdrop and resize handle (round 2 T13).
///
/// Per the mockup thesis (NOTES.md): "the column carries pictures and nothing
/// else — no filename, no counter, no labels, no readouts." Its content (rail
/// buttons and the picture grid) is drawn by the surface from the layout's
/// regions; this widget only paints the surface behind them and owns the drag
/// edge.
class DarkroomColumn extends StatelessWidget {
  const DarkroomColumn({
    super.key,
    required this.layout,
    required this.onWidthDelta,
  });

  final AdaptiveLayout layout;
  final ValueChanged<double> onWidthDelta;

  @override
  Widget build(BuildContext context) {
    return Stack(
      key: const ValueKey<String>('darkroom-column'),
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: Material(
            color: Theme.of(context).colorScheme.surface,
            elevation: layout.columnWidth > layout.dragMinimum
                ? DarkroomGeometryTokens.columnElevation
                : 0,
          ),
        ),
        ColumnResizeHandle(
          axis: layout.strip.axis,
          hitWidth: DarkroomGeometryTokens.handleHitWidth,
          onWidthDelta: onWidthDelta,
        ),
      ],
    );
  }
}

/// One `.railbtn`: icon plus tooltip, never a label (TC-583 asserts the column
/// contains no `Text`). It fills a square of [size] (the layout's button size:
/// 48 on touch), glyph at [DarkroomGeometryTokens.railIconToButtonRatio].
class DarkroomRailButton extends StatelessWidget {
  const DarkroomRailButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    required this.size,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = DarkroomPalette.of(context);
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: IconButton(
        icon: Icon(
          icon,
          size: size * DarkroomGeometryTokens.railIconToButtonRatio,
          color: palette.textFaint, // --faint
        ),
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        // Material enforces a 48x48 minimum tap target regardless of
        // `fixedSize` unless tapTargetSize is shrunk explicitly.
        style: ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          fixedSize: WidgetStatePropertyAll<Size>(Size.square(size)),
          shape: WidgetStatePropertyAll<OutlinedBorder>(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(
                DarkroomGeometryTokens.railButtonRadius,
              ),
            ),
          ),
          // `.railbtn:hover{color:var(--text);background:var(--surface)}`
          overlayColor: WidgetStateProperty.resolveWith<Color?>((states) {
            if (states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.pressed)) {
              return colors.surfaceContainer;
            }
            return null;
          }),
        ),
      ),
    );
  }
}

/// The scrolling picture grid inside the layout's `filmstrip` region. Chips
/// have the layout's size and gap; the first visible rows carry the layout's
/// `layout.chip.<row>.<column>` keys.
class DarkroomFilmstrip extends StatefulWidget {
  const DarkroomFilmstrip({
    super.key,
    required this.surface,
    required this.layout,
  });

  final MainSurface surface;
  final AdaptiveLayout layout;

  @override
  State<DarkroomFilmstrip> createState() => _DarkroomFilmstripState();
}

class _DarkroomFilmstripState extends State<DarkroomFilmstrip>
    with VisibleRangeReporter<DarkroomFilmstrip> {
  /// Dragging changes chip size and column count, which re-maps every row under
  /// a fixed offset; the selected row is re-anchored inside the layout pass
  /// (TC-556).
  final AnchoredScrollController _scrollController = AnchoredScrollController();

  StripGeometry get _strip => widget.layout.strip;

  /// One row's pixel pitch: the first chip's tap cell height (chip + row gap,
  /// grown on touch so each cell is at least the touch target).
  double get _rowPitch => widget.layout['chip.0.0'].tapCell!.height;

  @override
  ScrollController? get rangeScrollController => _scrollController;

  @override
  PhotoStripModel get rangeStrip => widget.surface.strip;

  @override
  int get rangeColumns => _strip.columns;

  @override
  double? get rangeRowExtent => _rowPitch;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant DarkroomFilmstrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    final strip = widget.surface.strip;
    final index = strip.items.indexWhere((item) => item.id == strip.selectedId);
    if (index == -1) return;
    final oldColumns = oldWidget.layout.strip.columns;
    final oldPitch = oldWidget.layout['chip.0.0'].tapCell!.height;
    if (oldColumns == _strip.columns && oldPitch == _rowPitch) return;
    _scrollController.anchorRowByPixelOffset(
      oldRow: index ~/ oldColumns,
      oldRowExtent: oldPitch,
      newRow: () => index ~/ _strip.columns,
      newRowExtent: () => _rowPitch,
    );
  }

  @override
  Widget build(BuildContext context) {
    followSelection(); // keeps the keyboard-selected row inside the strip
    final items = widget.surface.strip.items;
    final strip = _strip;
    final rowCount = (items.length + strip.columns - 1) ~/ strip.columns;
    return RepaintBoundary(
      child: ListView.builder(
        key: const ValueKey<String>('darkroom-grid'),
        controller: _scrollController,
        padding: EdgeInsets.only(top: strip.padding),
        itemExtent: _rowPitch,
        itemCount: rowCount,
        itemBuilder: (context, row) => Row(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var column = 0; column < strip.columns; column++) ...[
              if (column > 0) SizedBox(width: strip.gap),
              _chipCell(context, items, row, column),
            ],
          ],
        ),
      ),
    );
  }

  Widget _chipCell(
    BuildContext context,
    List<PhotoItem> items,
    int row,
    int column,
  ) {
    final strip = _strip;
    final index = row * strip.columns + column;
    if (index >= items.length) {
      return SizedBox(width: strip.chipWidth);
    }
    noteBuiltIndex(index);
    final model = widget.surface.strip;
    final item = items[index];
    return GestureDetector(
      key: ValueKey<String>('darkroom-chip-tap-${item.id}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => model.onSelect(item.id),
      child: SizedBox(
        width: strip.chipWidth,
        height: _rowPitch,
        child: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            key: row < strip.rows
                ? ValueKey<String>('layout.chip.$row.$column')
                : null,
            width: strip.chipWidth,
            height: strip.chipHeight,
            child: _chip(context, item, model, strip),
          ),
        ),
      ),
    );
  }

  Widget _chip(
    BuildContext context,
    PhotoItem item,
    PhotoStripModel model,
    StripGeometry strip,
  ) {
    final colors = Theme.of(context).colorScheme;
    final palette = DarkroomPalette.of(context);
    final isSelected = item.id == model.selectedId;
    // Constant decode request regardless of chip paint size: the sidebar
    // thumbnail source is already capped (AD-011 red line: same bytes/size
    // identity, no scaling re-decode).
    final decodeWidth = DarkroomGeometryTokens.chipDecodeEdge;
    final decodeHeight = decodeWidth * strip.chipHeight / strip.chipWidth;
    return Container(
      key: ValueKey<String>('darkroom-chip-${item.id}'),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(
          DarkroomGeometryTokens.chipBorderRadius,
        ),
        border: Border.all(
          color: isSelected ? colors.primary : colors.outlineVariant,
          width: isSelected
              ? DarkroomGeometryTokens.chipSelectedBorderWidth
              : DarkroomGeometryTokens.chipBorderWidth,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          FittedBox(
            fit: BoxFit.cover,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(
              width: decodeWidth,
              height: decodeHeight,
              child: StripTile(
                strip: model,
                id: item.id,
                builder: (context, payload) => PhotoThumbnail(
                  payload: payload,
                  width: decodeWidth,
                  height: decodeHeight,
                  borderRadius: 0,
                ),
              ),
            ),
          ),
          if (item.status != PhotoStatus.unmarked)
            Positioned(
              right: DarkroomGeometryTokens.chipStatusDotInset,
              top: DarkroomGeometryTokens.chipStatusDotInset,
              child: _statusDot(item, colors, palette),
            ),
        ],
      ),
    );
  }

  Widget _statusDot(
    PhotoItem item,
    ColorScheme colors,
    DarkroomPalette palette,
  ) {
    final color = switch (item.status) {
      PhotoStatus.starred => palette.star,
      PhotoStatus.trashed => colors.error,
      PhotoStatus.unmarked => colors.outlineVariant,
    };
    return Container(
      width: DarkroomGeometryTokens.chipStatusDotSize,
      height: DarkroomGeometryTokens.chipStatusDotSize,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

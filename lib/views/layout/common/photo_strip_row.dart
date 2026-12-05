import 'package:flutter/widgets.dart';

import '../../../models/photo_item.dart';
import '../main_surface.dart';
import 'adaptive_geometry.dart' show AdaptiveLayout;
import 'visible_range_reporter.dart';

/// Builds one chip of a [PhotoStripRow]. [selected] is true for the strip's
/// selected item.
typedef PhotoStripChipBuilder = Widget Function(
  BuildContext context,
  PhotoItem item,
  bool selected,
);

/// The horizontal strip's chip geometry, read once from the layout
/// (`layout.strip` plus the first chip's tap cell).
class PhotoStripRowGeometry {
  const PhotoStripRowGeometry({
    required this.chipWidth,
    required this.chipHeight,
    required this.mainAxisPitch,
    required this.crossAxisGap,
    required this.padding,
    required this.rowCount,
    required this.chipsPerRow,
  });

  /// Reads the bar strip of [layout]. The main-axis pitch is the width of the
  /// first chip's tap cell: chip + gap, grown on touch so each cell is at
  /// least the touch target (the module's rule, not repeated here). Throws
  /// [StateError] when the layout places no chip.
  factory PhotoStripRowGeometry.fromLayout(AdaptiveLayout layout) {
    final strip = layout.strip;
    final firstChip = layout['chip.0.0'];
    return PhotoStripRowGeometry(
      chipWidth: strip.chipWidth,
      chipHeight: strip.chipHeight,
      mainAxisPitch: firstChip.tapCell!.width,
      crossAxisGap: strip.gap,
      padding: strip.padding,
      rowCount: strip.rows,
      chipsPerRow: strip.columns,
    );
  }

  final double chipWidth;
  final double chipHeight;

  /// Distance from one chip's left edge to the next chip's left edge.
  final double mainAxisPitch;

  /// Space between two rows of chips: `layout.strip.gap`.
  final double crossAxisGap;

  /// Space before the first chip: `layout.strip.padding`.
  final double padding;

  /// Rows of chips: `layout.strip.rows`.
  final int rowCount;

  /// Chips that fit in one row at rest: `layout.strip.columns`. Only these
  /// carry a `layout.chip.<row>.<index>` key, so the keys match the layout's
  /// chip regions at scroll offset 0.
  final int chipsPerRow;
}

/// The horizontal photo strip (the portrait bottom bar's strip row).
///
/// With [geometry]: chips are [PhotoStripRowGeometry.chipWidth] ×
/// `chipHeight`, laid out column by column (item k sits in row k % rowCount,
/// column k ~/ rowCount), each column one main-axis pitch wide, the rows
/// centred in the strip height. Each chip sits at the left of its cell, as in
/// the layout; the whole cell (see `_buildCell`) is the tap area, so a capped
/// chip on touch still gets a cell of at least the touch target. A tap selects
/// the item through `strip.onSelect`.
///
/// Without [geometry] (transitional, removed when every caller passes it): one
/// row of chips, [gap] apart, each centred in the row's height.
///
/// Each chip is wrapped in `Center`/`Align`: a horizontal `ListView` hands its
/// children TIGHT cross-axis constraints (the full row height), which would
/// otherwise stretch the chip past its own explicit height.
///
/// With [reportVisibleRange], the built indices are reported through
/// [VisibleRangeReporter] (built-index mode: a horizontal row has no uniform
/// vertical pitch), which drives thumbnail preloading.
class PhotoStripRow extends StatefulWidget {
  const PhotoStripRow({
    super.key,
    required this.strip,
    required this.chipBuilder,
    this.reportVisibleRange = true,
    this.listKey,
    this.gap = defaultChipGap,
    this.geometry,
  });

  /// The chip spacing used when the caller passes no `layout.strip.gap`.
  static const double defaultChipGap = 6;

  /// Space between chips: `layout.strip.gap`.
  final double gap;

  /// `PhotoStripRowGeometry.fromLayout(layout)`.
  final PhotoStripRowGeometry? geometry;

  final PhotoStripModel strip;
  final PhotoStripChipBuilder chipBuilder;

  /// Read once, when the row's state is created. Every phone strip reports
  /// (thumbnail preloading); darkroom's former `false` is retired, callers drop
  /// the argument.
  final bool reportVisibleRange;

  /// Key on the inner `ListView`.
  final Key? listKey;

  @override
  State<PhotoStripRow> createState() => _PhotoStripRowState();
}

class _PhotoStripRowState extends State<PhotoStripRow>
    with VisibleRangeReporter<PhotoStripRow> {
  ScrollController? _scrollController;

  @override
  void initState() {
    super.initState();
    if (widget.reportVisibleRange) _scrollController = ScrollController();
  }

  @override
  void dispose() {
    _scrollController?.dispose();
    super.dispose();
  }

  @override
  ScrollController? get rangeScrollController => _scrollController;

  @override
  PhotoStripModel get rangeStrip => widget.strip;

  @override
  Widget build(BuildContext context) {
    final geometry = widget.geometry;
    return RepaintBoundary(
      child: geometry == null
          ? _buildSingleRow(context)
          : _buildGrid(context, geometry),
    );
  }

  Widget _buildSingleRow(BuildContext context) {
    final strip = widget.strip;
    final items = strip.items;
    return ListView.builder(
      key: widget.listKey,
      controller: _scrollController,
      scrollDirection: Axis.horizontal,
      itemCount: items.length,
      itemBuilder: (context, index) {
        if (widget.reportVisibleRange) noteBuiltIndex(index);
        final item = items[index];
        return Padding(
          padding: EdgeInsets.only(right: widget.gap),
          child: Center(
            child: widget.chipBuilder(
              context,
              item,
              item.id == strip.selectedId,
            ),
          ),
        );
      },
    );
  }

  Widget _buildGrid(BuildContext context, PhotoStripRowGeometry geometry) {
    final strip = widget.strip;
    final items = strip.items;
    final rowCount = geometry.rowCount;
    final columnCount = (items.length + rowCount - 1) ~/ rowCount;
    return ListView.builder(
      key: widget.listKey,
      controller: _scrollController,
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.only(left: geometry.padding),
      itemExtent: geometry.mainAxisPitch,
      itemCount: columnCount,
      itemBuilder: (context, column) {
        return Column(
          children: [
            for (var row = 0; row < rowCount; row++)
              _buildCell(context, row, column, geometry),
          ],
        );
      },
    );
  }

  /// One tap cell, pitch wide. Across the strip the cells follow the layout's
  /// tap cells: the chips are centred as one block, inner cells are chip +
  /// row gap tall, and the first and last cells extend to the strip edges
  /// (they share the rest equally, the block being centred). Each chip sits
  /// at the left of its cell. A slot past the last item stays empty.
  Widget _buildCell(
    BuildContext context,
    int row,
    int column,
    PhotoStripRowGeometry geometry,
  ) {
    final items = widget.strip.items;
    final index = column * geometry.rowCount + row;
    final halfGap = geometry.crossAxisGap / 2;
    final first = row == 0;
    final last = row == geometry.rowCount - 1;
    final chipPadding = EdgeInsets.only(
      top: first ? 0 : halfGap,
      bottom: last ? 0 : halfGap,
    );
    final alignment = first && last
        ? Alignment.centerLeft
        : first
        ? Alignment.bottomLeft
        : last
        ? Alignment.topLeft
        : Alignment.centerLeft;
    final cell = SizedBox(
      width: geometry.mainAxisPitch,
      height: first || last
          ? null
          : geometry.chipHeight + geometry.crossAxisGap,
      child: index < items.length
          ? _buildChip(
              context,
              items[index],
              index,
              row,
              column,
              geometry,
              chipPadding,
              alignment,
            )
          : null,
    );
    return first || last ? Expanded(child: cell) : cell;
  }

  Widget _buildChip(
    BuildContext context,
    PhotoItem item,
    int index,
    int row,
    int column,
    PhotoStripRowGeometry geometry,
    EdgeInsets chipPadding,
    Alignment alignment,
  ) {
    final strip = widget.strip;
    if (widget.reportVisibleRange) noteBuiltIndex(index);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => strip.onSelect(item.id),
      child: Padding(
        padding: chipPadding,
        child: Align(
          alignment: alignment,
          child: SizedBox(
            key: column < geometry.chipsPerRow
                ? ValueKey<String>('layout.chip.$row.$column')
                : null,
            width: geometry.chipWidth,
            height: geometry.chipHeight,
            child: widget.chipBuilder(
              context,
              item,
              item.id == strip.selectedId,
            ),
          ),
        ),
      ),
    );
  }
}

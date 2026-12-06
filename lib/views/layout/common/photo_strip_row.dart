import 'package:flutter/widgets.dart';

import '../../../models/photo_item.dart';
import '../main_surface.dart';
import 'adaptive_geometry.dart' show AdaptiveLayout, StripAxis;
import 'anchored_scroll.dart';
import 'visible_range_reporter.dart';

/// Builds one chip of a [PhotoStripRow]. [selected] is true for the strip's
/// selected item.
typedef PhotoStripChipBuilder = Widget Function(
  BuildContext context,
  PhotoItem item,
  bool selected,
);

/// The strip's chip geometry, read once from the layout (`layout.strip` plus
/// the first chip's tap cell). The main axis is the scroll direction: down
/// the column (vertical) or along the bar (horizontal). Lines run across it:
/// the column's chip columns, the bar's chip rows.
class PhotoStripRowGeometry {
  const PhotoStripRowGeometry({
    required this.axis,
    required this.chipWidth,
    required this.chipHeight,
    required this.mainAxisPitch,
    required this.crossAxisGap,
    required this.padding,
    required this.lineCount,
    required this.visibleMainAxisCount,
  });

  /// Reads the strip of [layout]. The main-axis pitch is the first chip's tap
  /// cell along the main axis: chip + gap, grown on touch so each cell is at
  /// least the touch target (the module's rule, not repeated here). Null when
  /// the layout places no chip (the strip is too short for one).
  static PhotoStripRowGeometry? fromLayout(AdaptiveLayout layout) {
    if (!layout.has('chip.0.0')) return null;
    final strip = layout.strip;
    final tapCell = layout['chip.0.0'].tapCell!;
    final vertical = strip.axis == StripAxis.vertical;
    return PhotoStripRowGeometry(
      axis: strip.axis,
      chipWidth: strip.chipWidth,
      chipHeight: strip.chipHeight,
      mainAxisPitch: vertical ? tapCell.height : tapCell.width,
      crossAxisGap: strip.gap,
      padding: strip.padding,
      lineCount: vertical ? strip.columns : strip.rows,
      visibleMainAxisCount: vertical ? strip.rows : strip.columns,
    );
  }

  final StripAxis axis;
  final double chipWidth;
  final double chipHeight;

  /// Distance from one chip's start to the next chip's start along the main
  /// axis; also the tap cell's main-axis extent.
  final double mainAxisPitch;

  /// Space between two lines of chips: `layout.strip.gap`.
  final double crossAxisGap;

  /// Space before the first chip on the main axis: `layout.strip.padding`.
  final double padding;

  /// Lines of chips across the main axis (`layout.strip.columns` in the
  /// column, `layout.strip.rows` in the bar).
  final int lineCount;

  /// Chip positions along the main axis that the layout places at scroll
  /// offset 0 (`layout.strip.rows` in the column, `layout.strip.columns` in
  /// the bar). Only these carry a `layout.chip.<row>.<index>` key, so the keys
  /// match the layout's chip regions.
  final int visibleMainAxisCount;

  bool get _vertical => axis == StripAxis.vertical;

  double get _chipMainExtent => _vertical ? chipHeight : chipWidth;

  /// Where the first tap cell starts on the main axis, from the strip edge:
  /// the padding less half the main-axis gap. Negative on touch when the gap
  /// grew past twice the padding; the cell then starts outside the strip, as
  /// in the layout.
  double get _leadingOffset =>
      padding - (mainAxisPitch - _chipMainExtent) / 2;
}

/// The one photo strip: the side column's chip grid ([StripAxis.vertical])
/// and the portrait bottom bar's strip row ([StripAxis.horizontal]).
///
/// Item k sits on line k % lineCount at main-axis position k ~/ lineCount
/// (row by row in the column, column by column in the bar). Every chip is
/// [PhotoStripRowGeometry.chipWidth] × `chipHeight`. Each chip's tap cell is
/// the layout's `tapCell` exactly: along the main axis one pitch, the chip
/// centred in it; across, the line pitch around the chip, the outer lines
/// extended to the strip edges. A tap anywhere in the cell selects the item
/// through `strip.onSelect`, so a capped chip on touch still gets a cell of
/// at least the touch target. Chip builders do no tap handling of their own.
///
/// [geometry] null (the layout places no chip) draws an empty strip.
///
/// The visible range is reported from viewport geometry (main-axis pitch ×
/// lines), the selected item is kept in view (keyboard follow-scroll), and a
/// change of pitch or line count re-anchors the selected line inside the
/// next layout pass, so a resize drag does not drift off the current photo.
class PhotoStripRow extends StatefulWidget {
  const PhotoStripRow({
    super.key,
    required this.strip,
    required this.chipBuilder,
    required this.geometry,
    this.listKey,
  });

  /// `PhotoStripRowGeometry.fromLayout(layout)`.
  final PhotoStripRowGeometry? geometry;

  final PhotoStripModel strip;
  final PhotoStripChipBuilder chipBuilder;

  /// Key on the inner `ListView`.
  final Key? listKey;

  @override
  State<PhotoStripRow> createState() => _PhotoStripRowState();
}

class _PhotoStripRowState extends State<PhotoStripRow>
    with VisibleRangeReporter<PhotoStripRow> {
  final AnchoredScrollController _scrollController = AnchoredScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  ScrollController? get rangeScrollController => _scrollController;

  @override
  PhotoStripModel get rangeStrip => widget.strip;

  @override
  int get rangeColumns => widget.geometry?.lineCount ?? 1;

  @override
  double? get rangeRowExtent => widget.geometry?.mainAxisPitch;

  @override
  void didUpdateWidget(covariant PhotoStripRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldGeometry = oldWidget.geometry;
    final newGeometry = widget.geometry;
    if (oldGeometry == null || newGeometry == null) return;
    if (oldGeometry.mainAxisPitch == newGeometry.mainAxisPitch &&
        oldGeometry.lineCount == newGeometry.lineCount) {
      return;
    }
    final strip = widget.strip;
    final index = strip.items.indexWhere((item) => item.id == strip.selectedId);
    if (index == -1) return;
    _scrollController.anchorRowByPixelOffset(
      oldRow: index ~/ oldGeometry.lineCount,
      oldRowExtent: oldGeometry.mainAxisPitch,
      newRow: () => index ~/ newGeometry.lineCount,
      newRowExtent: () => newGeometry.mainAxisPitch,
    );
  }

  @override
  Widget build(BuildContext context) {
    final geometry = widget.geometry;
    if (geometry == null) return const SizedBox.expand();
    followSelection();
    final items = widget.strip.items;
    final lineCount = geometry.lineCount;
    final vertical = geometry._vertical;
    final leading = geometry._leadingOffset;
    // The list starts at the first tap cell, which may lie outside the strip;
    // the ClipRect clips painting to the strip (the list itself is unclipped)
    // and its hit test stays inside it.
    return RepaintBoundary(
      child: ClipRect(
        child: Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            Positioned(
              left: vertical ? 0 : leading,
              top: vertical ? leading : 0,
              right: 0,
              bottom: 0,
              child: rangeMetricsListener(
                child: ListView.builder(
                  key: widget.listKey,
                  controller: _scrollController,
                  scrollDirection: vertical ? Axis.vertical : Axis.horizontal,
                  clipBehavior: Clip.none,
                  itemExtent: geometry.mainAxisPitch,
                  itemCount: (items.length + lineCount - 1) ~/ lineCount,
                  itemBuilder: (context, position) => Flex(
                    direction: vertical ? Axis.horizontal : Axis.vertical,
                    children: [
                      for (var line = 0; line < lineCount; line++)
                        _buildCell(context, line, position, geometry),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// One tap cell across the main axis: inner lines are chip + line gap, the
  /// first and last lines extend to the strip edges (sharing the rest
  /// equally, the chip block being centred). A slot past the last item stays
  /// empty.
  Widget _buildCell(
    BuildContext context,
    int line,
    int position,
    PhotoStripRowGeometry geometry,
  ) {
    final items = widget.strip.items;
    final index = position * geometry.lineCount + line;
    final first = line == 0;
    final last = line == geometry.lineCount - 1;
    final vertical = geometry._vertical;
    final cell = index < items.length
        ? _buildChip(context, items[index], index, line, position, geometry)
        : null;
    if (first || last) return Expanded(child: SizedBox.expand(child: cell));
    final crossExtent =
        (vertical ? geometry.chipWidth : geometry.chipHeight) +
        geometry.crossAxisGap;
    return SizedBox(
      width: vertical ? crossExtent : null,
      height: vertical ? null : crossExtent,
      child: cell,
    );
  }

  Widget _buildChip(
    BuildContext context,
    PhotoItem item,
    int index,
    int line,
    int position,
    PhotoStripRowGeometry geometry,
  ) {
    final strip = widget.strip;
    noteBuiltIndex(index);
    final vertical = geometry._vertical;
    final first = line == 0;
    final last = line == geometry.lineCount - 1;
    // Across: the first line's chip sits at its cell's far end, the last
    // line's at its near end, each half a line gap from the inner edge; inner
    // and single lines are centred. Along the main axis the chip is centred.
    final halfGap = geometry.crossAxisGap / 2;
    final crossStartGap = last && !first ? halfGap : 0.0;
    final crossEndGap = first && !last ? halfGap : 0.0;
    final crossAlignment = first == last ? 0.0 : (first ? 1.0 : -1.0);
    final key = position < geometry.visibleMainAxisCount
        ? ValueKey<String>(
            vertical
                ? 'layout.chip.$position.$line'
                : 'layout.chip.$line.$position',
          )
        : null;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => strip.onSelect(item.id),
      child: Padding(
        padding: vertical
            ? EdgeInsets.only(left: crossStartGap, right: crossEndGap)
            : EdgeInsets.only(top: crossStartGap, bottom: crossEndGap),
        child: Align(
          alignment: vertical
              ? Alignment(crossAlignment, 0)
              : Alignment(0, crossAlignment),
          child: SizedBox(
            key: key,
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

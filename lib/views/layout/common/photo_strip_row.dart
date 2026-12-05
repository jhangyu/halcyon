import 'package:flutter/widgets.dart';

import '../../../models/photo_item.dart';
import '../main_surface.dart';
import 'visible_range_reporter.dart';

/// Builds one chip of a [PhotoStripRow]. [selected] is true for the strip's
/// selected item.
typedef PhotoStripChipBuilder = Widget Function(
  BuildContext context,
  PhotoItem item,
  bool selected,
);

/// The phone surfaces' horizontal photo strip: one row of chips, [gap] apart (`layout.strip.gap`),
/// each centred in the row's height.
///
/// Each chip is wrapped in `Center`: a horizontal `ListView` hands its
/// children TIGHT cross-axis constraints (the full row height), which would
/// otherwise stretch the chip past its own explicit height. `Center` relaxes
/// that to a loose bound, so the chip's own height wins.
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
  });

  /// The chip spacing used when the caller passes no `layout.strip.gap`.
  static const double defaultChipGap = 6;

  /// Space between chips: `layout.strip.gap`.
  final double gap;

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
    final strip = widget.strip;
    final items = strip.items;
    return RepaintBoundary(
      child: ListView.builder(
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
      ),
    );
  }
}

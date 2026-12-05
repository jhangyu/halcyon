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

/// The phone surfaces' horizontal photo strip: one row of chips, 6 px apart,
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
    required this.reportVisibleRange,
    this.listKey,
  });

  final PhotoStripModel strip;
  final PhotoStripChipBuilder chipBuilder;

  /// A per-theme constant: read once, when the row's state is created.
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
            padding: const EdgeInsets.only(right: 6),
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

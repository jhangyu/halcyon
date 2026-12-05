import 'dart:async';

import 'package:flutter/widgets.dart';

import 'adaptive_geometry.dart' show AdaptiveLayout;

/// THE drag-stall delay, identical across every surface.
/// [StripSizeDrag.dragActive] stays true until this long after the last
/// width delta.
const Duration kColumnDragStallDelay = Duration(milliseconds: 400);

/// The one strip drag rule and drag-stall timer for every surface: the
/// surface hands [draggedStripSize] to `computeLayout(columnWidth: ...)` and
/// feeds deltas through [onStripSizeDelta]. Deltas accumulate unrounded (a
/// trackpad reports well under 1 px per event) and clamp to the layout's
/// range.
mixin StripSizeDrag<T extends StatefulWidget> on State<T> {
  /// True from the first delta until [kColumnDragStallDelay] after the last
  /// one: drives the width badge and `DecodeSizeFreeze`.
  bool get dragActive => _dragActive;
  bool _dragActive = false;
  Timer? _dragStallTimer;

  /// The dragged strip size to hand to `computeLayout(columnWidth: ...)`: the
  /// column width in column mode, the strip-row height in bar mode. Null until
  /// the first drag, so the layout keeps its own rest size (90·s, rule (a))
  /// while the window changes.
  double? get draggedStripSize => _draggedStripSize;
  double? _draggedStripSize;

  /// Feed one drag delta (logical px, may be fractional; positive = larger
  /// strip) against the [layout] built from [draggedStripSize]. The first
  /// delta starts from the size the layout drew; the range is the layout's
  /// own `dragMinimum` / `dragMaximum`, so the touch floor lives only in the
  /// geometry module.
  void onStripSizeDelta(double delta, AdaptiveLayout layout) {
    _draggedStripSize = ((_draggedStripSize ?? layout.columnWidth) + delta)
        .clamp(layout.dragMinimum, layout.dragMaximum)
        .toDouble();
    _markDragActive();
  }

  void _markDragActive() {
    _dragStallTimer?.cancel();
    setState(() => _dragActive = true);
    _dragStallTimer = Timer(kColumnDragStallDelay, () {
      if (mounted) setState(() => _dragActive = false);
    });
  }

  @override
  void dispose() {
    _dragStallTimer?.cancel();
    super.dispose();
  }
}

import 'dart:async';

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../layout_theme.dart' show LayoutGeometryScope;
import 'adaptive_geometry.dart'
    show AdaptiveLayout, columnWidthMinimum, touchTarget;
import 'layout_geometry.dart';

/// THE drag-stall delay, identical across the three desktop themes.
/// [ResizableColumnDrag.dragActive] stays true until this long after the last
/// width delta.
const Duration kColumnDragStallDelay = Duration(milliseconds: 400);

/// One implementation of the desktop gutter's drag rule and drag-stall timer.
/// Mixing states supply only what differs per theme: the min/max (and, for
/// paper, the resting) width.
///
/// Accumulate RAW, clamp raw, round only on read. Load-bearing that the
/// accumulator is unrounded: pointer deltas arrive fractional (a trackpad or
/// a slow mouse move reports well under 1 logical px per event). Rounding
/// the accumulator itself quantises every individual delta instead of the
/// total, so a stream of 0.4px deltas rounds to +0 forever and the gutter
/// never moves at all, while 0.6px deltas each round to +1 and it moves
/// nearly twice as fast as the pointer. Measured before the fix: 150 x 0.4px
/// (a 60px drag) produced 0px of movement; 100 x 0.6px produced 100px.
/// Clamping the RAW value matters too: an unclamped accumulator would wind
/// far past the bound while the user drags beyond it, and the gutter would
/// then refuse to move back until the pointer unwound the excess.
mixin ResizableColumnDrag<T extends StatefulWidget> on State<T> {
  double get columnMinWidth;
  double get columnMaxWidth;

  /// The drag floor actually applied: the theme minimum, but never below
  /// max(40, button size), so 48 on touch input (INVARIANTS.md INV-31, D7).
  double get _effectiveMinWidth {
    final buttonFloor =
        LayoutGeometryScope.of(context).inputKind == InputKind.touch
        ? touchTarget
        : columnWidthMinimum;
    return math.max(columnMinWidth, buttonFloor);
  }

  /// Where the column rests before any drag. Paper overrides (its resting
  /// width is not its minimum).
  double get initialColumnWidth => columnMinWidth;

  // Lazily initialised on first read, which is in build(), after the state
  // is fully constructed.
  late double _rawColumnWidth = initialColumnWidth;

  /// The width actually handed to layout: whole pixels, so the gutter never
  /// paints on a subpixel seam. Rounding happens HERE, at the consumer, never
  /// in the accumulator.
  /// Clamped on read as well, so a switch to touch input lifts a column
  /// resting below the touch floor without a drag.
  double get columnWidth =>
      _rawColumnWidth.clamp(_effectiveMinWidth, columnMaxWidth).roundToDouble();

  /// True from the first width delta until [kColumnDragStallDelay] after the
  /// last one: drives the width badge and `DecodeSizeFreeze`.
  bool get dragActive => _dragActive;
  bool _dragActive = false;
  Timer? _dragStallTimer;

  /// Feed one pointer delta (logical px, may be fractional).
  void onWidthDelta(double dx) {
    _dragStallTimer?.cancel();
    setState(() {
      _rawColumnWidth = (_rawColumnWidth + dx)
          .clamp(_effectiveMinWidth, columnMaxWidth)
          .toDouble();
      _dragActive = true;
    });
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

/// The layout-driven drag: the surface hands [draggedStripSize] to
/// `computeLayout(columnWidth: ...)` and feeds deltas through
/// [onStripSizeDelta]. Replaces [ResizableColumnDrag] (deleted once every
/// surface mixes this in instead).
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

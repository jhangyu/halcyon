import 'package:flutter/widgets.dart';

import 'adaptive_geometry.dart' show StripAxis;
import 'adaptive_region_stack.dart';

/// The gutter arrangement shared by every theme. Two forms, picked by [axis]
/// (`layout.strip.axis`):
/// - [StripAxis.vertical]: the column at the left; the photo viewport starts
///   where the column ends, and the column is resized by dragging its right
///   edge.
/// - [StripAxis.horizontal]: the portrait bottom bar; the viewport ends where
///   the bar starts, and the bar is resized by dragging its top edge.
///
/// An optional outer handle strip extends the resize hit region past the
/// column's right edge (or above the bar's top edge).
///
/// The viewport slot is the one widget keyed `layout.viewport`.
///
/// Stack order (load-bearing for hit testing; later children win):
/// viewport, [overlays], column slot, [overlaysAboveColumn], outer handle.
/// The column slot is keyed by [columnSlotKey]: an unkeyed `Positioned` can be
/// reconciled against a sibling and silently destroy the live pan recognizer.
class GutterScaffold extends StatelessWidget {
  const GutterScaffold({
    super.key,
    required this.axis,
    required this.columnRect,
    required this.viewportRect,
    required this.viewport,
    required this.column,
    required this.columnSlotKey,
    required this.onWidthDelta,
    this.columnWidth,
    this.overlays = const <Widget>[],
    this.overlaysAboveColumn = const <Widget>[],
    this.outerHandleHitWidth,
    this.outerHandleKey,
  });

  /// Which side the strip sits on: `layout.strip.axis`.
  final StripAxis axis;

  /// The layout's `column` (or `bar`) and `viewport` region rectangles
  /// (logical px, window coordinates): they place the column slot and the
  /// viewport.
  final Rect columnRect;
  final Rect viewportRect;

  /// Unused; callers drop it, then it is deleted.
  final double? columnWidth;

  /// Placed at [viewportRect].
  final Widget viewport;

  /// Placed at [columnRect].
  final Widget column;
  final Key columnSlotKey;

  /// Drag delta in logical px, positive = larger column (or taller bar).
  final ValueChanged<double> onWidthDelta;

  /// Stack children painted over the viewport and under the column.
  final List<Widget> overlays;

  /// Stack children painted over the column (and under the outer handle).
  final List<Widget> overlaysAboveColumn;

  /// Thickness of the outer half of the resize hit region, right of the
  /// column (or above the bar). Null: no outer half.
  final double? outerHandleHitWidth;
  final Key? outerHandleKey;

  @override
  Widget build(BuildContext context) {
    final outerWidth = outerHandleHitWidth;
    return Stack(
      children: [
        Positioned.fromRect(
          key: AdaptiveRegionStack.keyFor('viewport'),
          rect: viewportRect,
          child: viewport,
        ),
        ...overlays,
        Positioned.fromRect(
          key: columnSlotKey,
          rect: columnRect,
          child: column,
        ),
        ...overlaysAboveColumn,
        if (outerWidth != null)
          // The column clips, so it cannot hit-test past its own edge;
          // without this strip a pointer-down just outside the grip lands in
          // the viewport and becomes an image pan instead of a resize. It
          // paints nothing and forwards the same deltas the grip does.
          switch (axis) {
            StripAxis.vertical => Positioned(
              key: outerHandleKey,
              left: columnRect.right,
              top: columnRect.top,
              height: columnRect.height,
              width: outerWidth,
              child: _ColumnResizeHitRegion(
                axis: axis,
                behavior: HitTestBehavior.opaque,
                onWidthDelta: onWidthDelta,
              ),
            ),
            StripAxis.horizontal => Positioned(
              key: outerHandleKey,
              left: columnRect.left,
              top: columnRect.top - outerWidth,
              width: columnRect.width,
              height: outerWidth,
              child: _ColumnResizeHitRegion(
                axis: axis,
                behavior: HitTestBehavior.opaque,
                onWidthDelta: onWidthDelta,
              ),
            ),
          },
      ],
    );
  }
}

/// The inner half of the resize hit region, to be placed as a child of the
/// column's (or bar's) own `Stack`: a full-height strip at the column's right
/// edge, or a full-width strip at the bar's top edge.
class ColumnResizeHandle extends StatelessWidget {
  const ColumnResizeHandle({
    super.key,
    required this.hitWidth,
    required this.onWidthDelta,
    required this.axis,
    this.behavior = HitTestBehavior.translucent,
    this.child,
  });

  /// Thickness of the hit strip, across the dragged edge.
  final double hitWidth;

  /// Drag delta in logical px, positive = larger column (or taller bar).
  final ValueChanged<double> onWidthDelta;

  /// `layout.strip.axis`.
  final StripAxis axis;
  final HitTestBehavior behavior;

  /// The painted grip, if the theme draws one.
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final region = _ColumnResizeHitRegion(
      axis: axis,
      behavior: behavior,
      onWidthDelta: onWidthDelta,
      child: child,
    );
    return switch (axis) {
      StripAxis.vertical => Positioned(
        right: 0,
        top: 0,
        bottom: 0,
        width: hitWidth,
        child: region,
      ),
      StripAxis.horizontal => Positioned(
        left: 0,
        right: 0,
        top: 0,
        height: hitWidth,
        child: region,
      ),
    };
  }
}

/// The resize cursor plus the drag delta along the strip's size: one
/// mechanism for both halves of the hit region. The bar grows when its top
/// edge moves up, so its delta is the negated vertical pointer delta.
class _ColumnResizeHitRegion extends StatelessWidget {
  const _ColumnResizeHitRegion({
    required this.axis,
    required this.behavior,
    required this.onWidthDelta,
    this.child,
  });

  final StripAxis axis;
  final HitTestBehavior behavior;
  final ValueChanged<double> onWidthDelta;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: switch (axis) {
        StripAxis.vertical => SystemMouseCursors.resizeColumn,
        StripAxis.horizontal => SystemMouseCursors.resizeRow,
      },
      child: GestureDetector(
        behavior: behavior,
        onPanUpdate: (details) => onWidthDelta(switch (axis) {
          StripAxis.vertical => details.delta.dx,
          StripAxis.horizontal => -details.delta.dy,
        }),
        child: child,
      ),
    );
  }
}

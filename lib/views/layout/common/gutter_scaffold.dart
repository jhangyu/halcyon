import 'package:material_ui/material_ui.dart' show ScrollbarTheme;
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
/// The resize hit region straddles the dragged edge: [innerHandleHitWidth]
/// over the column (or bar), [outerHandleHitWidth] past it, painted above
/// everything else.
///
/// The viewport slot is the one widget keyed `layout.viewport`.
///
/// Stack order (load-bearing for hit testing; later children win):
/// viewport, [overlays], column slot, [overlaysAboveColumn], resize handle.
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
    this.overlays = const <Widget>[],
    this.overlaysAboveColumn = const <Widget>[],
    this.outerHandleHitWidth,
    this.innerHandleHitWidth,
    this.outerHandleKey,
  });

  /// Which side the strip sits on: `layout.strip.axis`.
  final StripAxis axis;

  /// The layout's `column` (or `bar`) and `viewport` region rectangles
  /// (logical px, window coordinates): they place the column slot and the
  /// viewport.
  final Rect columnRect;
  final Rect viewportRect;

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

  /// Thickness of the inner half, over the column's right edge (or the bar's
  /// top edge). Null: no inner half.
  final double? innerHandleHitWidth;

  /// Key on the resize hit region.
  final Key? outerHandleKey;

  @override
  Widget build(BuildContext context) {
    final outerWidth = outerHandleHitWidth ?? 0;
    final innerWidth = innerHandleHitWidth ?? 0;
    // The resize hit region (last child) covers the column's edge innerWidth
    // px deep and is opaque, so a scrollbar thumb drawn there never gets the
    // pointer. Inset every Material scrollbar in the column and in the
    // overlays above it (paper and darkroom draw their filmstrip there) by
    // that depth, so the thumb ends at the hit region's edge.
    final insetScrollbars = ScrollbarTheme.of(
      context,
    ).copyWith(crossAxisMargin: innerWidth);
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
          child: ScrollbarTheme(data: insetScrollbars, child: column),
        ),
        for (final overlay in overlaysAboveColumn)
          ScrollbarTheme(data: insetScrollbars, child: overlay),
        // The resize hit region straddles the dragged edge and is the LAST
        // child, so it paints and hit-tests above every region the column or
        // bar draws (a filmstrip at the bar's top edge would otherwise take
        // every pointer). The column clips, so its own children cannot
        // hit-test past its edge; without the outer half a pointer-down just
        // outside the grip lands in the viewport and becomes an image pan.
        // It paints nothing and forwards the drag deltas.
        if (outerWidth + innerWidth > 0)
          switch (axis) {
            StripAxis.vertical => Positioned(
              key: outerHandleKey,
              left: columnRect.right - innerWidth,
              top: columnRect.top,
              height: columnRect.height,
              width: innerWidth + outerWidth,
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
              height: outerWidth + innerWidth,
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

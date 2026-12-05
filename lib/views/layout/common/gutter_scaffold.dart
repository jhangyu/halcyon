import 'package:flutter/widgets.dart';

/// The desktop gutter arrangement shared by every theme: the photo viewport
/// starts where the column ends, the column owns `[0, columnWidth]`, and an
/// optional outer handle strip extends the resize hit region past the
/// column's right edge.
///
/// Stack order (load-bearing for hit testing; later children win):
/// viewport, [overlays], column slot, [overlaysAboveColumn], outer handle.
/// The column slot is keyed by [columnSlotKey]: an unkeyed `Positioned` can be
/// reconciled against a sibling and silently destroy the live pan recognizer.
class GutterScaffold extends StatelessWidget {
  const GutterScaffold({
    super.key,
    required this.columnWidth,
    required this.viewport,
    required this.column,
    required this.columnSlotKey,
    required this.onWidthDelta,
    this.overlays = const <Widget>[],
    this.overlaysAboveColumn = const <Widget>[],
    this.outerHandleHitWidth,
    this.outerHandleKey,
    this.columnRect,
    this.viewportRect,
  });

  /// The layout's `column` and `viewport` region rectangles (logical px,
  /// window coordinates). When set, they place the column slot and the
  /// viewport; [columnWidth] must equal `columnRect.width`.
  /// Transitional: the theme surfaces pass them when they move to
  /// `computeLayout`; null keeps the width-derived placement.
  final Rect? columnRect;
  final Rect? viewportRect;

  final double columnWidth;

  /// Placed in `Positioned(left: columnWidth, top/right/bottom: 0)`.
  final Widget viewport;

  /// Placed in `Positioned(left: 0, top/bottom: 0, width: columnWidth)`.
  final Widget column;
  final Key columnSlotKey;
  final ValueChanged<double> onWidthDelta;

  /// Stack children painted over the viewport and under the column.
  final List<Widget> overlays;

  /// Stack children painted over the column (and under the outer handle).
  final List<Widget> overlaysAboveColumn;

  /// Width of the outer half of the resize hit region, right of the column.
  /// Null: no outer half.
  final double? outerHandleHitWidth;
  final Key? outerHandleKey;

  @override
  Widget build(BuildContext context) {
    final outerWidth = outerHandleHitWidth;
    return Stack(
      children: [
        if (viewportRect != null)
          Positioned.fromRect(rect: viewportRect!, child: viewport)
        else
          Positioned(
            left: columnWidth,
            top: 0,
            right: 0,
            bottom: 0,
            child: viewport,
          ),
        ...overlays,
        if (columnRect != null)
          Positioned.fromRect(
            key: columnSlotKey,
            rect: columnRect!,
            child: column,
          )
        else
          Positioned(
            key: columnSlotKey,
            left: 0,
            top: 0,
            bottom: 0,
            width: columnWidth,
            child: column,
          ),
        ...overlaysAboveColumn,
        if (outerWidth != null)
          // The column clips, so it cannot hit-test past its right edge;
          // without this strip a pointer-down just right of the grip lands in
          // the viewport and becomes an image pan instead of a resize. It
          // paints nothing and forwards the same deltas the grip does.
          Positioned(
            key: outerHandleKey,
            left: columnWidth,
            top: 0,
            bottom: 0,
            width: outerWidth,
            child: _ColumnResizeHitRegion(
              behavior: HitTestBehavior.opaque,
              onWidthDelta: onWidthDelta,
            ),
          ),
      ],
    );
  }
}

/// The inner half of the resize hit region: a full-height strip at the
/// column's right edge, to be placed as a child of the column's own `Stack`.
class ColumnResizeHandle extends StatelessWidget {
  const ColumnResizeHandle({
    super.key,
    required this.hitWidth,
    required this.onWidthDelta,
    this.behavior = HitTestBehavior.translucent,
    this.child,
  });

  final double hitWidth;
  final ValueChanged<double> onWidthDelta;
  final HitTestBehavior behavior;

  /// The painted grip, if the theme draws one.
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      right: 0,
      top: 0,
      bottom: 0,
      width: hitWidth,
      child: _ColumnResizeHitRegion(
        behavior: behavior,
        onWidthDelta: onWidthDelta,
        child: child,
      ),
    );
  }
}

/// The resize cursor plus the horizontal drag delta: one mechanism for both
/// halves of the hit region.
class _ColumnResizeHitRegion extends StatelessWidget {
  const _ColumnResizeHitRegion({
    required this.behavior,
    required this.onWidthDelta,
    this.child,
  });

  final HitTestBehavior behavior;
  final ValueChanged<double> onWidthDelta;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        behavior: behavior,
        onPanUpdate: (details) => onWidthDelta(details.delta.dx),
        child: child,
      ),
    );
  }
}

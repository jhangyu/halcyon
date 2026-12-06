import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../models/photo_item.dart';
import '../main_surface.dart';
import 'anchored_scroll.dart';

/// The ONE implementation of the AD-014 contract: the strip reports its visible
/// rows, deferred to the end of the frame, whenever `itemBuilder` builds a row
/// or the scroll offset changes, and never with a prefetch margin of its own
/// (the margin is the preload controller's business). The `itemBuilder` report
/// heals the range after a folder reload; the scroll report keeps it following
/// the viewport where no new row is built.
///
/// Extracted 2026-09-03 from five copies that had drifted apart. The policy
/// here is `gallery_column.dart`'s, the most defensive of the five: when the
/// list has no scroll position yet, report the accumulated built range instead
/// of reporting nothing.
///
/// That fallback is a genuine safety net rather than a first-frame fix. A
/// `ScrollController` attaches during the LAYOUT phase, which precedes the
/// post-frame callback in the same frame, and `itemBuilder` only ever runs
/// during that same layout — so on an ordinary first frame `hasClients` is
/// already true and the geometry path is taken. Measured 2026-09-03; the plan
/// that commissioned this extraction assumed otherwise. The fallback still
/// covers a strip that has no geometry to work from: no controller, or a null
/// [rangeRowExtent]. [PhotoStripRow] always supplies both, on either axis.
///
/// A State mixing this in supplies its own geometry.
mixin VisibleRangeReporter<T extends StatefulWidget> on State<T> {
  /// The strip's scroll controller, or null if it has none yet.
  ScrollController? get rangeScrollController;

  /// The strip model whose `onVisibleRange` is called.
  PhotoStripModel get rangeStrip;

  /// Items per row. 1 for a single-column strip.
  int get rangeColumns => 1;

  /// Uniform row pitch in logical pixels, or null for built-index-only mode.
  double? get rangeRowExtent => null;

  int _first = -1;
  int _last = -1;
  bool _scheduled = false;

  /// The last report, as (first, last, items list). A repeat of it is dropped:
  /// every report restarts the sidebar's still timer, so a scroll that moves no
  /// row (an overscroll bounce) would otherwise delay thumbnail requests. The
  /// items list is part of the key because a folder reload keeps the indices
  /// but replaces the list, and the receiver must see that.
  (int, int, List<PhotoItem>)? _lastReport;

  void _report(int first, int last) {
    final items = rangeStrip.items;
    final key = (first, last, items);
    final previous = _lastReport;
    if (previous != null &&
        previous.$1 == first &&
        previous.$2 == last &&
        identical(previous.$3, items)) {
      return;
    }
    _lastReport = key;
    rangeStrip.onVisibleRange(first, last);
  }

  /// Wrap the scrollable in this: a viewport that grows without scrolling and
  /// without building a row (the new rows already sit in the cache area) moves
  /// no offset and runs no `itemBuilder`, so the dimension change is the only
  /// signal there is. Scrollable dispatches [ScrollMetricsNotification] after
  /// the frame whenever the metrics change, including the viewport dimension.
  Widget rangeMetricsListener({required Widget child}) {
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _scheduleReport();
        return false;
      },
      child: child,
    );
  }

  /// Call from `itemBuilder` with the index being built. Never calls
  /// `setState`, never calls `onVisibleRange` synchronously: a report during
  /// build would notifyListeners mid-build.
  void noteBuiltIndex(int index) {
    if (_first == -1 || index < _first) _first = index;
    if (index > _last) _last = index;
    _scheduleReport();
  }

  /// A scroll that builds no new row still reports: near either end of the
  /// list the last rows are already built inside the cache area, so without
  /// this the range stays at the offset of the last build and the rows at that
  /// end never count as on screen.
  @override
  void initState() {
    super.initState();
    _followController();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _followController();
  }

  @override
  void dispose() {
    _listened?.removeListener(_scheduleReport);
    _listened = null;
    super.dispose();
  }

  /// The controller [_scheduleReport] is attached to.
  ScrollController? _listened;

  void _followController() {
    final controller = rangeScrollController;
    if (identical(controller, _listened)) return;
    _listened?.removeListener(_scheduleReport);
    _listened = controller?..addListener(_scheduleReport);
  }

  void _scheduleReport() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      final first = _first;
      final last = _last;
      _first = -1;
      _last = -1;
      if (!mounted) return;
      final strip = rangeStrip;
      final controller = rangeScrollController;
      final extent = rangeRowExtent;
      if (controller == null ||
          !controller.hasClients ||
          extent == null ||
          extent <= 0) {
        // No geometry to report from: the built indices are the only evidence
        // there is. Nothing built means nothing to say.
        if (first != -1) _report(first, last);
        return;
      }
      final columns = rangeColumns;
      final offset = controller.offset;
      final viewportHeight = controller.position.viewportDimension;
      final firstRow = (offset / extent).floor();
      final lastRow = ((offset + viewportHeight) / extent).ceil();
      _report(
        math.max(0, firstRow * columns),
        math.min(lastRow * columns + (columns - 1), strip.items.length - 1),
      );
    });
  }

  String? _lastFollowedSelectedId;

  /// The keyboard-navigation follow-scroll (G-046), structural: call once per
  /// `build()`. Detects a selection change and schedules the shared
  /// [ensureSelectedRowVisible] post-frame, using THIS mixin's geometry
  /// getters -- so the follow-scroll and the visible-range report can never
  /// disagree on columns or row extent.
  ///
  /// [_lastFollowedSelectedId] starts null, so a non-null initial selection
  /// is followed on the first build. No-ops when the strip has no controller
  /// or no uniform row extent (the horizontal mobile strip passes null);
  /// opt-in, so strips that never call it are unchanged.
  void followSelection() {
    final strip = rangeStrip;
    if (strip.selectedId == _lastFollowedSelectedId) return;
    _lastFollowedSelectedId = strip.selectedId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final controller = rangeScrollController;
      final extent = rangeRowExtent;
      if (controller == null || extent == null || extent <= 0) return;
      ensureSelectedRowVisible(
        controller: controller,
        strip: rangeStrip,
        columns: rangeColumns,
        rowExtent: extent,
      );
    });
  }
}

/// The resize re-anchor every filmstrip performs in `didUpdateWidget`.
///
/// Resizing the gutter changes the row extent, which re-maps every row's pixel
/// position under a FIXED offset — the "scroll drifts off the current photo
/// while dragging" bug. The correction is ARMED here and APPLIED inside the
/// coming layout pass (see [AnchoredScrollPosition]); deferring it to a
/// post-frame callback would paint one frame at the old offset under the new
/// extent, which IS the flash the user sees (TC-556).
///
/// [columnsFor]/[rowExtentFor] are asked for the old and the new width
/// separately, so a strip whose column count also changes with width (darkroom,
/// the paper float strip) is handled by the same code as one whose does not.
/// Keeps the currently-selected row inside the strip's visible viewport,
/// scrolling with a 200ms `Curves.easeInOut` animation when it is not.
///
/// This is the keyboard-navigation follow-scroll contract: every filmstrip
/// must call this whenever `strip.selectedId` changes (selection moved via
/// arrow keys or any other path), not just on drag/resize. Extracted from
/// `gallery_column.dart`'s `_ensureSelectedVisible` (the only theme that had
/// it) so `darkroom_column.dart` and `paper_desktop.dart` share the exact
/// same behaviour instead of leaving it unimplemented.
///
/// Does not fight user-initiated scrolling: it only moves the offset when the
/// selected row's bounds fall outside `[offset, offset + viewportHeight]`, so
/// scrolling the strip without changing the selection never triggers a jump.
void ensureSelectedRowVisible({
  required ScrollController controller,
  required PhotoStripModel strip,
  required int columns,
  required double rowExtent,
}) {
  final selectedId = strip.selectedId;
  final items = strip.items;
  if (selectedId == null || items.isEmpty) return;
  if (!controller.hasClients) return;

  final idx = items.indexWhere((i) => i.id == selectedId);
  if (idx == -1) return;

  final row = idx ~/ columns;
  final itemTop = row * rowExtent;
  final itemBottom = itemTop + rowExtent;
  final viewportOffset = controller.offset;
  final viewportHeight = controller.position.viewportDimension;

  if (itemTop < viewportOffset) {
    controller.animateTo(
      itemTop,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
    );
  } else if (itemBottom > viewportOffset + viewportHeight) {
    controller.animateTo(
      itemBottom - viewportHeight,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
    );
  }
}

void anchorSelectedRowOnWidthChange({
  required AnchoredScrollController controller,
  required PhotoStripModel strip,
  required int Function(double width) columnsFor,
  required double Function(double width) rowExtentFor,
  required double oldWidth,
  required double newWidth,
}) {
  final selectedId = strip.selectedId;
  if (selectedId == null || strip.items.isEmpty) return;
  final idx = strip.items.indexWhere((i) => i.id == selectedId);
  if (idx == -1) return;
  // No `hasClients` guard: `anchorRowByPixelOffset` already returns early
  // without a position (anchored_scroll.dart), so adding one here would only
  // duplicate it.
  controller.anchorRowByPixelOffset(
    oldRow: idx ~/ columnsFor(oldWidth),
    oldRowExtent: rowExtentFor(oldWidth),
    newRow: () => idx ~/ columnsFor(newWidth),
    newRowExtent: () => rowExtentFor(newWidth),
  );
}

import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart'
    show kSidebarThumbnailLongEdge;
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/anchored_scroll.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_thumbnail.dart';
import '../common/visible_range_reporter.dart';
import '../gallery/gallery_palette.dart';
import '../main_surface.dart';
import 'gallery_geometry.dart';

/// Icon size as a fraction of the button it sits in (17 in a 34 button).
const double _markIconToButtonRatio = 0.5;

/// The two selectors the resize re-anchor asks about: the geometry being left
/// and the geometry being drawn. The anchor helper only needs them distinct.
const double _previousGeometrySelector = 0;
const double _currentGeometrySelector = 1;

/// The `gallery` theme's filmstrip column (column mode).
///
/// Every rectangle comes from [layout] (`computeLayout`): the column is drawn
/// by one [AdaptiveRegionStack], each region keyed `layout.<regionName>`. The
/// chips are laid out from `layout.strip` and the first chip's tap cell, in
/// rows of `layout.strip.columns`, centred in the `filmstrip` region. The
/// chip never exceeds the thumbnail source (the module's cap), so the bitmap
/// request stays the constant [kSidebarThumbnailLongEdge].
///
/// Presentational only: every behaviour arrives as a [MainSurface] with its
/// behaviours already resolved (the layout-seam contract — this widget never
/// reads the app-state singleton).
///
/// The filmstrip is a `ListView.builder` with a [ScrollController], whose
/// visible-range reporter computes the range from viewport geometry
/// (`offset / rowPitch`), not from the built indices, so every path that
/// resets the thumbnail cache re-reports without its own call site.
class GalleryColumn extends StatefulWidget {
  const GalleryColumn({
    super.key,
    required this.surface,
    required this.layout,
    required this.onWidthDelta,
  });

  final MainSurface surface;

  /// The column-mode layout of the current window and dragged strip size.
  final AdaptiveLayout layout;

  /// A drag along the column's right edge reports the raw pointer delta; the
  /// parent owns the clamping arithmetic and the size state.
  final void Function(double delta) onWidthDelta;

  @override
  State<GalleryColumn> createState() => _GalleryColumnState();
}

class _GalleryColumnState extends State<GalleryColumn>
    with VisibleRangeReporter<GalleryColumn> {
  final AnchoredScrollController _scrollController = AnchoredScrollController();

  @override
  ScrollController? get rangeScrollController => _scrollController;

  @override
  PhotoStripModel get rangeStrip => widget.surface.strip;

  @override
  int get rangeColumns => widget.layout.strip.columns;

  @override
  double? get rangeRowExtent => _rowPitchOf(widget.layout);

  /// Distance between two chip rows: the first chip's tap cell height (chip +
  /// row gap, grown on touch to the touch target). Null when the strip is too
  /// short to hold a single chip.
  static double? _rowPitchOf(AdaptiveLayout layout) =>
      layout.has('chip.0.0') ? layout['chip.0.0'].tapCell!.height : null;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant GalleryColumn oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A change of row pitch or column count re-maps every row's pixel
    // position under a FIXED scroll offset — the "scroll drifts off the
    // current photo while dragging" bug. Re-anchor on the selected row; the
    // correction is armed here and applied inside the coming layout pass.
    final oldPitch = _rowPitchOf(oldWidget.layout);
    final newPitch = _rowPitchOf(widget.layout);
    final oldColumns = oldWidget.layout.strip.columns;
    final newColumns = widget.layout.strip.columns;
    if (oldPitch == null || newPitch == null) return;
    if (oldPitch == newPitch && oldColumns == newColumns) return;
    anchorSelectedRowOnWidthChange(
      controller: _scrollController,
      strip: widget.surface.strip,
      columnsFor: (selector) =>
          selector == _previousGeometrySelector ? oldColumns : newColumns,
      rowExtentFor: (selector) =>
          selector == _previousGeometrySelector ? oldPitch : newPitch,
      oldWidth: _previousGeometrySelector,
      newWidth: _currentGeometrySelector,
    );
  }

  @override
  Widget build(BuildContext context) {
    followSelection();
    final layout = widget.layout;
    final colors = Theme.of(context).colorScheme;
    return Material(
      key: AdaptiveRegionStack.keyFor('column'),
      color: colors.surface,
      child: Stack(
        children: [
          Positioned.fill(
            child: AdaptiveRegionStack(
              layout: layout,
              builders: {
                if (!layout.controlsInline)
                  'controlsColumn': (context, region) =>
                      ColoredBox(color: colors.surface),
                'folderCap': _buildCap,
                'filmstrip': _buildFilmstrip,
                'counter': _buildCounter,
                'columnFooter': (context, region) => const SizedBox.shrink(),
                for (final action in GalleryAction.values)
                  'columnFooter.${action.name}': (context, region) =>
                      GalleryActionButton(
                        surface: widget.surface,
                        action: action,
                        size: layout.buttonSize,
                      ),
              },
            ),
          ),
          // Drag handle: a full-height hit strip at the column's right edge
          // (mockup `.handle`), reporting raw deltas upward.
          ColumnResizeHandle(
            axis: layout.strip.axis,
            hitWidth: GalleryGeometryTokens.handleHitWidth,
            onWidthDelta: widget.onWidthDelta,
            child: _buildGrip(context),
          ),
        ],
      ),
    );
  }

  // The grip is right-aligned with a 2px inset so the hit band can be wider
  // than the painted line.
  Widget _buildGrip(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.only(
          right: GalleryGeometryTokens.gripRightInset,
        ),
        child: MouseRegion(
          cursor: SystemMouseCursors.resizeColumn,
          child: Container(
            key: const ValueKey<String>('gallery-grip'),
            width: GalleryGeometryTokens.gripWidth,
            height: GalleryGeometryTokens.gripHeight,
            color: colors.outline,
          ),
        ),
      ),
    );
  }

  // --- Header text: the 'FOLDER' cap, at the layout's meta size. ---
  Widget _buildCap(BuildContext context, LayoutRegion region) {
    return Center(
      child: Text(
        region.text!,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.visible,
        style: TextStyle(
          fontSize: region.fontSize,
          letterSpacing:
              GalleryGeometryTokens.capRestingLetterSpacingEm *
              region.fontSize!,
          fontWeight: FontWeight.w500,
          color: GalleryPalette.of(context).textFaint,
        ),
      ),
    );
  }

  // --- Footer text: "$index / $total", the one piece of state that has to
  // survive at the narrowest strip. ---
  Widget _buildCounter(BuildContext context, LayoutRegion region) {
    final identity = widget.surface.identity;
    final index = identity?.indexInFolder ?? 0;
    final total = identity?.folderCount ?? 0;
    final showsIndex = index != 0 || total != 0;
    return Center(
      child: Text(
        showsIndex ? '$index / $total' : '',
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.visible,
        style: TextStyle(
          fontSize: region.fontSize,
          letterSpacing:
              GalleryGeometryTokens.plateRestingLetterSpacingEm *
              region.fontSize!,
          fontFeatures: const [FontFeature.tabularFigures()],
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  // --- The filmstrip: rows of chips scrolled inside the filmstrip region. ---
  Widget _buildFilmstrip(BuildContext context, LayoutRegion region) {
    final layout = widget.layout;
    final background = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainer,
    );
    final rowPitch = _rowPitchOf(layout);
    if (rowPitch == null) return background;
    final strip = widget.surface.strip;
    final items = strip.items;
    final columns = layout.strip.columns;
    final rowCount = (items.length + columns - 1) ~/ columns;
    final contentWidth =
        columns * layout.strip.chipWidth + (columns - 1) * layout.strip.gap;
    final edgeExtra = (region.rect.width - contentWidth) / 2;
    return ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainer,
      child: RepaintBoundary(
        child: ListView.builder(
          controller: _scrollController,
          padding: EdgeInsets.only(top: layout.strip.padding),
          // Makes the row pitch a fact rather than an approximation: the
          // visible-range math and followSelection compute row positions
          // from it.
          itemExtent: rowPitch,
          itemCount: rowCount,
          itemBuilder: (context, row) {
            noteBuiltIndex(row);
            return Row(
              children: [
                for (var column = 0; column < columns; column++)
                  _buildCell(context, items, row, column, edgeExtra: edgeExtra),
              ],
            );
          },
        ),
      ),
    );
  }

  /// One tap cell: the chip plus half a gap on each inner side, extended to
  /// the strip edge on the outer sides and down to the next row. The chip sits
  /// at the cell's top, so row `r` starts at `padding + r * pitch`.
  Widget _buildCell(
    BuildContext context,
    List<PhotoItem> items,
    int row,
    int column, {
    required double edgeExtra,
  }) {
    final layout = widget.layout;
    final columns = layout.strip.columns;
    final index = row * columns + column;
    final halfGap = layout.strip.gap / 2;
    final padding = EdgeInsets.only(
      left: column == 0 ? edgeExtra : halfGap,
      right: column == columns - 1 ? edgeExtra : halfGap,
    );
    final strip = widget.surface.strip;
    return SizedBox(
      width:
          layout.strip.chipWidth +
          (column == 0 ? edgeExtra : halfGap) +
          (column == columns - 1 ? edgeExtra : halfGap),
      child: index >= items.length
          ? null
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => strip.onSelect(items[index].id),
              child: Padding(
                padding: padding,
                child: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    key: row < layout.strip.rows
                        ? ValueKey<String>('layout.chip.$row.$column')
                        : null,
                    width: layout.strip.chipWidth,
                    height: layout.strip.chipHeight,
                    child: GalleryChip(
                      strip: strip,
                      item: items[index],
                      selected: items[index].id == strip.selectedId,
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}

/// One filmstrip chip: the thumbnail filling its parent box (cover, constant
/// bitmap request), the selection border and the status dot. No tap handling;
/// the caller owns the tap cell.
class GalleryChip extends StatelessWidget {
  const GalleryChip({
    super.key,
    required this.strip,
    required this.item,
    required this.selected,
  });

  final PhotoStripModel strip;
  final PhotoItem item;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    const decodeHeight = kSidebarThumbnailLongEdge / referencePhotoAspect;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(GalleryGeometryTokens.chipRadius),
        // Selected: 2px primary outline; unselected: 1px outlineVariant.
        border: Border.all(
          color: selected ? colors.primary : colors.outlineVariant,
          width: selected
              ? GalleryGeometryTokens.chipSelectedBorderWidth
              : GalleryGeometryTokens.chipBorderWidth,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          // One constant bitmap request scaled to fill the chip: resizing
          // re-lays-out but never re-decodes, and the chip never exceeds the
          // source, so the picture is only ever scaled DOWN. `cover` keeps
          // the 3:2 framing exact.
          Positioned.fill(
            child: FittedBox(
              fit: BoxFit.cover,
              clipBehavior: Clip.hardEdge,
              child: SizedBox(
                width: kSidebarThumbnailLongEdge.toDouble(),
                height: decodeHeight,
                child: StripTile(
                  strip: strip,
                  id: item.id,
                  builder: (context, payload) => PhotoThumbnail(
                    payload: payload,
                    width: kSidebarThumbnailLongEdge.toDouble(),
                    height: decodeHeight,
                    borderRadius: 0,
                  ),
                ),
              ),
            ),
          ),
          if (item.status != PhotoStatus.unmarked)
            Positioned(
              left: GalleryGeometryTokens.chipDotInset,
              bottom: GalleryGeometryTokens.chipDotInset,
              child: _statusDot(context, colors),
            ),
        ],
      ),
    );
  }

  Widget _statusDot(BuildContext context, ColorScheme colors) {
    final color = switch (item.status) {
      PhotoStatus.starred => GalleryPalette.of(context).star,
      PhotoStatus.trashed => colors.error.withValues(alpha: 0.8),
      PhotoStatus.unmarked => colors.outlineVariant,
    };
    return Container(
      width: GalleryGeometryTokens.chipDotSize,
      height: GalleryGeometryTokens.chipDotSize,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

/// The four footer entry points of the gallery chrome.
enum GalleryAction { star, trash, openFolder, menu }

/// One round action button of [size] (48 on touch input) with a glyph at half
/// its size: `onSurfaceVariant` idle, `onSurface` on hover over a
/// `surfaceContainer` hover fill. The glyphs read the SAME
/// `surface.identity?.status` the chip dot reads; a null identity idles both.
/// [GalleryAction.menu] is the surface's own menu widget, centred.
class GalleryActionButton extends StatelessWidget {
  const GalleryActionButton({
    super.key,
    required this.surface,
    required this.action,
    required this.size,
  });

  final MainSurface surface;
  final GalleryAction action;
  final double size;

  @override
  Widget build(BuildContext context) {
    final status = surface.identity?.status;
    final actions = surface.actions;
    switch (action) {
      case GalleryAction.star:
        final isStarred = status == PhotoStatus.starred;
        return _markButton(
          context: context,
          icon: isStarred ? Icons.star : Icons.star_border,
          iconColor: isStarred ? GalleryPalette.of(context).star : null,
          tooltip: 'Star (S)',
          onPressed: actions.onStar,
        );
      case GalleryAction.trash:
        // Right-click toggles recycle mode; left keeps its "mark this photo"
        // meaning. The four-icon matrix and the two tooltip strings are the
        // ones of `photo_action_bar.dart`.
        final isTrashed = status == PhotoStatus.trashed;
        return GestureDetector(
          key: const ValueKey<String>('gallery-trash'),
          onSecondaryTap: actions.onToggleRecycleMode,
          child: _markButton(
            context: context,
            icon: actions.recycleMode
                ? (isTrashed
                      ? Icons.restore_from_trash
                      : Icons.restore_from_trash_outlined)
                : (isTrashed ? Icons.delete : Icons.delete_outline),
            iconColor: isTrashed ? Colors.red : null,
            tooltip: actions.recycleMode
                ? 'Recycle (X) — right-click or R: switch to direct delete'
                : 'Trash (X) — right-click or R: switch to recycle mode',
            onPressed: actions.onTrash,
          ),
        );
      case GalleryAction.openFolder:
        return _markButton(
          context: context,
          icon: Icons.folder_open,
          tooltip: 'Open Folder',
          onPressed: actions.onOpenFolder,
        );
      case GalleryAction.menu:
        return Center(child: actions.menu);
    }
  }

  Widget _markButton({
    required BuildContext context,
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    Color? iconColor,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: IconButton(
        icon: Icon(icon, size: size * _markIconToButtonRatio, color: iconColor),
        tooltip: tooltip,
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        style: ButtonStyle(
          fixedSize: WidgetStatePropertyAll(Size.square(size)),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(
                GalleryGeometryTokens.markButtonRadius,
              ),
            ),
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.hovered)
                ? colors.onSurface
                : colors.onSurfaceVariant,
          ),
          overlayColor: WidgetStatePropertyAll(colors.surfaceContainer),
        ),
      ),
    );
  }
}

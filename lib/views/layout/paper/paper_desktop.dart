import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/anchored_scroll.dart';
import '../common/exif_caption.dart';
import '../common/gutter_scaffold.dart';
import '../common/layout_geometry.dart';
import '../common/photo_thumbnail.dart';
import '../common/resizable_column.dart';
import '../common/visible_range_reporter.dart';
import '../main_surface.dart';
import 'paper_geometry.dart';
import 'paper_palette.dart';

/// Test key on the width-readout badge shown while a drag is in flight
/// (mockup `.widthbadge`).
const ValueKey<String> kPaperWidthBadgeKey = ValueKey<String>(
  'paper.width.badge',
);

/// The `.overcount` readout (progress + starred) drawn bottom-right over the
/// photo. Declared here so tests can locate it by key.
const ValueKey<String> kPaperOverCountKey = ValueKey<String>('paper.overcount');

/// Icon glyph size as a fraction of the button's square.
const double _iconSizeFraction = 0.5;

/// Width badge corner radius as a fraction of the badge height.
const double _badgeRadiusFraction = 0.36;

/// Mockup `text-shadow:0 1px 4px rgba(0,0,0,.5)` — carried by both the caption
/// and the over-count, which float directly on the photograph.
const List<Shadow> _overShadows = <Shadow>[
  Shadow(color: Color(0x80000000), blurRadius: 4, offset: Offset(0, 1)),
];

/// The desktop (column mode) arrangement of the `paper` theme. Every region is
/// placed by `computeLayout`; this surface holds no hand-written offsets.
///
/// USER RULING R-2 (docs/logs/2026-09-03/theme-parity-contract.md): the gutter
/// and the preview each own their own width, so widening the gutter shrinks the
/// preview. The layout's `viewport` region already starts where the column ends.
class PaperDesktopSurface extends StatefulWidget {
  const PaperDesktopSurface({
    super.key,
    required this.surface,
    required this.geometry,
  });

  final MainSurface surface;
  final LayoutGeometry geometry;

  @override
  State<PaperDesktopSurface> createState() => _PaperDesktopSurfaceState();
}

class _PaperDesktopSurfaceState extends State<PaperDesktopSurface>
    with StripSizeDrag<PaperDesktopSurface> {
  @override
  Widget build(BuildContext context) {
    final surface = widget.surface;
    final geometry = widget.geometry;
    final layout = computeLayout(
      paperGeometryParameters,
      logicalWidth: geometry.logicalWidth,
      logicalHeight: geometry.logicalHeight,
      devicePixelRatio: geometry.devicePixelRatio,
      inputKind: geometry.inputKind,
      thumbnailSourceLongEdge: kSidebarThumbnailLongEdge,
      columnWidth: draggedStripSize,
    );
    void resize(double delta) => onStripSizeDelta(delta, layout);

    return GutterScaffold(
      axis: layout.strip.axis,
      columnWidth: layout.columnWidth,
      columnRect: _rectOf(layout['column']),
      viewportRect: _rectOf(layout['viewport']),
      viewport: surface.viewport,
      columnSlotKey: AdaptiveRegionStack.keyFor('column'),
      onWidthDelta: resize,
      column: ColoredBox(
        color: Theme.of(context).colorScheme.surface,
        child: const SizedBox.expand(),
      ),
      outerHandleHitWidth: layout.spacing.space1,
      overlaysAboveColumn: [
        AdaptiveRegionStack(
          layout: layout,
          builders: {
            if (layout.has('controlsColumn'))
              'controlsColumn': (context, region) => ColoredBox(
                color: Theme.of(context).colorScheme.surface,
                child: const SizedBox.expand(),
              ),
            'columnHeader': (context, region) => const SizedBox.expand(),
            'columnHeader.openFolder': (context, region) =>
                _openFolderButton(layout),
            'columnHeader.menu': (context, region) =>
                Center(child: surface.actions.menu),
            'columnFooter': (context, region) => DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: Theme.of(context).colorScheme.outlineVariant,
                    width:
                        PaperGeometryTokens.ruleHeight *
                        layout.sizeClass.chromeScale,
                  ),
                ),
              ),
            ),
            'columnFooter.star': (context, region) => _starButton(layout),
            'columnFooter.trash': (context, region) => _trashButton(layout),
            'counter': (context, region) => _counterText(context, region),
            'filmstrip': (context, region) =>
                _PaperFilmstrip(surface: surface, layout: layout),
            'caption': (context, region) => _caption(layout),
            'cornerText': (context, region) => _overCount(region),
            'statusToast': (context, region) =>
                Center(child: surface.statusOverlay),
            'widthBadge': (context, region) =>
                _widthBadge(context, region, layout),
          },
        ),
        // Above the region overlay: the opaque controls column would cover a
        // handle placed inside the column itself.
        Positioned.fromRect(
          rect: _rectOf(layout['column']),
          child: Stack(
            children: [
              ColumnResizeHandle(
                axis: layout.strip.axis,
                hitWidth: layout.spacing.space1,
                behavior: HitTestBehavior.opaque,
                onWidthDelta: resize,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Rect _rectOf(LayoutRegion region) => Rect.fromLTWH(
    region.rect.x,
    region.rect.y,
    region.rect.width,
    region.rect.height,
  );

  Widget _iconButton(
    AdaptiveLayout layout, {
    required IconData icon,
    required VoidCallback onPressed,
    required String tooltip,
    Color? color,
  }) {
    return IconButton(
      icon: Icon(icon, color: color),
      iconSize: layout.buttonSize * _iconSizeFraction,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tight(Size.square(layout.buttonSize)),
      onPressed: onPressed,
      tooltip: tooltip,
    );
  }

  Widget _openFolderButton(AdaptiveLayout layout) => _iconButton(
    layout,
    icon: Icons.folder_open,
    onPressed: widget.surface.actions.onOpenFolder,
    tooltip: 'Open Folder',
  );

  Widget _starButton(AdaptiveLayout layout) {
    final starred = widget.surface.identity?.status == PhotoStatus.starred;
    return _iconButton(
      layout,
      icon: starred ? Icons.star : Icons.star_border,
      color: starred ? PaperPalette.of(context).star : null,
      onPressed: widget.surface.actions.onStar,
      tooltip: 'Star (S)',
    );
  }

  Widget _trashButton(AdaptiveLayout layout) {
    final actions = widget.surface.actions;
    final trashed = widget.surface.identity?.status == PhotoStatus.trashed;
    return GestureDetector(
      onSecondaryTap: actions.onToggleRecycleMode,
      child: _iconButton(
        layout,
        icon: trashed ? Icons.delete : Icons.delete_outline,
        color: trashed ? Theme.of(context).colorScheme.error : null,
        onPressed: actions.onTrash,
        tooltip: actions.recycleMode
            ? 'Recycle (X) — right-click or R: switch to direct delete'
            : 'Trash (X) — right-click or R: switch to recycle mode',
      ),
    );
  }

  Widget _counterText(BuildContext context, LayoutRegion region) {
    final identity = widget.surface.identity;
    return Center(
      child: Text(
        identity == null
            ? ''
            : '${identity.indexInFolder} / ${identity.folderCount}',
        style: TextStyle(
          fontFamily: 'serif',
          fontSize: region.fontSize,
          color: PaperPalette.of(context).textFaint,
        ),
      ),
    );
  }

  /// R4 EXIF caption, bottom-LEFT over the photo (mockup `.overcap`).
  Widget _caption(AdaptiveLayout layout) {
    final identity = widget.surface.identity;
    final type = layout.type;
    return Align(
      alignment: Alignment.bottomLeft,
      child: ExifCaption(
        fileName: identity?.displayName,
        exif: identity?.exif,
        alignment: CrossAxisAlignment.start,
        variant: ExifCaptionVariant.joined,
        titleFontSize: type.title,
        detailFontSize: type.detail,
        metaFontSize: type.meta,
        titleStyle: TextStyle(
          fontFamily: 'serif',
          fontSize: type.title,
          letterSpacing: 0.01 * type.title,
          color: Colors.white,
          shadows: _overShadows,
        ),
        detailStyle: TextStyle(
          fontSize: type.detail,
          letterSpacing: 0.05 * type.detail,
          color: Colors.white.withValues(alpha: 0.85),
          shadows: _overShadows,
        ),
        detailGap: layout.spacing.space1,
      ),
    );
  }

  /// Mockup `.overcount`: `34 / 212 · 18 starred`, one serif line bottom-right
  /// over the photo. The starred segment is drawn at 0 too, as the mockup does.
  Widget _overCount(LayoutRegion region) {
    final identity = widget.surface.identity;
    if (identity == null) return const SizedBox.shrink();
    return Align(
      alignment: Alignment.centerRight,
      child: Text(
        '${identity.indexInFolder} / ${identity.folderCount}'
        ' · ${identity.starredCount} starred',
        key: kPaperOverCountKey,
        style: TextStyle(
          fontFamily: 'serif',
          fontSize: region.fontSize,
          color: Colors.white.withValues(alpha: 0.85),
          shadows: _overShadows,
        ),
      ),
    );
  }

  /// Width readout while dragging (mockup `.widthbadge`).
  Widget _widthBadge(
    BuildContext context,
    LayoutRegion region,
    AdaptiveLayout layout,
  ) {
    if (!dragActive) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    return IgnorePointer(
      child: Container(
        key: kPaperWidthBadgeKey,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: BorderRadius.circular(
            region.rect.height * _badgeRadiusFraction,
          ),
          boxShadow: const [
            BoxShadow(color: Color(0x33000000), blurRadius: 16),
          ],
        ),
        child: Text(
          '${layout.columnWidth.round()} px',
          style: TextStyle(
            fontSize: layout.type.detail,
            color: colors.primary,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

/// The scrolling chip grid inside the layout's `filmstrip` region. Chips are
/// the layout's size and gap; the first visible rows carry the layout's
/// `layout.chip.<row>.<column>` keys.
class _PaperFilmstrip extends StatefulWidget {
  const _PaperFilmstrip({required this.surface, required this.layout});

  final MainSurface surface;
  final AdaptiveLayout layout;

  @override
  State<_PaperFilmstrip> createState() => _PaperFilmstripState();
}

class _PaperFilmstripState extends State<_PaperFilmstrip>
    with VisibleRangeReporter<_PaperFilmstrip> {
  /// Dragging changes chip size and column count, which re-maps every row under
  /// a fixed offset; the selected row is re-anchored inside the layout pass
  /// (TC-556).
  final AnchoredScrollController _scrollController = AnchoredScrollController();

  StripGeometry get _strip => widget.layout.strip;

  /// One row's pixel pitch: the first chip's tap cell height (chip + row gap,
  /// grown on touch so each cell is at least the touch target).
  double get _rowPitch => widget.layout['chip.0.0'].tapCell!.height;

  @override
  ScrollController? get rangeScrollController => _scrollController;

  @override
  PhotoStripModel get rangeStrip => widget.surface.strip;

  @override
  int get rangeColumns => _strip.columns;

  @override
  double? get rangeRowExtent => _rowPitch;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _PaperFilmstrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    final strip = widget.surface.strip;
    final index = strip.items.indexWhere((item) => item.id == strip.selectedId);
    if (index == -1) return;
    final oldColumns = oldWidget.layout.strip.columns;
    final oldPitch = oldWidget.layout['chip.0.0'].tapCell!.height;
    if (oldColumns == _strip.columns && oldPitch == _rowPitch) return;
    _scrollController.anchorRowByPixelOffset(
      oldRow: index ~/ oldColumns,
      oldRowExtent: oldPitch,
      newRow: () => index ~/ _strip.columns,
      newRowExtent: () => _rowPitch,
    );
  }

  @override
  Widget build(BuildContext context) {
    followSelection(); // keeps the keyboard-selected row inside the strip
    final items = widget.surface.strip.items;
    final strip = _strip;
    final rowCount = (items.length + strip.columns - 1) ~/ strip.columns;
    return RepaintBoundary(
      child: ListView.builder(
        key: const ValueKey<String>('paper-grid'),
        controller: _scrollController,
        padding: EdgeInsets.only(top: strip.padding),
        itemExtent: _rowPitch,
        itemCount: rowCount,
        itemBuilder: (context, row) => Row(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var column = 0; column < strip.columns; column++) ...[
              if (column > 0) SizedBox(width: strip.gap),
              _chipCell(items, row, column),
            ],
          ],
        ),
      ),
    );
  }

  Widget _chipCell(List<PhotoItem> items, int row, int column) {
    final strip = _strip;
    final index = row * strip.columns + column;
    if (index >= items.length) {
      return SizedBox(width: strip.chipWidth);
    }
    noteBuiltIndex(index);
    final model = widget.surface.strip;
    return GestureDetector(
      key: ValueKey<String>('paper-chip-tap-${items[index].id}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => model.onSelect(items[index].id),
      child: SizedBox(
        width: strip.chipWidth,
        height: _rowPitch,
        child: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            key: row < strip.rows
                ? ValueKey<String>('layout.chip.$row.$column')
                : null,
            width: strip.chipWidth,
            height: strip.chipHeight,
            child: PaperStripChip(item: items[index], strip: model),
          ),
        ),
      ),
    );
  }
}

/// One paper filmstrip chip, filling the box it is given. Shared by the column
/// strip and the portrait bar strip.
class PaperStripChip extends StatelessWidget {
  const PaperStripChip({super.key, required this.item, required this.strip});

  final PhotoItem item;
  final PhotoStripModel strip;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final palette = PaperPalette.of(context);
    return LayoutBuilder(
      builder: (context, constraints) => Container(
        key: ValueKey<String>('paper-chip-${item.id}'),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(
            PaperGeometryTokens.chipCornerRadius,
          ),
          border: item.id == strip.selectedId
              ? Border.all(
                  color: colors.primary,
                  width: PaperGeometryTokens.chipSelectedBorderWidth,
                )
              : null,
          boxShadow: const [
            BoxShadow(
              color: Color(0x1A000000),
              blurRadius: 3,
              offset: Offset(0, 1),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            Positioned.fill(
              child: StripTile(
                strip: strip,
                id: item.id,
                builder: (context, payload) => PhotoThumbnail(
                  payload: payload,
                  width: constraints.maxWidth,
                  height: constraints.maxHeight,
                  borderRadius: 0,
                ),
              ),
            ),
            if (item.status != PhotoStatus.unmarked)
              Positioned(
                right: PaperGeometryTokens.chipStatusDotOffset,
                top: PaperGeometryTokens.chipStatusDotOffset,
                child: Container(
                  width: PaperGeometryTokens.chipStatusDotSize,
                  height: PaperGeometryTokens.chipStatusDotSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: item.status == PhotoStatus.starred
                        ? palette.star
                        : colors.error,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

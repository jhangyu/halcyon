import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/exif_caption.dart';
import '../common/gutter_scaffold.dart';
import '../common/layout_geometry.dart';
import '../common/photo_strip_row.dart';
import '../common/photo_thumbnail.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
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
      columnRect: _rectOf(layout['column']),
      viewportRect: _rectOf(layout['viewport']),
      viewport: PhotoPlacement.fromLayout(
        viewport: layout['viewport'].rect,
        photo: layout['photo'].rect,
        child: surface.viewport,
      ),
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
                PaperOpenFolderButton(layout: layout, actions: surface.actions),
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
            'columnFooter.star': (context, region) => PaperStarButton(
              layout: layout,
              identity: surface.identity,
              actions: surface.actions,
            ),
            'columnFooter.trash': (context, region) => PaperTrashButton(
              layout: layout,
              identity: surface.identity,
              actions: surface.actions,
            ),
            'counter': (context, region) =>
                PaperCounter(region: region, identity: surface.identity),
            'filmstrip': (context, region) => PhotoStripRow(
              strip: surface.strip,
              geometry: PhotoStripRowGeometry.fromLayout(layout),
              chipBuilder: (context, item, selected) =>
                  PaperStripChip(item: item, strip: surface.strip),
            ),
            'caption': (context, region) =>
                PaperCaption(layout: layout, identity: surface.identity),
            'cornerText': (context, region) =>
                PaperOverCount(region: region, identity: surface.identity),
            'statusToast': (context, region) => surface.statusOverlay,
            'widthBadge': (context, region) => PaperWidthBadge(
              region: region,
              layout: layout,
              dragActive: dragActive,
            ),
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
}

/// Width readout while dragging (mockup `.widthbadge`), drawn in the
/// `widthBadge` region. Shared by the column and the portrait bar.
class PaperWidthBadge extends StatelessWidget {
  const PaperWidthBadge({
    super.key,
    required this.region,
    required this.layout,
    required this.dragActive,
  });

  final LayoutRegion region;
  final AdaptiveLayout layout;
  final bool dragActive;

  @override
  Widget build(BuildContext context) {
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

/// Square icon button of the paper chrome, sized by the layout's button size.
/// Shared by the column and the portrait bar.
class PaperIconButton extends StatelessWidget {
  const PaperIconButton({
    super.key,
    required this.layout,
    required this.icon,
    required this.onPressed,
    required this.tooltip,
    this.color,
  });

  final AdaptiveLayout layout;
  final IconData icon;
  final VoidCallback onPressed;
  final String tooltip;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(icon, color: color),
      iconSize: layout.buttonSize * _iconSizeFraction,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tight(Size.square(layout.buttonSize)),
      onPressed: onPressed,
      tooltip: tooltip,
    );
  }
}

class PaperOpenFolderButton extends StatelessWidget {
  const PaperOpenFolderButton({
    super.key,
    required this.layout,
    required this.actions,
  });

  final AdaptiveLayout layout;
  final PhotoActions actions;

  @override
  Widget build(BuildContext context) => PaperIconButton(
    layout: layout,
    icon: Icons.folder_open,
    onPressed: actions.onOpenFolder,
    tooltip: 'Open Folder',
  );
}

class PaperStarButton extends StatelessWidget {
  const PaperStarButton({
    super.key,
    required this.layout,
    required this.identity,
    required this.actions,
  });

  final AdaptiveLayout layout;
  final PhotoIdentity? identity;
  final PhotoActions actions;

  @override
  Widget build(BuildContext context) {
    final starred = identity?.status == PhotoStatus.starred;
    return PaperIconButton(
      layout: layout,
      icon: starred ? Icons.star : Icons.star_border,
      color: starred ? PaperPalette.of(context).star : null,
      onPressed: actions.onStar,
      tooltip: 'Star (S)',
    );
  }
}

class PaperTrashButton extends StatelessWidget {
  const PaperTrashButton({
    super.key,
    required this.layout,
    required this.identity,
    required this.actions,
  });

  final AdaptiveLayout layout;
  final PhotoIdentity? identity;
  final PhotoActions actions;

  @override
  Widget build(BuildContext context) {
    final trashed = identity?.status == PhotoStatus.trashed;
    return GestureDetector(
      onSecondaryTap: actions.onToggleRecycleMode,
      child: PaperIconButton(
        layout: layout,
        icon: trashed ? Icons.delete : Icons.delete_outline,
        color: trashed ? Theme.of(context).colorScheme.error : null,
        onPressed: actions.onTrash,
        tooltip: actions.recycleMode
            ? 'Recycle (X) — right-click or R: switch to direct delete'
            : 'Trash (X) — right-click or R: switch to recycle mode',
      ),
    );
  }
}

/// The `n / total` progress counter in the `counter` region: one line.
class PaperCounter extends StatelessWidget {
  const PaperCounter({super.key, required this.region, required this.identity});

  final LayoutRegion region;
  final PhotoIdentity? identity;

  @override
  Widget build(BuildContext context) {
    final identity = this.identity;
    return Center(
      child: Text(
        identity == null
            ? ''
            : '${identity.indexInFolder} / ${identity.folderCount}',
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontFamily: 'serif',
          fontSize: region.fontSize,
          color: PaperPalette.of(context).textFaint,
        ),
      ),
    );
  }
}

/// R4 EXIF caption, bottom-LEFT over the photo (mockup `.overcap`).
class PaperCaption extends StatelessWidget {
  const PaperCaption({super.key, required this.layout, required this.identity});

  final AdaptiveLayout layout;
  final PhotoIdentity? identity;

  @override
  Widget build(BuildContext context) {
    final type = layout.type;
    return Align(
      alignment: Alignment.bottomLeft,
      child: ExifCaption(
        fileName: identity?.displayName,
        exif: identity?.exif,
        alignment: CrossAxisAlignment.start,
        variant: ExifCaptionVariant.joined,
        captionRegion: layout['caption'],
        titleStyle: TextStyle(
          fontFamily: 'serif',
          letterSpacing: 0.01 * type.title,
          color: Colors.white,
          shadows: _overShadows,
        ),
        detailStyle: TextStyle(
          letterSpacing: 0.05 * type.detail,
          color: Colors.white.withValues(alpha: 0.85),
          shadows: _overShadows,
        ),
      ),
    );
  }
}

/// Mockup `.overcount`: `34 / 212 · 18 starred`, one serif line bottom-right
/// over the photo. The starred segment is drawn at 0 too, as the mockup does.
class PaperOverCount extends StatelessWidget {
  const PaperOverCount({
    super.key,
    required this.region,
    required this.identity,
  });

  final LayoutRegion region;
  final PhotoIdentity? identity;

  @override
  Widget build(BuildContext context) {
    final identity = this.identity;
    if (identity == null) return const SizedBox.shrink();
    return Align(
      alignment: Alignment.centerRight,
      child: Text(
        '${identity.indexInFolder} / ${identity.folderCount}'
        ' · ${identity.starredCount} starred',
        key: kPaperOverCountKey,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontFamily: 'serif',
          fontSize: region.fontSize,
          color: Colors.white.withValues(alpha: 0.85),
          shadows: _overShadows,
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

import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/exif_caption.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_strip_row.dart';
import '../common/photo_thumbnail.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
import '../layout_theme.dart' show LayoutGeometryScope;
import '../main_surface.dart';
import 'darkroom_column.dart' show DarkroomRailButton;
import 'darkroom_geometry.dart';
import 'darkroom_mobile_empty_state.dart';
import 'darkroom_options_button.dart';
import 'darkroom_palette.dart';

/// `.vkey` — the keyboard hint drawn beside the verdict marks.
const String kDarkroomVerdictKeyHint = 'S · X';

/// The `darkroom` theme's portrait arrangement: the photo above a persistent
/// bottom bar (ruling T5). Every rectangle comes from [computeLayout] and is
/// placed by [AdaptiveRegionStack]; the surface holds no size, inset or gap of
/// its own.
///
/// The bar is the column turned on its side: a strip row of chips (the picture
/// row) and a controls row (open folder, menu, options). Star and trash float
/// over the photo, as in the column mode. The bar is resized by dragging its
/// top edge.
class DarkroomMobileSurface extends StatefulWidget {
  const DarkroomMobileSurface({super.key, required this.surface});

  final MainSurface surface;

  @override
  State<DarkroomMobileSurface> createState() => _DarkroomMobileSurfaceState();
}

class _DarkroomMobileSurfaceState extends State<DarkroomMobileSurface>
    with StripSizeDrag<DarkroomMobileSurface> {
  @override
  Widget build(BuildContext context) {
    final geometry = LayoutGeometryScope.of(context);
    final layout = computeLayout(
      darkroomGeometryParameters,
      logicalWidth: geometry.logicalWidth,
      logicalHeight: geometry.logicalHeight,
      devicePixelRatio: geometry.devicePixelRatio,
      inputKind: geometry.inputKind,
      thumbnailSourceLongEdge: kSidebarThumbnailLongEdge,
      columnWidth: draggedStripSize,
    );
    final palette = DarkroomPalette.of(context);
    final colors = Theme.of(context).colorScheme;
    return AdaptiveRegionStack(
      layout: layout,
      builders: {
        'viewport': (context, region) => PhotoPlacement.fromLayout(
          viewport: region.rect,
          photo: layout['photo'].rect,
          child: _buildViewport(palette),
        ),
        'bar': (context, region) => _buildBar(layout, colors),
        'stripRow': _structural,
        // Absent when the controls sit inline in the strip row (wide portrait).
        if (layout.has('controlsRow')) 'controlsRow': _structural,
        'filmstrip': (context, region) => _buildFilmstrip(layout, palette),
        'columnHeader': _structural,
        'columnHeader.openFolder': (context, region) => DarkroomRailButton(
          icon: Icons.folder_open,
          tooltip: 'Open Folder',
          onPressed: widget.surface.actions.onOpenFolder,
          size: region.rect.width,
        ),
        'columnHeader.menu': (context, region) =>
            SizedBox.expand(child: widget.surface.actions.menu),
        'columnFooter': _structural,
        'columnFooter.options': (context, region) => DarkroomOptionsButton(size: region.rect.width),
        'caption': (context, region) => _buildCaption(layout, palette),
        'cornerText': (context, region) => _buildCornerText(layout, palette),
        // Present once the theme table enables the progress line.
        if (layout.has('cornerProgress'))
          'cornerProgress': (context, region) =>
              _buildCornerProgress(region, palette),
        'verdict': _structural,
        'verdict.star': (context, region) =>
            _buildStarButton(region, palette, colors),
        'verdict.trash': (context, region) =>
            _buildTrashButton(region, palette, colors),
        if (layout.has('verdict.keyHint'))
          'verdict.keyHint': (context, region) =>
              _buildKeyHint(region, palette),
        'statusToast': (context, region) =>
            Align(child: widget.surface.statusOverlay),
        'widthBadge': (context, region) =>
            _buildWidthBadge(layout, palette, colors),
      },
    );
  }

  /// A region whose rectangle is drawn by its children (or by nothing): it
  /// exists as a keyed widget so the layout and the widget tree match one to
  /// one.
  Widget _structural(BuildContext context, LayoutRegion region) =>
      const SizedBox.expand();

  Widget _buildViewport(DarkroomPalette palette) {
    final surface = widget.surface;
    return ColoredBox(
      color: palette.stage,
      child: DecodeSizeFreeze(
        frozen: dragActive,
        child: surface.strip.items.isEmpty
            ? const DarkroomMobileEmptyState()
            : surface.viewport,
      ),
    );
  }

  Widget _buildBar(AdaptiveLayout layout, ColorScheme colors) {
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surface,
            border: Border(top: BorderSide(color: colors.outlineVariant)),
          ),
        ),
        ColumnResizeHandle(
          axis: layout.strip.axis,
          hitWidth: DarkroomGeometryTokens.handleHitWidth,
          onWidthDelta: (delta) => onStripSizeDelta(delta, layout),
        ),
      ],
    );
  }

  Widget _buildFilmstrip(AdaptiveLayout layout, DarkroomPalette palette) {
    final strip = widget.surface.strip;
    if (strip.items.isEmpty) return const SizedBox.expand();
    final colors = Theme.of(context).colorScheme;
    return PhotoStripRow(
      strip: strip,
      geometry: PhotoStripRowGeometry.fromLayout(layout),
      listKey: const ValueKey<String>('darkroom-mobile-tiles'),
      chipBuilder: (context, item, isSelected) =>
          _buildChip(item, isSelected, strip, palette, colors),
    );
  }

  Widget _buildStarButton(
    LayoutRegion region,
    DarkroomPalette palette,
    ColorScheme colors,
  ) {
    final isStarred = widget.surface.identity?.status == PhotoStatus.starred;
    return _verdictButton(
      region,
      colors: colors,
      icon: isStarred ? Icons.star : Icons.star_border,
      iconColor: isStarred ? palette.star : colors.onSurfaceVariant,
      tooltip: 'Star',
      onPressed: widget.surface.actions.onStar,
    );
  }

  Widget _buildTrashButton(
    LayoutRegion region,
    DarkroomPalette palette,
    ColorScheme colors,
  ) {
    final actions = widget.surface.actions;
    final isTrashed = widget.surface.identity?.status == PhotoStatus.trashed;
    return GestureDetector(
      key: const ValueKey<String>('darkroom-mobile-trash'),
      onSecondaryTap: actions.onToggleRecycleMode,
      onLongPress: actions.onToggleRecycleMode,
      child: _verdictButton(
        region,
        colors: colors,
        icon: actions.recycleMode
            ? (isTrashed
                  ? Icons.restore_from_trash
                  : Icons.restore_from_trash_outlined)
            : (isTrashed ? Icons.delete : Icons.delete_outline),
        iconColor: isTrashed ? colors.error : colors.onSurfaceVariant,
        tooltip: actions.recycleMode ? 'Recycle' : 'Trash',
        onPressed: actions.onTrash,
      ),
    );
  }

  /// A star or trash button over the photo: the column mode's verdict button
  /// (veil fill, line border), sized to its region.
  Widget _verdictButton(
    LayoutRegion region, {
    required ColorScheme colors,
    required IconData icon,
    required Color iconColor,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: IconButton(
        icon: Icon(
          icon,
          size:
              region.rect.width *
              DarkroomGeometryTokens.verdictIconSize /
              DarkroomGeometryTokens.verdictButtonSize,
          color: iconColor,
        ),
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        style: ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          fixedSize: WidgetStatePropertyAll<Size>(
            Size(region.rect.width, region.rect.height),
          ),
          backgroundColor: WidgetStatePropertyAll<Color>(
            colors.surface.withValues(alpha: 0.72),
          ),
          shape: WidgetStatePropertyAll<OutlinedBorder>(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(
                DarkroomGeometryTokens.verdictButtonRadius,
              ),
              side: BorderSide(color: colors.outlineVariant),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCaption(AdaptiveLayout layout, DarkroomPalette palette) {
    final surface = widget.surface;
    return Align(
      alignment: Alignment.bottomLeft,
      child: DefaultTextStyle(
        style: TextStyle(color: palette.photoInk),
        child: ExifCaption(
          fileName: surface.identity?.displayName,
          exif: surface.identity?.exif,
          alignment: CrossAxisAlignment.start,
          variant: ExifCaptionVariant.joined,
          titleFontSize: layout.type.title,
          detailFontSize: layout.type.detail,
          metaFontSize: layout.type.meta,
          titleStyle: TextStyle(color: palette.photoInk),
          detailStyle: TextStyle(color: palette.photoInkDim),
          detailGap: layout.spacing.space1,
        ),
      ),
    );
  }

  /// The progress line ("37 / 412"), right-aligned above the corner text.
  Widget _buildCornerProgress(LayoutRegion region, DarkroomPalette palette) {
    final identity = widget.surface.identity;
    if (identity == null) return const SizedBox.expand();
    return Align(
      alignment: Alignment.bottomRight,
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '${identity.indexInFolder}',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            TextSpan(text: ' / ${identity.folderCount}'),
          ],
        ),
        maxLines: 1,
        style: TextStyle(
          fontSize: region.fontSize,
          color: palette.photoInk,
          shadows: const <Shadow>[
            Shadow(color: Color(0xCC000000), blurRadius: 4, offset: Offset(0, 1)),
          ],
        ),
      ),
    );
  }

  /// The keyboard hint beside the verdict buttons (pointer input only).
  Widget _buildKeyHint(LayoutRegion region, DarkroomPalette palette) {
    return Center(
      child: Text(
        kDarkroomVerdictKeyHint,
        key: const ValueKey<String>('darkroom-verdict-key-hint'),
        maxLines: 1,
        style: TextStyle(fontSize: region.fontSize, color: palette.textFaint),
      ),
    );
  }

  Widget _buildCornerText(AdaptiveLayout layout, DarkroomPalette palette) {
    final identity = widget.surface.identity;
    if (identity == null) return const SizedBox.expand();
    return Align(
      alignment: Alignment.bottomRight,
      child: Text(
        '★ ${identity.starredCount} · ✕ ${identity.trashedCount}',
        maxLines: 1,
        style: TextStyle(
          fontSize: layout.type.meta,
          color: palette.photoInkDim,
          shadows: const <Shadow>[
            Shadow(color: Color(0xCC000000), blurRadius: 4, offset: Offset(0, 1)),
          ],
        ),
      ),
    );
  }

  Widget _buildWidthBadge(
    AdaptiveLayout layout,
    DarkroomPalette palette,
    ColorScheme colors,
  ) {
    if (!dragActive) return const SizedBox.expand();
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(
          DarkroomGeometryTokens.verdictRadius,
        ),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Center(
        child: Text(
          '${layout.columnWidth.round()}',
          style: TextStyle(
            fontSize: layout.type.meta,
            color: palette.photoInk,
          ),
        ),
      ),
    );
  }

  Widget _buildChip(
    PhotoItem item,
    bool isSelected,
    PhotoStripModel strip,
    DarkroomPalette palette,
    ColorScheme colors,
  ) {
    return DecoratedBox(
      key: ValueKey<String>('darkroom-mobile-tile-${item.id}'),
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(
          DarkroomGeometryTokens.chipBorderRadius,
        ),
        border: isSelected
            ? Border.all(
                color: colors.primary,
                width: DarkroomGeometryTokens.chipSelectedBorderWidth,
              )
            : null,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(
          DarkroomGeometryTokens.chipBorderRadius,
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColorFiltered(
              colorFilter: isSelected
                  ? const ColorFilter.mode(
                      Colors.transparent,
                      BlendMode.multiply,
                    )
                  : ColorFilter.matrix(_desaturateDim),
              child: StripTile(
                strip: strip,
                id: item.id,
                builder: (context, payload) => PhotoThumbnail(
                  payload: payload,
                  width: DarkroomGeometryTokens.chipDecodeEdge,
                  height:
                      DarkroomGeometryTokens.chipDecodeEdge /
                      DarkroomGeometryTokens.chipAspect,
                  borderRadius: 0,
                ),
              ),
            ),
            if (item.status != PhotoStatus.unmarked)
              Positioned(
                right: DarkroomGeometryTokens.chipStatusDotInset,
                top: DarkroomGeometryTokens.chipStatusDotInset,
                child: Container(
                  width: DarkroomGeometryTokens.chipStatusDotSize,
                  height: DarkroomGeometryTokens.chipStatusDotSize,
                  decoration: BoxDecoration(
                    color: item.status == PhotoStatus.starred
                        ? palette.star
                        : colors.error,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// A saturate(.68) brightness(.78) approximation for the unselected tiles
// (mockup `.th{filter:saturate(.68) brightness(.78)}`), as a 4x5 color matrix.
const List<double> _desaturateDim = <double>[
  0.62,
  0.24,
  0.10,
  0,
  0,
  0.17,
  0.68,
  0.10,
  0,
  0,
  0.17,
  0.24,
  0.55,
  0,
  0,
  0,
  0,
  0,
  1,
  0,
];

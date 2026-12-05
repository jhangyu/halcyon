import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart'
    show kSidebarThumbnailLongEdge;
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_strip_row.dart';
import '../common/photo_thumbnail.dart';
import '../gallery/gallery_palette.dart';
import '../main_surface.dart';
import 'gallery_geometry.dart';

/// Icon size as a fraction of the button it sits in (17 in a 34 button).
const double _markIconToButtonRatio = 0.5;

/// Footer top hairline width at chrome scale 1.
const double _footerHairlineBaseWidth = 1;

/// The `gallery` theme's filmstrip column (column mode).
///
/// Every rectangle comes from [layout] (`computeLayout`): the column is drawn
/// by one [AdaptiveRegionStack], each region keyed `layout.<regionName>`. The
/// chips are drawn by the shared [PhotoStripRow] in the `filmstrip` region;
/// the chip never exceeds the thumbnail source (the module's cap), so the
/// bitmap request stays the constant [kSidebarThumbnailLongEdge].
///
/// Presentational only: every behaviour arrives as a [MainSurface] with its
/// behaviours already resolved (the layout-seam contract — this widget never
/// reads the app-state singleton).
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

class _GalleryColumnState extends State<GalleryColumn> {
  @override
  Widget build(BuildContext context) {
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
                'folderCap': (context, region) =>
                    GalleryFolderCap(region: region),
                'filmstrip': _buildFilmstrip,
                'counter': (context, region) =>
                    GalleryCounter(surface: widget.surface, region: region),
                'columnFooter': _buildFooter,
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

  // --- The filmstrip: the shared strip, placed in the filmstrip region. ---
  Widget _buildFilmstrip(BuildContext context, LayoutRegion region) {
    final strip = widget.surface.strip;
    return ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainer,
      child: RepaintBoundary(
        child: PhotoStripRow(
          strip: strip,
          geometry: PhotoStripRowGeometry.fromLayout(widget.layout),
          chipBuilder: (context, item, selected) =>
              GalleryChip(strip: strip, item: item, selected: selected),
        ),
      ),
    );
  }

  /// The footer's top hairline, `outlineVariant`, [_footerHairlineBaseWidth]
  /// scaled by the layout's chrome scale.
  Widget _buildFooter(BuildContext context, LayoutRegion region) {
    return Align(
      alignment: Alignment.topCenter,
      child: SizedBox(
        height: _footerHairlineBaseWidth * widget.layout.sizeClass.chromeScale,
        width: double.infinity,
        child: ColoredBox(color: Theme.of(context).colorScheme.outlineVariant),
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

/// The 'FOLDER' cap at the layout's meta size: one line, tracked, scaled down
/// when the region is narrower than the tracked text so it never leaves the
/// strip.
class GalleryFolderCap extends StatelessWidget {
  const GalleryFolderCap({super.key, required this.region});

  final LayoutRegion region;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          region.text!,
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            fontSize: region.fontSize,
            letterSpacing:
                GalleryGeometryTokens.capRestingLetterSpacingEm *
                region.fontSize!,
            fontWeight: FontWeight.w500,
            color: GalleryPalette.of(context).textFaint,
          ),
        ),
      ),
    );
  }
}

/// "$index / $total", the one piece of state that has to survive at the
/// narrowest strip: one line, tracked, scaled down to fit its region.
class GalleryCounter extends StatelessWidget {
  const GalleryCounter({
    super.key,
    required this.surface,
    required this.region,
  });

  final MainSurface surface;
  final LayoutRegion region;

  @override
  Widget build(BuildContext context) {
    final identity = surface.identity;
    final index = identity?.indexInFolder ?? 0;
    final total = identity?.folderCount ?? 0;
    final showsIndex = index != 0 || total != 0;
    return Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          showsIndex ? '$index / $total' : '',
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            fontSize: region.fontSize,
            letterSpacing:
                GalleryGeometryTokens.plateRestingLetterSpacingEm *
                region.fontSize!,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

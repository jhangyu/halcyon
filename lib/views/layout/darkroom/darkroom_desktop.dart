import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/exif_caption.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
import '../layout_theme.dart';
import '../main_surface.dart';
import 'darkroom_column.dart';
import 'darkroom_geometry.dart';
import 'darkroom_options_button.dart';
import 'darkroom_palette.dart';

/// Key on the marked-count text at the photo's bottom-right corner
/// (region `cornerText`). The widget tests locate the counter by it.
const ValueKey<String> kDarkroomCounterKey = ValueKey<String>(
  'darkroom.counter',
);

/// The desktop (column mode) arrangement of the `darkroom` theme. Every region
/// is placed by `computeLayout`; this surface holds no hand-written offsets.
///
/// USER RULING R-2 (2026-09-03, `docs/logs/2026-09-03/theme-parity-contract.md`)
/// SUPERSEDES the mockup's R8 float-over model: the picture column and the
/// photo each own their width and PARTITION the window. Widening the column
/// shrinks the photo; the two never overlap at any width in the drag range.
///
/// Because the viewport reflows on every drag frame, its reported decode target
/// would change every frame too. The viewport is therefore wrapped in
/// [DecodeSizeFreeze] carrying [StripSizeDrag.dragActive]: layout
/// reflows, but [PhotoViewport] keeps reporting and decoding at the last
/// settled size until the drag stalls. Same mechanism, same reason, as
/// `GalleryDesktopSurface`.
///
/// Rule (b): on a short touch window with too few chips the layout adds a
/// `controlsColumn` beside the strip; the same region builders draw the buttons
/// there, so this surface needs no second code path.
class DarkroomDesktopSurface extends StatefulWidget {
  const DarkroomDesktopSurface({super.key, required this.surface});

  final MainSurface surface;

  @override
  State<DarkroomDesktopSurface> createState() => _DarkroomDesktopSurfaceState();
}

class _DarkroomDesktopSurfaceState extends State<DarkroomDesktopSurface>
    with StripSizeDrag<DarkroomDesktopSurface> {
  @override
  Widget build(BuildContext context) {
    final surface = widget.surface;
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
    void resize(double delta) => onStripSizeDelta(delta, layout);

    return GutterScaffold(
      axis: layout.strip.axis,
      columnRect: _rectOf(layout['column']),
      viewportRect: _rectOf(layout['viewport']),
      viewport: PhotoPlacement.fromLayout(
        viewport: layout['viewport'].rect,
        photo: layout['photo'].rect,
        child: DecodeSizeFreeze(frozen: dragActive, child: surface.viewport),
      ),
      columnSlotKey: AdaptiveRegionStack.keyFor('column'),
      onWidthDelta: resize,
      column: DarkroomColumn(layout: layout),
      overlaysAboveColumn: [
        AdaptiveRegionStack(
          layout: layout,
          builders: {
            if (layout.has('controlsColumn'))
              'controlsColumn': (context, region) => const SizedBox.expand(),
            'columnHeader': (context, region) =>
                _railDivider(context, layout, Alignment.bottomCenter),
            'columnHeader.openFolder': (context, region) => DarkroomRailButton(
              key: const ValueKey<String>('darkroom-rail-open-folder'),
              icon: Icons.folder_open,
              tooltip: 'Open Folder',
              onPressed: surface.actions.onOpenFolder,
              size: layout.buttonSize,
            ),
            // `actions.menu` is a common-owned widget whose own button enforces
            // Material's 48x48 minimum; the region's tight box constrains it.
            'columnHeader.menu': (context, region) => surface.actions.menu,
            'filmstrip': (context, region) =>
                DarkroomFilmstrip(surface: surface, layout: layout),
            'columnFooter': (context, region) =>
                _railDivider(context, layout, Alignment.topCenter),
            'columnFooter.options': (context, region) =>
                DarkroomOptionsButton(size: layout.buttonSize),
            'caption': (context, region) => DarkroomCaption(
              layout: layout,
              identity: widget.surface.identity,
            ),
            'cornerText': (context, region) => DarkroomMarksCounter(
              region: region,
              identity: widget.surface.identity,
            ),
            'cornerProgress': (context, region) => DarkroomProgressCounter(
              region: region,
              identity: widget.surface.identity,
            ),
            'verdict': (context, region) => const DarkroomVerdictFrame(),
            'verdict.star': (context, region) => DarkroomStarButton(
              status: widget.surface.identity?.status,
              onPressed: widget.surface.actions.onStar,
              size: layout.buttonSize,
            ),
            'verdict.trash': (context, region) => DarkroomTrashButton(
              status: widget.surface.identity?.status,
              actions: widget.surface.actions,
              size: layout.buttonSize,
            ),
            if (layout.has('verdict.keyHint'))
              'verdict.keyHint': (context, region) => DarkroomKeyHint(
                region: region,
                chromeScale: layout.sizeClass.chromeScale,
              ),
            'statusToast': (context, region) => surface.statusOverlay,
            'widthBadge': (context, region) => dragActive
                ? DarkroomWidthBadge(
                    columnWidth: layout.columnWidth,
                    fontSize: layout.type.detail,
                  )
                : const SizedBox.shrink(),
          },
        ),
        // Above the filmstrip, which spans the column's right edge and would
        // otherwise swallow the grip.
        Positioned.fromRect(
          rect: _rectOf(layout['column']),
          child: Stack(
            children: [
              ColumnResizeHandle(
                axis: layout.strip.axis,
                hitWidth: DarkroomGeometryTokens.handleHitWidth,
                onWidthDelta: resize,
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// `.raildiv`: a hairline inset from both column edges, on the header's
  /// bottom edge or the footer's top edge.
  Widget _railDivider(
    BuildContext context,
    AdaptiveLayout layout,
    Alignment edge,
  ) {
    return Align(
      alignment: edge,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal:
              DarkroomGeometryTokens.railDividerInset *
              layout.sizeClass.chromeScale,
        ),
        child: SizedBox(
          height: DarkroomGeometryTokens.railDividerThickness,
          width: double.infinity,
          child: ColoredBox(
            color: Theme.of(context).colorScheme.outlineVariant
                .withValues(alpha: DarkroomGeometryTokens.railDividerAlpha),
          ),
        ),
      ),
    );
  }

  Rect _rectOf(LayoutRegion region) => Rect.fromLTWH(
    region.rect.x,
    region.rect.y,
    region.rect.width,
    region.rect.height,
  );
}

/// The verdict row's key hint text.
const String kDarkroomVerdictKeyHint = 'S · X';

/// Mockup `.counter .s`: `61 starred · 18 marked`, right-aligned over the
/// photo in region `cornerText`, with the mockup's `text-shadow`. Shared by
/// the column and the bar.
class DarkroomMarksCounter extends StatelessWidget {
  const DarkroomMarksCounter({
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
        '${identity.starredCount} starred · ${identity.trashedCount} marked',
        key: kDarkroomCounterKey,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontSize: region.fontSize,
          color: DarkroomPalette.of(context).photoInkDim,
          shadows: const <Shadow>[
            Shadow(
              color: Color(0xCC000000),
              blurRadius: 4,
              offset: Offset(0, 1),
            ),
          ],
        ),
      ),
    );
  }
}

/// Mockup `.counter`: `<b>37</b> / 412`, right-aligned in region
/// `cornerProgress`, above the tallies. Shared by the column and the bar.
class DarkroomProgressCounter extends StatelessWidget {
  const DarkroomProgressCounter({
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
    final palette = DarkroomPalette.of(context);
    return Align(
      alignment: Alignment.centerRight,
      child: Text.rich(
        maxLines: 1,
        softWrap: false,
        TextSpan(
          children: [
            TextSpan(
              text: '${identity.indexInFolder}',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            TextSpan(text: ' / ${identity.folderCount}'),
          ],
        ),
        style: TextStyle(
          fontSize: region.fontSize,
          letterSpacing:
              DarkroomGeometryTokens.progressTracking * (region.fontSize ?? 0),
          color: palette.photoInk,
          shadows: const <Shadow>[
            Shadow(
              color: Color(0xCC000000),
              blurRadius: 4,
              offset: Offset(0, 1),
            ),
          ],
        ),
      ),
    );
  }
}

/// Mockup `.vsep` and `.vkey`: a hairline at the left edge of region
/// `verdict.keyHint`, then the hint centred in the rest. Shared by the column
/// and the bar.
class DarkroomKeyHint extends StatelessWidget {
  const DarkroomKeyHint({
    super.key,
    required this.region,
    required this.chromeScale,
  });

  final LayoutRegion region;
  final double chromeScale;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final palette = DarkroomPalette.of(context);
    return Row(
      children: [
        SizedBox(
          width: DarkroomGeometryTokens.keyHintSeparatorThickness,
          height: DarkroomGeometryTokens.keyHintSeparatorHeight * chromeScale,
          child: ColoredBox(color: colors.outlineVariant),
        ),
        Expanded(
          child: Center(
            child: Text(
              kDarkroomVerdictKeyHint,
              key: const ValueKey<String>('darkroom-verdict-key-hint'),
              style: TextStyle(
                fontSize: region.fontSize,
                letterSpacing:
                    DarkroomGeometryTokens.keyHintTracking *
                    (region.fontSize ?? 0),
                color: palette.textFaint,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// R4 EXIF caption, floating over the photo at the bottom-left. Shared by the
/// column and the bar.
class DarkroomCaption extends StatelessWidget {
  const DarkroomCaption({
    super.key,
    required this.layout,
    required this.identity,
  });

  final AdaptiveLayout layout;
  final PhotoIdentity? identity;

  @override
  Widget build(BuildContext context) {
    final palette = DarkroomPalette.of(context);
    final type = layout.type;
    return Align(
      alignment: Alignment.bottomLeft,
      child: DefaultTextStyle(
        style: TextStyle(color: palette.photoInk),
        child: ExifCaption(
          fileName: identity?.displayName,
          exif: identity?.exif,
          alignment: CrossAxisAlignment.start,
          variant: ExifCaptionVariant.joined,
          captionRegion: layout['caption'],
          // Mockup `.caption .fn`: letter-spacing .005em.
          titleStyle: TextStyle(
            letterSpacing:
                DarkroomGeometryTokens.captionTitleTracking * type.title,
            color: palette.photoInk,
          ),
          // Mockup `.exifcap`: letter-spacing .01em, --photo-ink-dim.
          detailStyle: TextStyle(
            letterSpacing:
                DarkroomGeometryTokens.captionDetailTracking * type.detail,
            color: palette.photoInkDim,
          ),
        ),
      ),
    );
  }
}

/// The star/trash cluster's `--veil` backdrop, drawn on the `verdict`
/// container; the two buttons are their own regions above it.
class DarkroomVerdictFrame extends StatelessWidget {
  const DarkroomVerdictFrame({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      key: const ValueKey<String>('darkroom-verdict'),
      decoration: BoxDecoration(
        color: colors.surface.withValues(alpha: 0.72), // --veil
        borderRadius: BorderRadius.circular(
          DarkroomGeometryTokens.verdictRadius,
        ),
        border: Border.all(color: colors.outlineVariant), // --line
      ),
    );
  }
}

/// A star or trash button of the verdict cluster, [size] square.
class _DarkroomClusterButton extends StatelessWidget {
  const _DarkroomClusterButton({
    required this.size,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.iconColor,
    this.background,
  });

  final double size;
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final Color? iconColor;
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: IconButton(
        icon: Icon(
          icon,
          size: size * DarkroomGeometryTokens.railIconToButtonRatio,
          color: iconColor ?? colors.onSurfaceVariant,
        ),
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        style: ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          fixedSize: WidgetStatePropertyAll<Size>(Size.square(size)),
          backgroundColor: background == null
              ? null
              : WidgetStatePropertyAll<Color>(background!),
          shape: WidgetStatePropertyAll<OutlinedBorder>(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(
                DarkroomGeometryTokens.verdictButtonRadius,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The verdict cluster's star button, shared by the column and the bar.
class DarkroomStarButton extends StatelessWidget {
  const DarkroomStarButton({
    super.key,
    required this.status,
    required this.onPressed,
    required this.size,
  });

  final PhotoStatus? status;
  final VoidCallback onPressed;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = DarkroomPalette.of(context);
    final isStarred = status == PhotoStatus.starred;
    return _DarkroomClusterButton(
      size: size,
      icon: isStarred ? Icons.star : Icons.star_border,
      iconColor: isStarred ? palette.star : null,
      // `.vb.starred{background:rgba(233,184,76,.14)}`
      background: isStarred ? palette.star.withValues(alpha: 0.14) : null,
      tooltip: 'Star (S)',
      onPressed: onPressed,
    );
  }
}

/// The verdict cluster's trash button, shared by the column and the bar.
/// Right-click or long-press toggles recycle mode.
class DarkroomTrashButton extends StatelessWidget {
  const DarkroomTrashButton({
    super.key,
    required this.status,
    required this.actions,
    required this.size,
  });

  final PhotoStatus? status;
  final PhotoActions actions;
  final double size;

  @override
  Widget build(BuildContext context) {
    final isTrashed = status == PhotoStatus.trashed;
    return GestureDetector(
      key: const ValueKey<String>('darkroom-trash'),
      onSecondaryTap: actions.onToggleRecycleMode,
      onLongPress: actions.onToggleRecycleMode,
      child: _DarkroomClusterButton(
        size: size,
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
  }
}

/// Width readout while dragging (mockup `.widthbadge`): `<w> px` at
/// [fontSize], shared by the column and the bar.
class DarkroomWidthBadge extends StatelessWidget {
  const DarkroomWidthBadge({
    super.key,
    required this.columnWidth,
    required this.fontSize,
  });

  final double columnWidth;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surface.withValues(alpha: 0.72), // --veil
          borderRadius: BorderRadius.circular(
            DarkroomGeometryTokens.verdictRadius,
          ),
          border: Border.all(color: colors.outlineVariant), // --line
        ),
        child: Center(
          child: Text(
            '${columnWidth.round()} px',
            style: TextStyle(
              fontSize: fontSize,
              color: colors.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

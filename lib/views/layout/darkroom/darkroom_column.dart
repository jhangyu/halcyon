import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../common/adaptive_geometry.dart';
import '../common/photo_strip_row.dart';
import '../common/photo_thumbnail.dart';
import '../main_surface.dart';
import 'darkroom_geometry.dart';
import 'darkroom_palette.dart';

/// The `darkroom` column's backdrop (round 2 T13).
///
/// Per the mockup thesis (NOTES.md): "the column carries pictures and nothing
/// else — no filename, no counter, no labels, no readouts." Its content (rail
/// buttons and the picture grid) is drawn by the surface from the layout's
/// regions; this widget only paints the surface behind them.
class DarkroomColumn extends StatelessWidget {
  const DarkroomColumn({super.key, required this.layout});

  final AdaptiveLayout layout;

  @override
  Widget build(BuildContext context) {
    return Stack(
      key: const ValueKey<String>('darkroom-column'),
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: Material(
            color: Theme.of(context).colorScheme.surface,
            elevation: layout.columnWidth > layout.dragMinimum
                ? DarkroomGeometryTokens.columnElevation
                : 0,
          ),
        ),
      ],
    );
  }
}

/// One `.railbtn`: icon plus tooltip, never a label (TC-583 asserts the column
/// contains no `Text`). It fills a square of [size] (the layout's button size:
/// 48 on touch), glyph at [DarkroomGeometryTokens.railIconToButtonRatio].
class DarkroomRailButton extends StatelessWidget {
  const DarkroomRailButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    required this.size,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = DarkroomPalette.of(context);
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: IconButton(
        icon: Icon(
          icon,
          size: size * DarkroomGeometryTokens.railIconToButtonRatio,
          color: palette.textFaint, // --faint
        ),
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        // Material enforces a 48x48 minimum tap target regardless of
        // `fixedSize` unless tapTargetSize is shrunk explicitly.
        style: ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          fixedSize: WidgetStatePropertyAll<Size>(Size.square(size)),
          shape: WidgetStatePropertyAll<OutlinedBorder>(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(
                DarkroomGeometryTokens.railButtonRadius,
              ),
            ),
          ),
          // `.railbtn:hover{color:var(--text);background:var(--surface)}`
          overlayColor: WidgetStateProperty.resolveWith<Color?>((states) {
            if (states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.pressed)) {
              return colors.surfaceContainer;
            }
            return null;
          }),
        ),
      ),
    );
  }
}

/// The picture grid inside the layout's `filmstrip` region: the shared
/// [PhotoStripRow], chips drawn by [DarkroomChip].
class DarkroomFilmstrip extends StatelessWidget {
  const DarkroomFilmstrip({
    super.key,
    required this.surface,
    required this.layout,
  });

  final MainSurface surface;
  final AdaptiveLayout layout;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: PhotoStripRow(
        strip: surface.strip,
        geometry: PhotoStripRowGeometry.fromLayout(layout),
        listKey: const ValueKey<String>('darkroom-grid'),
        chipBuilder: (context, item, selected) => DarkroomChip(
          item: item,
          selected: selected,
          strip: layout.strip,
          model: surface.strip,
        ),
      ),
    );
  }
}

/// One darkroom chip: thumbnail, border (primary and thicker when selected),
/// status dot. Fills its parent box. Shared by the column and the bar.
class DarkroomChip extends StatelessWidget {
  const DarkroomChip({
    super.key,
    required this.item,
    required this.selected,
    required this.strip,
    required this.model,
  });

  final PhotoItem item;
  final bool selected;
  final StripGeometry strip;
  final PhotoStripModel model;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final palette = DarkroomPalette.of(context);
    // Constant decode request regardless of chip paint size: the sidebar
    // thumbnail source is already capped (AD-011 red line: same bytes/size
    // identity, no scaling re-decode).
    final decodeWidth = DarkroomGeometryTokens.chipDecodeEdge;
    final decodeHeight = decodeWidth * strip.chipHeight / strip.chipWidth;
    return Container(
      key: ValueKey<String>('darkroom-chip-${item.id}'),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(
          DarkroomGeometryTokens.chipBorderRadius,
        ),
        border: Border.all(
          color: selected ? colors.primary : colors.outlineVariant,
          width: selected
              ? DarkroomGeometryTokens.chipSelectedBorderWidth
              : DarkroomGeometryTokens.chipBorderWidth,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          FittedBox(
            fit: BoxFit.cover,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(
              width: decodeWidth,
              height: decodeHeight,
              child: StripTile(
                strip: model,
                id: item.id,
                builder: (context, payload) => PhotoThumbnail(
                  payload: payload,
                  width: decodeWidth,
                  height: decodeHeight,
                  borderRadius: 0,
                ),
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
                  color: switch (item.status) {
                    PhotoStatus.starred => palette.star,
                    PhotoStatus.trashed => colors.error,
                    PhotoStatus.unmarked => colors.outlineVariant,
                  },
                  shape: BoxShape.circle,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

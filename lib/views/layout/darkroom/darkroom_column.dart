import 'package:material_ui/material_ui.dart';

import '../../../models/photo_item.dart';
import '../common/anchored_scroll.dart';
import '../common/photo_thumbnail.dart';
import '../common/visible_range_reporter.dart';
import '../main_surface.dart';
import 'darkroom_geometry.dart';
import 'darkroom_options_button.dart';
import 'darkroom_palette.dart';

/// The `darkroom` theme's wordless picture column (round 2 T13).
///
/// Per the mockup thesis (NOTES.md): "the column carries pictures and nothing
/// else — no filename, no counter, no labels, no readouts." This widget
/// therefore renders ONLY thumbnail chips with a corner star/trash mark; it
/// must never grow a text label, cap or identity plate (that is what
/// distinguishes it from `gallery`'s column).
///
/// Presentational only — every behaviour arrives resolved through
/// [MainSurface] (the layout-seam AD contract).
class DarkroomColumn extends StatefulWidget {
  const DarkroomColumn({
    super.key,
    required this.surface,
    required this.width,
    required this.onWidthDelta,
  });

  final MainSurface surface;
  final double width;
  final void Function(double dx) onWidthDelta;

  @override
  State<DarkroomColumn> createState() => _DarkroomColumnState();
}

class _DarkroomColumnState extends State<DarkroomColumn>
    with VisibleRangeReporter<DarkroomColumn> {
  /// Round 4: the darkroom grid gets the same in-layout re-anchoring the
  /// gallery strip got for TC-556. Both of its width-driven geometry changes
  /// (the 78->84 chip step at 192, and the 1->2 column step at 180) re-map
  /// every row's pixel position under a fixed scroll offset, which is the
  /// stale-offset flicker.
  final AnchoredScrollController _scrollController = AnchoredScrollController();

  int get _columns => DarkroomGeometryTokens.gridColumnsForWidth(widget.width);

  @override
  ScrollController? get rangeScrollController => _scrollController;

  @override
  PhotoStripModel get rangeStrip => widget.surface.strip;

  @override
  int get rangeColumns => _columns;

  @override
  double? get rangeRowExtent =>
      DarkroomGeometryTokens.rowExtentForWidth(widget.width);

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant DarkroomColumn oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.width != widget.width) {
      anchorSelectedRowOnWidthChange(
        controller: _scrollController,
        strip: widget.surface.strip,
        columnsFor: DarkroomGeometryTokens.gridColumnsForWidth,
        rowExtentFor: DarkroomGeometryTokens.rowExtentForWidth,
        oldWidth: oldWidget.width,
        newWidth: widget.width,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = DarkroomPalette.of(context);
    final strip = widget.surface.strip;
    final items = strip.items;
    followSelection();

    return Stack(
      key: const ValueKey<String>('darkroom-column'),
      children: [
        Material(
          color: Theme.of(context).colorScheme.surface,
          elevation: widget.width > DarkroomGeometryTokens.columnMinWidth
              ? DarkroomGeometryTokens.columnElevation
              : 0,
          child: Padding(
            // `.rail{padding:10px 0 8px}` — vertical only; the grid keeps its
            // own 6px inset so the rail row can span the full width.
            padding: const EdgeInsets.only(
              top: DarkroomGeometryTokens.railPaddingTop,
              bottom: DarkroomGeometryTokens.railPaddingBottom,
            ),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    railButton(
                      context,
                      buttonKey: const ValueKey<String>(
                        'darkroom-rail-open-folder',
                      ),
                      icon: Icons.folder_open,
                      tooltip: 'Open Folder',
                      onPressed: widget.surface.actions.onOpenFolder,
                    ),
                    const SizedBox(width: DarkroomGeometryTokens.railTopGap),
                    // `actions.menu` is a common-owned widget (AppActionsMenu
                    // in production) whose own PopupMenuButton/IconButton
                    // enforces Material's 48x48 minimum tap target — larger
                    // than the mockup's uniform 32x32 `.railbtn` (TC-885).
                    // Constraining it here, not inside the common widget,
                    // matches the other rail buttons without touching
                    // common-owned files.
                    SizedBox(
                      width: DarkroomGeometryTokens.railButtonSize,
                      height: DarkroomGeometryTokens.railButtonSize,
                      child: widget.surface.actions.menu,
                    ),
                  ],
                ),
                railDivider(context),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(
                      DarkroomGeometryTokens.gridPadding,
                    ),
                    child: RepaintBoundary(
                      child: GridView.builder(
                        key: const ValueKey<String>('darkroom-grid'),
                        controller: _scrollController,
                        itemCount: items.length,
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: _columns,
                          mainAxisSpacing: DarkroomGeometryTokens.gridSpacing,
                          crossAxisSpacing: DarkroomGeometryTokens.gridSpacing,
                          childAspectRatio: DarkroomGeometryTokens.chipAspect,
                        ),
                        itemBuilder: (context, index) {
                          noteBuiltIndex(index);
                          return _buildChip(
                            context,
                            items[index],
                            strip,
                            palette,
                          );
                        },
                      ),
                    ),
                  ),
                ),
                railDivider(context),
                const DarkroomOptionsButton(),
              ],
            ),
          ),
        ),
        // 5px painted drag handle, wider hit region for reliability.
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: DarkroomGeometryTokens.handleHitWidth,
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeColumn,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanUpdate: (details) => widget.onWidthDelta(details.delta.dx),
              child: Align(
                alignment: Alignment.centerRight,
                child: Container(
                  key: const ValueKey<String>('darkroom-grip'),
                  width: DarkroomGeometryTokens.handleGripWidth,
                  height: double.infinity,
                  color: Theme.of(context).colorScheme.outline
                      .withValues(alpha: 0.0),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// One `.railbtn`. Icon + tooltip only — never a label: TC-583 asserts the
  /// column contains no `Text`.
  Widget railButton(
    BuildContext context, {
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    Key? buttonKey,
  }) {
    final palette = DarkroomPalette.of(context);
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: IconButton(
        key: buttonKey,
        icon: Icon(
          icon,
          size: DarkroomGeometryTokens.railIconSize,
          color: palette.textFaint, // --faint
        ),
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        // Material enforces a 48x48 minimum tap target regardless of
        // `fixedSize` unless tapTargetSize is shrunk explicitly — without
        // this the rail row overflows the 90px floor (TC-885).
        style: ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          fixedSize: const WidgetStatePropertyAll<Size>(
            Size(
              DarkroomGeometryTokens.railButtonSize,
              DarkroomGeometryTokens.railButtonSize,
            ),
          ),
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

  /// `.raildiv`: a hairline inset from both column edges.
  Widget railDivider(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(
        vertical: DarkroomGeometryTokens.railDividerVerticalPadding,
        horizontal: DarkroomGeometryTokens.gridPadding,
      ),
      child: SizedBox(
        height: DarkroomGeometryTokens.railDividerThickness,
        width: double.infinity,
        child: ColoredBox(
          // --line-soft: the hairline at reduced weight.
          color: colors.outlineVariant.withValues(alpha: 0.55),
        ),
      ),
    );
  }

  Widget _buildChip(
    BuildContext context,
    PhotoItem item,
    PhotoStripModel strip,
    DarkroomPalette palette,
  ) {
    final colors = Theme.of(context).colorScheme;
    final isSelected = item.id == strip.selectedId;
    return GestureDetector(
      key: ValueKey<String>('darkroom-chip-tap-${item.id}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => strip.onSelect(item.id),
      child: Container(
        key: ValueKey<String>('darkroom-chip-${item.id}'),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(
            DarkroomGeometryTokens.chipBorderRadius,
          ),
          border: Border.all(
            color: isSelected ? colors.primary : colors.outlineVariant,
            width: isSelected
                ? DarkroomGeometryTokens.chipSelectedBorderWidth
                : DarkroomGeometryTokens.chipBorderWidth,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Constant decode request regardless of chip paint size — the
            // sidebar thumbnail source is already capped at 200px long edge
            // (AD-011 red line: same bytes/size identity, no scaling
            // re-decode).
            FittedBox(
              fit: BoxFit.cover,
              clipBehavior: Clip.hardEdge,
              child: SizedBox(
                width: DarkroomGeometryTokens.chipDecodeEdge,
                height:
                    DarkroomGeometryTokens.chipDecodeEdge /
                    DarkroomGeometryTokens.chipAspect,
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
            ),
            if (item.status != PhotoStatus.unmarked)
              Positioned(
                right: DarkroomGeometryTokens.chipStatusDotInset,
                top: DarkroomGeometryTokens.chipStatusDotInset,
                child: _statusDot(item, colors, palette),
              ),
          ],
        ),
      ),
    );
  }

  Widget _statusDot(
    PhotoItem item,
    ColorScheme colors,
    DarkroomPalette palette,
  ) {
    final color = switch (item.status) {
      PhotoStatus.starred => palette.star,
      PhotoStatus.trashed => colors.error,
      PhotoStatus.unmarked => colors.outlineVariant,
    };
    return Container(
      width: DarkroomGeometryTokens.chipStatusDotSize,
      height: DarkroomGeometryTokens.chipStatusDotSize,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

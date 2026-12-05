import 'package:material_ui/material_ui.dart';

import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
import '../layout_theme.dart' show LayoutGeometryScope;
import '../main_surface.dart';
import 'darkroom_column.dart' show DarkroomFilmstrip, DarkroomRailButton;
import 'darkroom_desktop.dart'
    show
        DarkroomCaption,
        DarkroomKeyHint,
        DarkroomMarksCounter,
        DarkroomProgressCounter,
        DarkroomStarButton,
        DarkroomTrashButton,
        DarkroomVerdictFrame,
        DarkroomWidthBadge;
import 'darkroom_geometry.dart';
import 'darkroom_mobile_empty_state.dart';
import 'darkroom_options_button.dart';
import 'darkroom_palette.dart';

/// The `darkroom` theme's portrait arrangement: the photo above a persistent
/// bottom bar (ruling T5). Every rectangle comes from [computeLayout]; the
/// shared [GutterScaffold] places the viewport and the bar and the region
/// stack places everything else, so the surface holds no size, inset or gap
/// of its own. The pieces (chips, caption, counters, verdict buttons, width
/// badge) are the public widgets the column mode draws too.
///
/// The bar is the column turned on its side: a strip row of chips and a
/// controls row (open folder, menu, options). Star and trash float over the
/// photo. The bar is resized by dragging its top edge.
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
    final palette = DarkroomPalette.of(context);
    final colors = Theme.of(context).colorScheme;
    void resize(double delta) => onStripSizeDelta(delta, layout);

    return GutterScaffold(
      axis: layout.strip.axis,
      columnRect: _rectOf(layout['bar']),
      viewportRect: _rectOf(layout['viewport']),
      viewport: PhotoPlacement.fromLayout(
        viewport: layout['viewport'].rect,
        photo: layout['photo'].rect,
        child: ColoredBox(
          color: palette.stage,
          child: DecodeSizeFreeze(
            frozen: dragActive,
            child: surface.strip.items.isEmpty
                ? const DarkroomMobileEmptyState()
                : surface.viewport,
          ),
        ),
      ),
      columnSlotKey: AdaptiveRegionStack.keyFor('bar'),
      onWidthDelta: resize,
      column: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surface,
          border: Border(top: BorderSide(color: colors.outlineVariant)),
        ),
      ),
      overlaysAboveColumn: [
        AdaptiveRegionStack(
          layout: layout,
          builders: {
            'stripRow': _structural,
            // Absent when the controls sit inline in the strip row (wide portrait).
            if (layout.has('controlsRow')) 'controlsRow': _structural,
            'filmstrip': (context, region) =>
                DarkroomFilmstrip(surface: surface, layout: layout),
            'columnHeader': _structural,
            'columnHeader.openFolder': (context, region) => DarkroomRailButton(
              key: const ValueKey<String>('darkroom-rail-open-folder'),
              icon: Icons.folder_open,
              tooltip: 'Open Folder',
              onPressed: surface.actions.onOpenFolder,
              size: layout.buttonSize,
            ),
            'columnHeader.menu': (context, region) => surface.actions.menu,
            'columnFooter': _structural,
            'columnFooter.options': (context, region) =>
                DarkroomOptionsButton(size: layout.buttonSize),
            'caption': (context, region) =>
                DarkroomCaption(layout: layout, identity: surface.identity),
            'cornerText': (context, region) => DarkroomMarksCounter(
              region: region,
              identity: surface.identity,
            ),
            'cornerProgress': (context, region) => DarkroomProgressCounter(
              region: region,
              identity: surface.identity,
            ),
            'verdict': (context, region) => const DarkroomVerdictFrame(),
            'verdict.star': (context, region) => DarkroomStarButton(
              status: surface.identity?.status,
              onPressed: surface.actions.onStar,
              size: layout.buttonSize,
            ),
            'verdict.trash': (context, region) => DarkroomTrashButton(
              status: surface.identity?.status,
              actions: surface.actions,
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
        // Above the filmstrip, which spans the bar's top edge and would
        // otherwise swallow the grip.
        Positioned.fromRect(
          rect: _rectOf(layout['bar']),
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

  /// A region whose rectangle is drawn by its children (or by nothing): it
  /// exists as a keyed widget so the layout and the widget tree match one to
  /// one.
  Widget _structural(BuildContext context, LayoutRegion region) =>
      const SizedBox.expand();

  Rect _rectOf(LayoutRegion region) => Rect.fromLTWH(
    region.rect.x,
    region.rect.y,
    region.rect.width,
    region.rect.height,
  );
}

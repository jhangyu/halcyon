import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/layout_geometry.dart';
import '../common/photo_strip_row.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
import '../common/gutter_scaffold.dart';
import '../main_surface.dart';
import 'paper_desktop.dart'
    show
        PaperCaption,
        PaperCounter,
        PaperOpenFolderButton,
        PaperOverCount,
        PaperStarButton,
        PaperStripChip,
        PaperTrashButton;
import 'paper_geometry.dart';
import 'paper_palette.dart';

/// The `paper` theme's portrait arrangement: the photo above the persistent
/// bottom bar (ruling T5). Every rectangle comes from [computeLayout] through
/// [AdaptiveRegionStack]; this widget holds no offset of its own. The window
/// insets are already removed from [geometry] (`main_screen.dart`), so there
/// is no inset handling here.
///
/// The bar holds the strip row (the column's thumbnails turned 90 degrees) and
/// the column's controls: open folder and menu at the left, star, trash and
/// the counter at the right. The caption, toast and width badge float over the
/// photo, as on the desktop surface. The bar is resized by dragging its top
/// edge.
class PaperMobileSurface extends StatefulWidget {
  const PaperMobileSurface({
    super.key,
    required this.surface,
    required this.geometry,
  });

  final MainSurface surface;
  final LayoutGeometry geometry;

  @override
  State<PaperMobileSurface> createState() => _PaperMobileSurfaceState();
}

class _PaperMobileSurfaceState extends State<PaperMobileSurface>
    with StripSizeDrag<PaperMobileSurface> {
  @override
  Widget build(BuildContext context) {
    final surface = widget.surface;
    final identity = surface.identity;

    // No folder loaded: the welcome frame, gated on identity like the other
    // themes' mobile surfaces.
    if (identity == null) {
      return const PaperMobileEmptyState();
    }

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
    final colors = Theme.of(context).colorScheme;
    Widget structural(BuildContext context, LayoutRegion region) =>
        const IgnorePointer(child: SizedBox.expand());

    return GutterScaffold(
      axis: layout.strip.axis,
      columnRect: _rectOf(layout['bar']),
      viewportRect: _rectOf(layout['viewport']),
      viewport: PhotoPlacement.fromLayout(
        viewport: layout['viewport'].rect,
        photo: layout['photo'].rect,
        child: ColoredBox(
          color: colors.surfaceContainer, // --sunk
          child: surface.viewport,
        ),
      ),
      columnSlotKey: AdaptiveRegionStack.keyFor('bar'),
      onWidthDelta: (delta) => onStripSizeDelta(delta, layout),
      column: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surface,
          border: Border(top: BorderSide(color: colors.outlineVariant)),
        ),
        child: const SizedBox.expand(),
      ),
      outerHandleHitWidth: layout.spacing.space2,
      overlaysAboveColumn: [
        AdaptiveRegionStack(
          layout: layout,
          builders: {
            'stripRow': structural,
            if (layout.has('controlsRow')) 'controlsRow': structural,
            'columnHeader': structural,
            'columnHeader.openFolder': (context, region) =>
                PaperOpenFolderButton(layout: layout, actions: surface.actions),
            'columnHeader.menu': (context, region) =>
                Center(child: surface.actions.menu),
            'columnFooter': structural,
            'columnFooter.star': (context, region) => PaperStarButton(
              layout: layout,
              identity: identity,
              actions: surface.actions,
            ),
            'columnFooter.trash': (context, region) => PaperTrashButton(
              layout: layout,
              identity: identity,
              actions: surface.actions,
            ),
            'counter': (context, region) =>
                PaperCounter(region: region, identity: identity),
            'filmstrip': (context, region) => PhotoStripRow(
              strip: surface.strip,
              geometry: PhotoStripRowGeometry.fromLayout(layout),
              chipBuilder: (context, item, selected) =>
                  PaperStripChip(item: item, strip: surface.strip),
            ),
            'caption': (context, region) =>
                PaperCaption(layout: layout, identity: identity),
            'cornerText': (context, region) =>
                PaperOverCount(region: region, identity: identity),
            'statusToast': (context, region) => surface.statusOverlay,
            'widthBadge': (context, region) => IgnorePointer(
              child: !dragActive
                  ? const SizedBox.shrink()
                  : Center(
                      child: Text(
                        '${layout.columnWidth.round()} px',
                        style: TextStyle(
                          fontSize: layout.type.detail,
                          color: colors.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
            ),
          },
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

/// The `paper` theme's mobile welcome screen (mockup `.mwelcome`, frame 4).
/// Same structure as [PaperEmptyState] (desktop, `paper_welcome.dart`) but at
/// mobile scale, and with no keyboard-shortcut hint — mobile has no chord to
/// show (mockup: `.drop` reads "or drop a folder onto the window", no
/// leading `⌘O`).
class PaperMobileEmptyState extends StatelessWidget {
  const PaperMobileEmptyState({super.key});

  static const Key mountKey = Key('paperMobileEmptyMount');
  static const Key buttonKey = Key('paperMobileEmptyOpenFolder');
  static const Key hintKey = Key('paperMobileEmptyDropHint');

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final palette = PaperPalette.of(context);
    final windowSize = MediaQuery.sizeOf(context);
    // The chrome scale does not depend on the input kind.
    final scale = sizeClassFor(
      windowSize.width,
      windowSize.height,
      InputKind.pointer,
    ).chromeScale;

    return ColoredBox(
      color: colors.surface,
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: PaperGeometryTokens.mobileWelcomeSidePadding * scale,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // .mwelcome .mount: 300x200, the photo's own 3:2.
              Container(
                key: mountKey,
                width: PaperGeometryTokens.mobileWelcomeMountWidth * scale,
                height: PaperGeometryTokens.mobileWelcomeMountHeight * scale,
                decoration: BoxDecoration(
                  color: colors.surface,
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0x38000000),
                      blurRadius: 34 * scale,
                      offset: Offset(0, 12 * scale),
                    ),
                  ],
                ),
                child: Padding(
                  padding: EdgeInsets.all(
                    PaperGeometryTokens.mobileWelcomeMountInnerPadding * scale,
                  ),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: colors.outlineVariant),
                    ),
                  ),
                ),
              ),
              SizedBox(
                height: PaperGeometryTokens.mobileWelcomeTitleTopGap * scale,
              ),
              Text(
                'No folder open',
                style: TextStyle(
                  fontFamily: 'serif',
                  fontSize:
                      PaperGeometryTokens.mobileWelcomeTitleFontSize * scale,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              SizedBox(
                height: PaperGeometryTokens.mobileWelcomeBodyTopGap * scale,
              ),
              Text(
                'Open a folder of RAW or JPEG files to browse it, star the '
                'keepers, mark the rejects, then copy or move what you '
                'kept.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize:
                      PaperGeometryTokens.mobileWelcomeBodyFontSize * scale,
                  height: PaperGeometryTokens.mobileWelcomeBodyLineHeight,
                  color: colors.onSurfaceVariant,
                ),
              ),
              Container(
                width: PaperGeometryTokens.mobileWelcomeRuleWidth * scale,
                height: PaperGeometryTokens.ruleHeight * scale,
                margin: EdgeInsets.symmetric(
                  vertical:
                      PaperGeometryTokens.mobileWelcomeRuleVerticalMargin *
                      scale,
                ),
                color: colors.outlineVariant,
              ),
              // Alone on its own row, same structural rule as desktop
              // (nothing shares a row with the button).
              FilledButton.icon(
                key: buttonKey,
                onPressed: () => context.read<AppState>().openFolder(),
                style: FilledButton.styleFrom(
                  backgroundColor: colors.primary,
                  foregroundColor: palette.accentInk,
                  minimumSize: Size(
                    0,
                    PaperGeometryTokens.mobileWelcomeButtonMinimumHeight *
                        scale,
                  ), // 44pt touch-target floor, scaled with the chrome
                  textStyle: TextStyle(
                    fontSize:
                        Theme.of(context).textTheme.labelLarge!.fontSize! *
                        scale,
                  ),
                ),
                icon: Icon(Icons.folder_open, size: 16 * scale),
                label: const Text('Open Folder'),
              ),
              SizedBox(
                height: PaperGeometryTokens.mobileWelcomeHintTopGap * scale,
              ),
              // No keyboard-shortcut prefix on mobile (mockup: `.drop` has
              // no leading `⌘O` here, unlike the desktop welcome screen).
              Text(
                'or drop a folder onto the window',
                key: hintKey,
                style: TextStyle(
                  fontSize:
                      PaperGeometryTokens.mobileWelcomeHintFontSize * scale,
                  letterSpacing: 0.5 * scale,
                  color: palette.textFaint,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

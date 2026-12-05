import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../models/photo_item.dart';
import '../../../providers/app_state.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart';
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/exif_caption.dart';
import '../common/layout_geometry.dart';
import '../common/photo_strip_row.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
import '../common/gutter_scaffold.dart';
import '../main_surface.dart';
import 'paper_desktop.dart' show PaperStripChip;
import 'paper_geometry.dart';
import 'paper_palette.dart';

/// Icon glyph size as a fraction of its button, the Material 24-in-48 ratio.
const double _iconFractionOfButton = 0.5;

/// Legibility shadow for text drawn directly on the photograph.
const List<Shadow> _overShadows = <Shadow>[
  Shadow(color: Color(0x80000000), blurRadius: 4, offset: Offset(0, 1)),
];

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
    final palette = PaperPalette.of(context);
    final bar = layout['bar'].rect;
    final handleThickness = layout.spacing.space2;
    Widget structural(BuildContext context, LayoutRegion region) =>
        const IgnorePointer(child: SizedBox.expand());

    return Stack(
      fit: StackFit.expand,
      children: [
        AdaptiveRegionStack(
          layout: layout,
          builders: {
            'viewport': (context, region) => PhotoPlacement.fromLayout(
              viewport: region.rect,
              photo: layout['photo'].rect,
              child: ColoredBox(
                color: colors.surfaceContainer, // --sunk
                child: surface.viewport,
              ),
            ),
            'bar': (context, region) => DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surface,
                border: Border(top: BorderSide(color: colors.outlineVariant)),
              ),
            ),
            'stripRow': structural,
            if (layout.has('controlsRow')) 'controlsRow': structural,
            'columnHeader': structural,
            'columnHeader.openFolder': (context, region) => IconButton(
              icon: const Icon(Icons.folder_open),
              iconSize: layout.buttonSize * _iconFractionOfButton,
              padding: EdgeInsets.zero,
              tooltip: 'Open Folder',
              onPressed: surface.actions.onOpenFolder,
            ),
            'columnHeader.menu': (context, region) =>
                FittedBox(child: surface.actions.menu),
            'columnFooter': structural,
            'columnFooter.star': (context, region) {
              final starred = identity.status == PhotoStatus.starred;
              return IconButton(
                icon: Icon(
                  starred ? Icons.star : Icons.star_border,
                  color: starred ? palette.star : null,
                ),
                iconSize: layout.buttonSize * _iconFractionOfButton,
                padding: EdgeInsets.zero,
                tooltip: 'Star (S)',
                onPressed: surface.actions.onStar,
              );
            },
            'columnFooter.trash': (context, region) {
              final trashed = identity.status == PhotoStatus.trashed;
              return GestureDetector(
                onSecondaryTap: surface.actions.onToggleRecycleMode,
                child: IconButton(
                  icon: Icon(
                    trashed ? Icons.delete : Icons.delete_outline,
                    color: trashed ? colors.error : null,
                  ),
                  iconSize: layout.buttonSize * _iconFractionOfButton,
                  padding: EdgeInsets.zero,
                  tooltip: surface.actions.recycleMode
                      ? 'Recycle (X)'
                      : 'Trash (X)',
                  onPressed: surface.actions.onTrash,
                ),
              );
            },
            'counter': (context, region) => Align(
              alignment: Alignment.centerRight,
              child: Text(
                '${identity.indexInFolder} / ${identity.folderCount}',
                style: TextStyle(
                  fontFamily: 'serif',
                  fontSize: layout.type.meta,
                  color: palette.textFaint,
                ),
              ),
            ),
            'filmstrip': (context, region) => PhotoStripRow(
              strip: surface.strip,
              geometry: PhotoStripRowGeometry.fromLayout(layout),
              chipBuilder: (context, item, selected) =>
                  PaperStripChip(item: item, strip: surface.strip),
            ),
            'caption': (context, region) => ExifCaption(
              fileName: identity.displayName,
              exif: identity.exif,
              alignment: CrossAxisAlignment.start,
              variant: ExifCaptionVariant.joined,
              titleStyle: const TextStyle(
                fontFamily: 'serif',
                color: Colors.white,
                shadows: _overShadows,
              ),
              detailStyle: TextStyle(
                color: Colors.white.withValues(alpha: 0.85),
                shadows: _overShadows,
              ),
              captionRegion: region,
            ),
            'cornerText': (context, region) => Align(
              alignment: Alignment.centerRight,
              child: Text(
                '${identity.indexInFolder} / ${identity.folderCount}'
                ' · ${identity.starredCount} starred',
                style: TextStyle(
                  fontFamily: 'serif',
                  fontSize: region.fontSize,
                  color: Colors.white.withValues(alpha: 0.85),
                  shadows: _overShadows,
                ),
              ),
            ),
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
        // Resize hit strip just above the bar's top edge, over the photo.
        Positioned(
          left: bar.x,
          top: bar.y - handleThickness,
          width: bar.width,
          height: handleThickness,
          child: Stack(
            children: [
              ColumnResizeHandle(
                axis: layout.strip.axis,
                hitWidth: handleThickness,
                behavior: HitTestBehavior.opaque,
                onWidthDelta: (delta) => onStripSizeDelta(delta, layout),
              ),
            ],
          ),
        ),
      ],
    );
  }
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

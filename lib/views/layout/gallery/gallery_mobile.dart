import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import '../../../services/image_pipeline/thumbnail_derivation.dart'
    show kSidebarThumbnailLongEdge;
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/exif_caption.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_strip_row.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
import '../gallery/gallery_palette.dart';
import '../layout_theme.dart' show LayoutGeometryScope;
import '../main_surface.dart';
import 'gallery_column.dart';
import 'gallery_geometry.dart';

/// The `gallery` theme in a portrait window: the photo above a persistent
/// bottom bar (ruling T5). Every rectangle comes from `computeLayout`; this
/// widget only draws the regions the module returns.
///
/// The bar holds the strip row (the filmstrip, scrolling sideways) and the
/// controls (folder caption, counter, star, trash, open folder, menu). Rule
/// (a) of the module lowers the strip row so that three capped chips fit. The
/// caption, status toast and width badge float over the photo.
class GalleryMobileSurface extends StatefulWidget {
  const GalleryMobileSurface({super.key, required this.surface});

  final MainSurface surface;

  @override
  State<GalleryMobileSurface> createState() => _GalleryMobileSurfaceState();
}

/// Key on the bar's slot in the stack: the bar region's own layout key.
final ValueKey<String> kGalleryBarSlotKey = AdaptiveRegionStack.keyFor('bar');

/// Test key on the resize handle's outer dead zone above the bar.
const ValueKey<String> kGalleryBarHandleDeadZoneKey = ValueKey<String>(
  'gallery.bar.handle.deadzone',
);

class _GalleryMobileSurfaceState extends State<GalleryMobileSurface>
    with StripSizeDrag<GalleryMobileSurface> {
  @override
  Widget build(BuildContext context) {
    final surface = widget.surface;
    final geometry = LayoutGeometryScope.of(context);
    final layout = computeLayout(
      galleryGeometryParameters,
      logicalWidth: geometry.logicalWidth,
      logicalHeight: geometry.logicalHeight,
      devicePixelRatio: geometry.devicePixelRatio,
      inputKind: geometry.inputKind,
      thumbnailSourceLongEdge: kSidebarThumbnailLongEdge,
      columnWidth: draggedStripSize,
    );
    final colors = Theme.of(context).colorScheme;
    final chromeScale = layout.sizeClass.chromeScale;
    if (surface.identity == null) {
      return _GalleryMobileWelcome(scale: chromeScale);
    }
    final handleHitWidth = GalleryGeometryTokens.handleHitWidth * chromeScale;
    return GutterScaffold(
      axis: layout.strip.axis,
      columnRect: _rectOf(layout['bar']),
      viewportRect: _rectOf(layout['viewport']),
      viewport: PhotoPlacement.fromLayout(
        viewport: layout['viewport'].rect,
        photo: layout['photo'].rect,
        child: surface.viewport,
      ),
      columnSlotKey: kGalleryBarSlotKey,
      onWidthDelta: (delta) => onStripSizeDelta(delta, layout),
      outerHandleHitWidth: GalleryGeometryTokens.handleOverhang * chromeScale,
      outerHandleKey: kGalleryBarHandleDeadZoneKey,
      overlaysAboveColumn: [
        AdaptiveRegionStack(
          layout: layout,
          builders: {
            // Containers: keyed boxes that carry no drawing, so every region
            // the module returns has a widget (their children are siblings).
            'stripRow': (context, region) => const SizedBox.shrink(),
            if (layout.has('controlsRow'))
              'controlsRow': (context, region) => const SizedBox.shrink(),
            'columnFooter': (context, region) => const SizedBox.shrink(),
            'filmstrip': (context, region) => PhotoStripRow(
              strip: surface.strip,
              geometry: PhotoStripRowGeometry.fromLayout(layout),
              chipBuilder: (context, item, selected) => GalleryChip(
                strip: surface.strip,
                item: item,
                selected: selected,
              ),
            ),
            'folderCap': (context, region) => _label(
              context,
              region,
              'FOLDER',
              GalleryPalette.of(context).textFaint,
            ),
            'counter': (context, region) {
              final identity = surface.identity!;
              return _label(
                context,
                region,
                '${identity.indexInFolder} / ${identity.folderCount}',
                colors.onSurfaceVariant,
              );
            },
            for (final action in galleryGeometryParameters.columnFooter.buttons)
              'columnFooter.$action': (context, region) => GalleryActionButton(
                surface: surface,
                action: GalleryAction.values.byName(action),
                size: region.rect.width,
              ),
            'caption': (context, region) => Align(
              alignment: Alignment.bottomRight,
              child: ExifCaption(
                fileName: surface.identity!.displayName,
                exif: surface.identity!.exif,
                captionRegion: region,
              ),
            ),
            'statusToast': (context, region) => surface.statusOverlay,
            'widthBadge': (context, region) => IgnorePointer(
              child: dragActive
                  ? _widthBadge(context, region, layout)
                  : const SizedBox.shrink(),
            ),
          },
        ),
      ],
      column: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surface,
                border: Border(top: BorderSide(color: colors.outlineVariant)),
              ),
            ),
          ),
          ColumnResizeHandle(
            axis: layout.strip.axis,
            hitWidth: handleHitWidth,
            onWidthDelta: (delta) => onStripSizeDelta(delta, layout),
          ),
        ],
      ),
    );
  }

  Rect _rectOf(LayoutRegion region) => Rect.fromLTWH(
    region.rect.x,
    region.rect.y,
    region.rect.width,
    region.rect.height,
  );

  Widget _label(
    BuildContext context,
    LayoutRegion region,
    String text,
    Color color,
  ) {
    return Center(
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: region.fontSize,
          fontFeatures: const [FontFeature.tabularFigures()],
          color: color,
        ),
      ),
    );
  }

  Widget _widthBadge(
    BuildContext context,
    LayoutRegion region,
    AdaptiveLayout layout,
  ) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(region.rect.height / 2),
      ),
      child: Center(
        child: Text(
          '${layout.columnWidth.round()} px',
          style: TextStyle(
            fontSize: layout.type.meta,
            color: colors.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// The Open Folder label size at scale 1 (the Material button label default).
const double _welcomeButtonLabelFontSize = 14;

/// The mockup's `.gwel` welcome frame (redrawn task #11), reproduced as its
/// own widget rather than by reusing [PhotoViewport]'s desktop
/// `_GalleryEmptyState` — the two are not the same drawing (300x200 mount vs
/// 432x288, no drop-hint line, no keyboard-shortcut hint: a phone has neither
/// a window to drop onto nor a chord).
///
/// Test handles mirror the desktop welcome's naming so a reviewer can find
/// them the same way.
class _GalleryMobileWelcome extends StatelessWidget {
  const _GalleryMobileWelcome({required this.scale});

  /// The layout's chrome scale: every length below is multiplied by it.
  final double scale;

  static const Key mountKey = Key('galleryMobileEmptyMount');
  static const Key buttonKey = Key('galleryMobileEmptyOpenFolder');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final palette = GalleryPalette.of(context);

    return ColoredBox(
      color: palette.mat, // --mat
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: GalleryGeometryTokens.welcomeHorizontalPadding * scale,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // The empty mount, at the mobile mockup's own 300x200 (not the
              // desktop's 432x288 — the two frames are drawn at different
              // scales).
              Container(
                key: mountKey,
                width: GalleryGeometryTokens.welcomeMountWidth * scale,
                height: GalleryGeometryTokens.welcomeMountHeight * scale,
                decoration: BoxDecoration(
                  color: theme.scaffoldBackgroundColor,
                  border: Border.all(color: colors.outline),
                ),
                child: Padding(
                  padding: EdgeInsets.all(
                    GalleryGeometryTokens.welcomeMountInset * scale,
                  ),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: colors.outlineVariant),
                    ),
                  ),
                ),
              ),
              SizedBox(
                height: GalleryGeometryTokens.welcomeAfterMountGap * scale,
              ),
              Text(
                'Halcyon'.toUpperCase(),
                style: TextStyle(
                  fontSize: GalleryGeometryTokens.welcomeBrandFontSize * scale,
                  letterSpacing:
                      GalleryGeometryTokens.welcomeBrandLetterSpacingEm *
                      GalleryGeometryTokens.welcomeBrandFontSize *
                      scale,
                  color: palette.textFaint,
                ),
              ),
              SizedBox(height: GalleryGeometryTokens.welcomeBrandGap * scale),
              Text(
                'No folder open',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: GalleryGeometryTokens.welcomeTitleFontSize * scale,
                  fontWeight: FontWeight.w500,
                  letterSpacing:
                      GalleryGeometryTokens.welcomeTitleLetterSpacingEm *
                      GalleryGeometryTokens.welcomeTitleFontSize *
                      scale,
                  color: colors.onSurface,
                ),
              ),
              SizedBox(height: GalleryGeometryTokens.welcomeTitleGap * scale),
              Text(
                'Open a folder of RAW or JPEG files to browse it, star the '
                'keepers, mark the rejects, then copy or move what you kept.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: GalleryGeometryTokens.welcomeBodyFontSize * scale,
                  height: GalleryGeometryTokens.welcomeBodyLineHeight,
                  letterSpacing:
                      GalleryGeometryTokens.welcomeBodyLetterSpacingEm *
                      GalleryGeometryTokens.welcomeBodyFontSize *
                      scale,
                  color: colors.onSurfaceVariant,
                ),
              ),
              SizedBox(height: GalleryGeometryTokens.welcomeRuleGap * scale),
              Container(
                width: GalleryGeometryTokens.welcomeRuleWidth * scale,
                height: 1,
                color: colors.outline,
              ),
              SizedBox(height: GalleryGeometryTokens.welcomeRuleGap * scale),
              // Alone on its row (same axis rule as the desktop welcome): no
              // drop-hint / keyboard-shortcut line follows it on mobile.
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ElevatedButton.icon(
                    key: buttonKey,
                    onPressed: () => context.read<AppState>().openFolder(),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: colors.primary,
                      foregroundColor: palette.onAccent,
                      minimumSize: Size(
                        0,
                        GalleryGeometryTokens.welcomeButtonMinHeight * scale,
                      ),
                      padding: EdgeInsets.symmetric(
                        horizontal:
                            GalleryGeometryTokens
                                .welcomeButtonHorizontalPadding *
                            scale,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          GalleryGeometryTokens.welcomeButtonRadius * scale,
                        ),
                      ),
                    ),
                    icon: Icon(
                      Icons.folder_open,
                      size: GalleryGeometryTokens.welcomeButtonIconSize * scale,
                    ),
                    label: Text(
                      'Open Folder',
                      style: TextStyle(
                        fontSize: _welcomeButtonLabelFontSize * scale,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

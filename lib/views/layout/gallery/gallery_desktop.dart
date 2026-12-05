import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../services/image_pipeline/thumbnail_derivation.dart'
    show kSidebarThumbnailLongEdge;
import '../common/adaptive_geometry.dart';
import '../common/adaptive_region_stack.dart';
import '../common/exif_caption.dart';
import '../common/gutter_scaffold.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
import '../layout_theme.dart' show LayoutGeometryScope;
import '../main_surface.dart';
import 'gallery_column.dart';
import 'gallery_geometry.dart';

/// Constants for the dragged column width state, ruled R5a/R8 on 2026-09-01.
///
/// The lower bound moved from 180 to 90 — the resting gutter width — so
/// dragging fully left returns the strip to sitting BESIDE the photo at zero
/// image cost. The upper bound moved from 600 to 200, set by what the
/// thumbnail source can supply (200 physical px on the long edge), not taste.
/// Test key on the width-readout badge, so tests can assert it is absent at
/// rest and present while a drag is in flight.
const ValueKey<String> kGalleryWidthBadgeKey = ValueKey<String>(
  'gallery.width.badge',
);

/// Key on the gutter's `Positioned` slot in the desktop `Stack`, so that slot
/// can never be reconciled against a sibling `Positioned` (see the comment at
/// the width-readout child — that is what killed the resize drag).
const ValueKey<String> kGalleryColumnSlotKey = ValueKey<String>(
  'gallery.column.slot',
);

/// Test key on the resize handle's outer dead zone — the sliver of hit region
/// that lies over the photo viewport rather than inside the gutter.
const ValueKey<String> kGalleryHandleDeadZoneKey = ValueKey<String>(
  'gallery.handle.deadzone',
);

/// The desktop arrangement of the `gallery` theme (T6 of the gallery layout
/// plan).
///
/// Stateful because it owns the dragged column width — a theme-specific number
/// that a theme without a strip must not carry (T10 rules it out of
/// `MainScreen`). Everything this theme is allowed to arrange comes in as a
/// [MainSurface] with behaviours already resolved; this widget only positions.
///
/// ## The width readout badge while dragging
///
/// [GalleryColumn] reports only width deltas through [PhotoActions]-independent
/// [GalleryColumn.onWidthDelta]; it gives no pan-start/pan-end signal. The
/// desktop therefore infers "drag in flight" from the deltas themselves: the
/// first delta marks the badge active, and a [Timer] that is reset on every
/// delta hides it again a short while after the deltas stop (a drag stall, not
/// a persistent indicator). The badge is desktop-owned because the width and the
/// drag state both live here; it needs no column metadata (plan T6:841-843).
///
/// ## The reflow rule (USER RULING 2026-09-02, supersedes plan R5)
///
/// The viewport's left inset is the LIVE `columnWidth`. A widened gutter
/// pushes the photo instead of floating over it, so the strip never covers
/// any part of the image; the seam and the handle dead zone ride the same
/// edge. The photo is 1350 × 900 only at the resting width of 90 — above it
/// the photo is narrower by exactly the extra gutter width.
///
/// What this deliberately gives up, recorded so nobody "rediscovers" it as a
/// bug: the previous `min(columnWidth, 90)` inset kept the constraints the
/// viewport's internal `LayoutBuilder` sees CONSTANT during a drag, so
/// `setViewportSize` never changed mid-drag by construction. With a reflowing
/// viewport the reported decode target changes on every drag frame, and every
/// new long edge re-measures each file's cost in the pipeline. The user ruled that not overlapping the photo is
/// worth that, and the cost is paid back by the mitigation below rather than
/// by bringing the overlap back.
///
/// ## Holding the decode size still during a drag
///
/// The viewport is wrapped in a [DecodeSizeFreeze] carrying `dragActive`.
/// Layout still reflows on every frame — the photo visibly gives up width as
/// the gutter grows — but [PhotoViewport] keeps REPORTING and decoding at the
/// last settled target while the flag is true, so the reported long edge is
/// identical for the whole gesture and the real target lands once, when the
/// drag stalls; the image is `BoxFit.contain`, so a frame decoded at the
/// pre-drag target simply scales for the few hundred ms the drag lasts.
class GalleryDesktopSurface extends StatefulWidget {
  const GalleryDesktopSurface({super.key, required this.surface});

  final MainSurface surface;

  @override
  State<GalleryDesktopSurface> createState() => _GalleryDesktopSurfaceState();
}

class _GalleryDesktopSurfaceState extends State<GalleryDesktopSurface>
    with StripSizeDrag<GalleryDesktopSurface> {
  static Rect _rectOf(LayoutRegion region) => Rect.fromLTWH(
    region.rect.x,
    region.rect.y,
    region.rect.width,
    region.rect.height,
  );

  @override
  Widget build(BuildContext context) {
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
    final surface = widget.surface;
    final colors = Theme.of(context).colorScheme;
    final columnRect = _rectOf(layout['column']);

    // USER RULING 2026-09-02: a widened column PUSHES the photo, never covers
    // it; the layout's `viewport` region starts where `column` ends.
    return GutterScaffold(
      axis: layout.strip.axis,
      columnWidth: layout.columnWidth,
      columnRect: columnRect,
      viewportRect: _rectOf(layout['viewport']),
      // Reflow the layout every frame, but hold the DECODE target steady
      // until the drag stalls (see the class doc's trade-off note).
      viewport: PhotoPlacement.fromLayout(
        viewport: layout['viewport'].rect,
        photo: layout['photo'].rect,
        child: DecodeSizeFreeze(frozen: dragActive, child: surface.viewport),
      ),
      columnSlotKey: kGalleryColumnSlotKey,
      onWidthDelta: (delta) => onStripSizeDelta(delta, layout),
      outerHandleHitWidth: GalleryGeometryTokens.handleOverhang,
      outerHandleKey: kGalleryHandleDeadZoneKey,
      overlays: [
        // Hairline seam where the column ends and the photo begins.
        Positioned(
          left: columnRect.right,
          top: columnRect.top,
          height: columnRect.height,
          width: GalleryGeometryTokens.seamWidth,
          child: ColoredBox(color: colors.outlineVariant),
        ),
        // Caption, toast and width badge float over the photo; each is a
        // permanent region slot (never a conditional child, which would let
        // Flutter reconcile it against a sibling and kill the live drag).
        Positioned.fill(
          child: AdaptiveRegionStack(
            layout: layout,
            builders: {
              'caption': (context, region) => Align(
                alignment: Alignment.bottomRight,
                child: ExifCaption(
                  fileName: surface.identity?.displayName,
                  exif: surface.identity?.exif,
                  titleFontSize: layout.type.title,
                  detailFontSize: layout.type.detail,
                  metaFontSize: layout.type.meta,
                ),
              ),
              // The status line carries its own margins; it hangs from the
              // region's top edge and may extend below it.
              'statusToast': (context, region) => OverflowBox(
                alignment: Alignment.topCenter,
                minHeight: 0,
                maxHeight: double.infinity,
                child: surface.statusOverlay,
              ),
              'widthBadge': (context, region) =>
                  _buildWidthBadge(context, layout, colors),
            },
          ),
        ),
      ],
      column: GalleryColumn(
        surface: surface,
        layout: layout,
        onWidthDelta: (delta) => onStripSizeDelta(delta, layout),
      ),
    );
  }

  /// Width readout while dragging. It occupies a PERMANENT slot and empties
  /// itself when idle, so it never lingers over the photo at rest.
  Widget _buildWidthBadge(
    BuildContext context,
    AdaptiveLayout layout,
    ColorScheme colors,
  ) {
    if (!dragActive) return const SizedBox.shrink();
    return IgnorePointer(
      child: DecoratedBox(
        key: kGalleryWidthBadgeKey,
        decoration: ShapeDecoration(
          color: colors.surface,
          shape: StadiumBorder(side: BorderSide(color: colors.outlineVariant)),
        ),
        child: Center(
          child: Text(
            '${layout.columnWidth.round()} px',
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: layout.type.meta,
              letterSpacing:
                  GalleryGeometryTokens.widthBadgeLetterSpacingEm *
                  layout.type.meta,
              color: colors.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

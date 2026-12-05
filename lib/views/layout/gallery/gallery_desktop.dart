import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../common/exif_caption.dart';
import '../common/photo_viewport.dart';
import '../common/resizable_column.dart';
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
    with ResizableColumnDrag<GalleryDesktopSurface> {
  @override
  double get columnMinWidth => GalleryGeometryTokens.columnMinWidth;

  @override
  double get columnMaxWidth => GalleryGeometryTokens.columnMaxWidth;

  @override
  Widget build(BuildContext context) {
    final surface = widget.surface;
    // USER RULING 2026-09-02, superseding the R5 float rule: a widened gutter
    // must PUSH the photo, never cover it. The viewport's left inset is
    // therefore the LIVE column width, so the strip and the photo always
    // partition the window between them and nothing is overlapped. See the
    // class doc for the decode cost this trades away.
    final viewportLeft = columnWidth;
    final colors = Theme.of(context).colorScheme;

    // ⌘O / Ctrl+O — Open Folder. Used to be hard-coded here via
    // CallbackShortcuts because ShortcutBindings had no modifier
    // representation; now it is a real, chord-aware ShortcutAction dispatched
    // by main_screen.dart's handler (see ShortcutBindings.actionForChord),
    // same as every other shortcut. No per-theme wiring needed any more.
    return _buildStack(context, surface, viewportLeft, colors);
  }

  Widget _buildStack(
    BuildContext context,
    MainSurface surface,
    double viewportLeft,
    ColorScheme colors,
  ) {
    return Stack(
      children: [
        // The photo, inset by the live column width. Explicit insets only —
        // never Padding/FractionallySizedBox (R-D1).
        Positioned(
          left: viewportLeft,
          top: 0,
          right: 0,
          bottom: 0,
          // Reflow the layout every frame, but hold the DECODE target steady
          // until the drag stalls (see the class doc's trade-off note).
          child: DecodeSizeFreeze(frozen: dragActive, child: surface.viewport),
        ),
        // Hairline seam marking where the gutter ends and the photo begins
        // (mockup `.seam`). It rides the gutter's right edge, which is now
        // also the photo's left edge.
        Positioned(
          left: viewportLeft,
          top: 0,
          bottom: 0,
          width: GalleryGeometryTokens.seamWidth,
          child: ColoredBox(color: colors.outlineVariant),
        ),
        // R4 EXIF corner caption, bottom-right, museum-label manner.
        Positioned(
          right: GalleryGeometryTokens.captionRight,
          bottom: GalleryGeometryTokens.captionBottom,
          // The file name is the label's title line since the 2026-09-02
          // mockup revision; it used to live in the column's identity plate.
          child: ExifCaption(
            fileName: surface.identity?.displayName,
            exif: surface.identity?.exif,
          ),
        ),
        // Transient status toast, floats over the photo (mockup `.status`).
        Positioned(
          left: GalleryGeometryTokens.toastLeft,
          bottom: GalleryGeometryTokens.toastBottom,
          child: surface.statusOverlay,
        ),
        // Width readout while dragging (mockup `.wtag`, top 14 / right 14 /
        // radius 20 / padding 3v-10h / 10px). Shown only while a drag is in
        // flight, so it never lingers over the photo at rest.
        //
        // The width readout occupies a PERMANENT slot and empties itself when
        // idle; it must never be a `if (dragActive) Positioned(...)`
        // conditional child. Every child of this Stack is an unkeyed
        // `Positioned`, so `Widget.canUpdate` returns true between ANY pair of
        // them: inserting one mid-list shifts every following slot by one, and
        // Flutter then updates each surviving element with its NEIGHBOUR's
        // widget. The gutter's element (and with it the resize handle's
        // GestureDetector, and with it the live pan recognizer) was therefore
        // destroyed the instant the first delta set `dragActive` — which is
        // why a resize drag moved 1-2px and then went dead for the rest of the
        // gesture. Measured: a 60px drag delivered 4px before the fix and the
        // full 60px after it.
        Positioned(
          top: GalleryGeometryTokens.widthBadgeTop,
          right: GalleryGeometryTokens.widthBadgeRight,
          child: IgnorePointer(
            child: !dragActive
                ? const SizedBox.shrink()
                : Container(
                    key: kGalleryWidthBadgeKey,
                    padding: const EdgeInsets.symmetric(
                      horizontal:
                          GalleryGeometryTokens.widthBadgeHorizontalPadding,
                      vertical: GalleryGeometryTokens.widthBadgeVerticalPadding,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surface,
                      border: Border.all(color: colors.outlineVariant),
                      borderRadius: BorderRadius.circular(
                        GalleryGeometryTokens.widthBadgeRadius,
                      ),
                    ),
                    child: Text(
                      '${columnWidth.round()} px',
                      style: TextStyle(
                        fontSize: GalleryGeometryTokens.widthBadgeFontSize,
                        letterSpacing:
                            GalleryGeometryTokens.widthBadgeLetterSpacingEm *
                            GalleryGeometryTokens.widthBadgeFontSize,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
          ),
        ),
        // The gutter column + drag handle. Its own Positioned grows over the
        // photo while the viewport inset stays pinned (the float rule).
        Positioned(
          // Belt and braces against the slot-shift failure described above:
          // with a key, `canUpdate` is false against any other Stack child, so
          // this element can only ever be matched with itself — a future
          // conditional sibling cannot silently steal the gutter's element and
          // kill the live pan recognizer again.
          key: kGalleryColumnSlotKey,
          left: 0,
          top: 0,
          bottom: 0,
          width: columnWidth,
          child: GalleryColumn(
            surface: surface,
            width: columnWidth,
            onWidthDelta: onWidthDelta,
          ),
        ),
        // The outer half of the resize handle's hit region. The gutter's own
        // Stack clips, so it cannot hit-test past its right edge; without this
        // strip a pointer-down one or two pixels right of the grip lands in
        // the viewport's InteractiveViewer and becomes an image pan instead of
        // a resize. Last child, so it wins the hit test against the viewport;
        // it paints nothing and only forwards the same deltas the grip does.
        Positioned(
          key: kGalleryHandleDeadZoneKey,
          left: columnWidth,
          top: 0,
          bottom: 0,
          width: GalleryGeometryTokens.handleOverhang,
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeColumn,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanUpdate: (details) => onWidthDelta(details.delta.dx),
            ),
          ),
        ),
      ],
    );
  }
}

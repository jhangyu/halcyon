import 'package:ceyx/ceyx.dart' show CeyxDisplaySurfaceView;
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../../../models/photo_item.dart';
import '../../../perf/perf_log.dart'; // PERF-INSTRUMENTATION
import '../../../providers/app_state.dart';
import '../../../services/image_pipeline/image_preload_controller.dart'
    show fullSizeProviderFor;
import '../../../services/image_pipeline/original_decode_jobs.dart'
    show BytesOutput, ImageOutput, ScreenOutput, SurfaceOutput;
import '../../zoom_controller.dart';
import 'adaptive_geometry.dart' show LayoutRect, sizeClassFor;
import 'app_actions_menu.dart' show openFolderShortcutLabel;
import 'mouse_click_nav.dart';
import 'photo_thumbnail.dart' show HeldImage;
import 'swipe_nav.dart';
import '../darkroom/darkroom_empty_state.dart';
import '../gallery/gallery_palette.dart';
import '../layout_theme.dart';
import '../paper/paper_welcome.dart';

/// The photo itself: empty state, spinner, unreadable state or the
/// InteractiveViewer. Extracted from the old per-detail-view photo widget
/// (T2 of the gallery layout plan) so a layout theme can position it
/// without redrawing it.
class PhotoViewport extends StatefulWidget {
  /// Zoom state, owned by `MainScreen` so it outlives photo switches.
  final ZoomController zoom;

  const PhotoViewport({super.key, required this.zoom});

  @override
  State<PhotoViewport> createState() => _PhotoViewportState();
}

class _PhotoViewportState extends State<PhotoViewport>
    with SingleTickerProviderStateMixin {
  late AnimationController _animController;
  Animation<Matrix4>? _zoomAnimation;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
    );
    _animController.addListener(() {
      if (_zoomAnimation != null) {
        widget.zoom.transformCtrl.value = _zoomAnimation!.value;
      }
    });
    widget.zoom.addListener(_onZoomRequested);
  }

  @override
  void didUpdateWidget(PhotoViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.zoom != widget.zoom) {
      oldWidget.zoom.removeListener(_onZoomRequested);
      widget.zoom.addListener(_onZoomRequested);
    }
  }

  /// Consumes the controller's one-shot animation request. This runs off the
  /// controller's notification rather than from `build()`, so the flag is
  /// cleared immediately by its only consumer instead of via a post-frame
  /// callback, and no zoom state is written during a build.
  void _onZoomRequested() {
    final zoom = widget.zoom;
    final target = zoom.targetMatrix;
    if (!zoom.shouldAnimateZoom || target == null) return;
    zoom.shouldAnimateZoom = false;

    _zoomAnimation =
        Matrix4Tween(begin: zoom.transformCtrl.value, end: target).animate(
          CurvedAnimation(parent: _animController, curve: Curves.fastOutSlowIn),
        );
    _animController.forward(from: 0);
  }

  @override
  void dispose() {
    widget.zoom.removeListener(_onZoomRequested);
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();

    if (state.items.isEmpty) {
      // Each theme draws its own welcome screen (gallery frame 7, paper
      // frame 8, darkroom frame 6). The old stock Material fallback was
      // removed 2026-09-02: the exhaustive switch guarantees every theme
      // resolves to a real welcome screen, and a new enum case fails to
      // compile here until it declares one.
      switch (state.layoutThemeId) {
        case LayoutThemeId.gallery:
          return const _GalleryEmptyState();
        case LayoutThemeId.paper:
          return const PaperEmptyState();
        case LayoutThemeId.darkroom:
          return const DarkroomEmptyState();
      }
    }

    final currentId = state.selectedItemID;
    final item = state.currentItem;

    if (currentId == null || item == null) {
      return const Center(child: CircularProgressIndicator());
    }

    // Mouse-click navigation (spec §4.1): wraps the photo-present Stack only,
    // so the empty-folder branch above never feeds it. Sits above the
    // ValueListenableBuilder (survives unreadable/spinner swaps mid-press)
    // and outside InteractiveViewer (travel measured in screen pixels).
    return MouseClickNav(
      // Swipe navigation: also outside InteractiveViewer, never writes zoom.
      child: SwipeNav(
        zoom: widget.zoom,
        child: Stack(
          children: [
            // Viewer Area
            //
            // PHASE 5: the viewer subtree repaints off the SELECTED ITEM'S OWN
            // payload state, not off every app-wide notification. The state value
            // itself is deliberately unused below -- what to paint is still
            // decided by AppState's existing getters (full-size readiness /
            // failure), which are the pipeline's single
            // source of truth; the
            // listenable only says WHEN to re-read them. Reading them inside this
            // builder is what makes the read fresh.
            //
            // The screen output of queue 1 is the second trigger: an output
            // that lands changes what to paint without any payload-state
            // change.
            Positioned.fill(
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  state.payloadStateFor(currentId),
                  state.screenOutputChanged,
                ]),
                builder: (context, _) => state.currentItemFailed
                    ? _buildUnreadable(item)
                    : _buildZoomableViewer(
                        state.currentItemHasFullSize,
                        currentId, // PERF-INSTRUMENTATION
                        state.currentScreenOutput,
                        state.displayProvider,
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // PERF-INSTRUMENTATION: measures provider resolve (bytes-in-cache ->
  // decoded -> painted), tagged with which tier actually resolved. Keyed by
  // "id:tier" (not just id) so a later tier-2 upgrade for the SAME id
  // WITHIN THE SAME switch (after an earlier interim resolve) is logged as
  // its own event, matching the round-2 parser's tier2-UPGRADE classification.
  //
  // Scope: _perfTrackedKeys must be cleared per SWITCH (per new selection),
  // not once for the whole process lifetime. An earlier version only ever
  // cleared it at construction, so once a given (id, tier) pair had been
  // seen -- e.g. during the paced pass -- it never fired again for that same
  // id/tier revisited in a later switch (e.g. the rapid pass re-walking the
  // same photo set), silently producing zero `image.resolved` events for
  // every switch after the first pass. Detected via round-2's own report
  // shape (n=24 resolved=24 per pass, i.e. one full re-emit per pass) not
  // matching a live run's near-zero rapid-pass resolved count.
  /// The last decode target reported while the layout was NOT mid-drag.
  /// Reused verbatim for every frozen frame, so the long edge reported to the
  /// pipeline does not churn across a whole drag.
  (int, int)? _settledTarget;

  String? _perfSpinnerId;
  String? _perfLastTrackedId;
  Set<String> _perfTrackedKeys = {};
  final Map<String, int> _perfOccCount = {};

  // Called once per NEW selection (id change), before any per-build perf
  // tracking, so the dedupe set resets at switch boundaries instead of
  // persisting for the process lifetime.
  void _perfResetForSwitch(String id) {
    if (!PerfLog.enabled) return;
    if (_perfLastTrackedId == id) return;
    _perfLastTrackedId = id;
    _perfTrackedKeys = {};
  }

  void _perfSpinner(String id) {
    if (!PerfLog.enabled) return;
    if (_perfSpinnerId != id) {
      _perfSpinnerId = id;
      PerfLog.log('view.spinner|$id');
    }
  }

  void _perfTrack(
    BuildContext context,
    String id,
    ImageProvider provider,
    int tier,
  ) {
    if (!PerfLog.enabled) return;
    final key = '$id:$tier';
    if (_perfTrackedKeys.contains(key)) return;
    _perfTrackedKeys.add(key);
    final occ = _perfOccCount.update(id, (v) => v + 1, ifAbsent: () => 0);
    final t0 = PerfLog.us;

    // Resolves through the SAME provider object (and therefore the same
    // ImageStream/ImageCache key+configuration) as the Image widget below,
    // so this observes the real decode/cache-hit rather than causing an
    // extra one.
    final stream = provider.resolve(createLocalImageConfiguration(context));
    late ImageStreamListener listener;
    listener = ImageStreamListener((info, sync) {
      PerfLog.log(
        'image.resolved|$id|occ=$occ|tier=$tier|sync=$sync'
        '|dur=${PerfLog.us - t0}',
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        PerfLog.log('image.painted|$id|tier=$tier|dur=${PerfLog.us - t0}');
        PerfLog.onImageReady?.call(id);
      });
      WidgetsBinding.instance.scheduleFrame();
      stream.removeListener(listener);
      // R7 (l1l2): the SDK hands each listener its OWN clone; the listener owns it.
      info.dispose();
    });
    stream.addListener(listener);
  }

  // Kept for the non-gallery branch above and for the unreadable state.
  //
  // Shown instead of the otherwise-permanent spinner when the file is
  // unreadable (AppState.currentItemFailed).
  Widget _buildUnreadable(PhotoItem item) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.broken_image_outlined, size: 64),
          const SizedBox(height: 12),
          Text('無法讀取「${item.displayName}」\n檔案可能已損毀或格式不支援'),
        ],
      ),
    );
  }

  Widget _buildZoomableViewer(
    bool useFullSize,
    String currentId, // PERF-INSTRUMENTATION
    ScreenOutput? output, // AppState.currentScreenOutput
    ImageProvider? displayProvider, // AppState.displayProvider
  ) {
    _perfResetForSwitch(currentId); // PERF-INSTRUMENTATION
    // ONE decoded tier (memory.md AD-072): the full-size entry. Before that
    // the view shows a spinner, never
    // the sidebar thumbnail. No viewport-resolution decode is ever started
    // here.
    // The queue-1 screen output wins over the queue-3 provider.
    final ImageProvider? provider = output != null ? null : displayProvider;
    if (output == null && provider == null) {
      _perfSpinner(currentId); // PERF-INSTRUMENTATION
      return const Center(child: CircularProgressIndicator());
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final center = Offset(
          constraints.maxWidth / 2,
          constraints.maxHeight / 2,
        );
        // Silently update layout center: a plain field write, deliberately
        // NOT a notifying setter -- notifying from inside a LayoutBuilder
        // builder would rebuild forever.
        widget.zoom.lastKnownCenter = center;

        // Decode target = window logical size x devicePixelRatio, reported
        // to AppState as the long edge the pipeline asks its loader for.
        //
        // While a gutter drag is in flight the layout reflows on every frame
        // (see GalleryDesktopSurface's reflow rule), so this target would
        // change on every frame too, and every new long edge re-measures each
        // file's cost (PrefetchScheduler's per-long-edge memo).
        // `DecodeSizeFreeze` marks those frames: the last settled target is
        // reported for the whole gesture and the real one lands once, when
        // the drag stalls. The layout itself is never frozen.
        final devicePixelRatio = MediaQuery.of(context).devicePixelRatio;
        final liveWidth = (constraints.maxWidth * devicePixelRatio).round();
        final liveHeight = (constraints.maxHeight * devicePixelRatio).round();

        final frozen = DecodeSizeFreeze.of(context) && _settledTarget != null;
        final targetWidth = frozen ? _settledTarget!.$1 : liveWidth;
        final targetHeight = frozen ? _settledTarget!.$2 : liveHeight;
        if (!frozen) _settledTarget = (liveWidth, liveHeight);
        context.read<AppState>().setViewportSize(targetWidth, targetHeight);

        final Widget image;
        if (output != null) {
          // Same contain fit as the Image below.
          image = switch (output) {
            SurfaceOutput(:final surface) => CeyxDisplaySurfaceView(
              surface: surface,
            ),
            ImageOutput(image: final held) => HeldImage(
              image: held,
              fit: BoxFit.contain,
            ),
            BytesOutput(:final bytes) => Image(
              image: fullSizeProviderFor(bytes),
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: (context, error, stackTrace) =>
                  const Icon(Icons.broken_image, size: 64),
            ),
          };
        } else {
          // PERF-INSTRUMENTATION: tier 2 = full resolution, 1 = interim.
          _perfTrack(context, currentId, provider!, useFullSize ? 2 : 1);
          image = Image(
            image: provider,
            fit: BoxFit.contain,
            gaplessPlayback:
                true, // Prevent flickering when switching images/tiers
            errorBuilder: (context, error, stackTrace) =>
                const Icon(Icons.broken_image, size: 64),
          );
        }

        return MouseRegion(
          onHover: (event) {
            widget.zoom.pointerPosition = event.localPosition;
          },
          onExit: (event) {
            widget.zoom.pointerPosition = null;
          },
          child: InteractiveViewer(
            transformationController: widget.zoom.transformCtrl,
            minScale: 1.0,
            maxScale: 5.0,
            trackpadScrollCausesScale: true,
            child: WindowCentredPhoto(
              windowCentreX: PhotoPlacement.windowCentreXOf(context),
              child: image,
            ),
          ),
        );
      },
    );
  }
}

/// Where the photo sits inside the viewport (INVARIANTS.md INV-29, D4): the
/// photo is centred on the whole window, not on the area beside the column.
/// Every surface wraps its viewport in this; the viewer throws without one.
///
/// It gives the viewer the window centre measured from the viewport's left
/// edge ([windowCentreXOf]); [WindowCentredPhoto] places a photo of any
/// aspect ratio from it.
///
/// It also draws the layout's photo frame: an empty box at `layout['photo']`
/// keyed `ValueKey('layout.photo')`, the one widget for that region, so the
/// surface checks measure the photo rectangle like every other region. The
/// frame paints nothing and takes no pointer; it is where
/// [WindowCentredPhoto] puts a 3:2 photo.
class PhotoPlacement extends StatelessWidget {
  const PhotoPlacement.fromLayout({
    super.key,
    required this.viewport,
    required this.photo,
    required this.child,
  });

  /// The key of the photo frame: `ValueKey('layout.photo')`.
  static const ValueKey<String> photoKey = ValueKey<String>('layout.photo');

  /// `layout['viewport'].rect`.
  final LayoutRect viewport;

  /// `layout['photo'].rect`.
  final LayoutRect photo;

  final Widget child;

  /// The window's horizontal centre, in the viewport's own coordinates.
  static double windowCentreXOf(BuildContext context) {
    final placement = context
        .dependOnInheritedWidgetOfExactType<_WindowCentre>();
    if (placement == null) {
      throw FlutterError(
        'PhotoPlacement.windowCentreXOf: expected a PhotoPlacement ancestor '
        '(every surface wraps its viewport in PhotoPlacement.fromLayout), '
        'found none above ${context.widget.runtimeType}',
      );
    }
    return placement.windowCentreX;
  }

  @override
  Widget build(BuildContext context) {
    final window = LayoutGeometryScope.of(context);
    return _WindowCentre(
      windowCentreX: window.logicalWidth / 2 - viewport.x,
      child: Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: [
          child,
          Positioned(
            key: photoKey,
            left: photo.x - viewport.x,
            top: photo.y - viewport.y,
            width: photo.width,
            height: photo.height,
            child: const SizedBox.expand(),
          ),
        ],
      ),
    );
  }
}

class _WindowCentre extends InheritedWidget {
  const _WindowCentre({required this.windowCentreX, required super.child});

  final double windowCentreX;

  @override
  bool updateShouldNotify(_WindowCentre oldWidget) =>
      windowCentreX != oldWidget.windowCentreX;
}

/// Contains [child] (a photo of any aspect ratio) in the box it is given (the
/// viewport) and places it by the layout module's photo rule: centred on the
/// window horizontally ([windowCentreX], viewport coordinates), moved only as
/// far as needed to stay inside the viewport; centred vertically in the
/// viewport. For a 3:2 photo this is exactly `layout['photo']`.
///
/// The aspect ratio is the child's own size under no constraints (an
/// [Image] or a display surface view reports its pixel size), so a photo that
/// loads later lays the box out again.
class WindowCentredPhoto extends SingleChildRenderObjectWidget {
  const WindowCentredPhoto({
    super.key,
    required this.windowCentreX,
    required super.child,
  });

  final double windowCentreX;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderWindowCentredPhoto(windowCentreX);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderWindowCentredPhoto renderObject,
  ) {
    renderObject.windowCentreX = windowCentreX;
  }
}

/// The render box of [WindowCentredPhoto].
class RenderWindowCentredPhoto extends RenderShiftedBox {
  RenderWindowCentredPhoto(this._windowCentreX) : super(null);

  double _windowCentreX;
  set windowCentreX(double value) {
    if (value == _windowCentreX) return;
    _windowCentreX = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    final child = this.child;
    if (child == null) return;
    // Dry layout ties the child's later relayout (a photo that finishes
    // loading) back to this box.
    final natural = child.getDryLayout(const BoxConstraints());
    if (natural.isEmpty) {
      child.layout(BoxConstraints.tight(Size.zero));
      (child.parentData! as BoxParentData).offset = Offset.zero;
      return;
    }
    final scale = math.min(
      size.width / natural.width,
      size.height / natural.height,
    );
    final drawn = natural * scale;
    child.layout(BoxConstraints.tight(drawn));
    // max/min, not clamp: a photo that fills the viewport leaves a free
    // width of zero give or take rounding, which clamp rejects.
    (child.parentData! as BoxParentData).offset = Offset(
      math.max(
        0,
        math.min(
          _windowCentreX - drawn.width / 2,
          size.width - drawn.width,
        ),
      ),
      (size.height - drawn.height) / 2,
    );
  }
}

/// Marks the frames during which the decode target must be held steady.
///
/// The user's 2026-09-02 ruling made the gallery viewport reflow as the gutter
/// is dragged, which is a layout change per frame. Layout is cheap; a changed
/// decode target is not — every new long edge re-measures each file's cost in
/// the pipeline. A surface that reflows continuously wraps its viewport in
/// this with `frozen: true` for the duration, and [PhotoViewport] keeps
/// reporting the last settled size until it turns false again.
///
/// Absent (no ancestor) means "never frozen", so every other surface and every
/// test that does not care is unaffected.
class DecodeSizeFreeze extends InheritedWidget {
  const DecodeSizeFreeze({
    super.key,
    required this.frozen,
    required super.child,
  });

  final bool frozen;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<DecodeSizeFreeze>()
          ?.frozen ??
      false;

  @override
  bool updateShouldNotify(DecodeSizeFreeze oldWidget) =>
      oldWidget.frozen != frozen;
}

/// The `gallery` theme's welcome screen — the state the app opens in
/// (mockup frame 7, `c1-desktop-{light,dark}.html:401-446`, added 2026-09-02).
///
/// Drawn from the parts every other frame already uses and no others: the
/// mount rectangle of the print, the wall-label typography of the EXIF
/// caption, the 44px hairline, and the accent button. The composition is the
/// app with nothing in it, so the layout the user is about to get is legible
/// before they open anything.
///
/// ALIGNMENT (user review of frame 7): every item sits on ONE centred axis.
/// The button is alone on its row — it must never share a [Row] with the
/// shortcut hint, because a centred row centres THE ROW, pushing the button
/// off-axis by half the hint's width. The shortcut lives inside the centred
/// drop-hint line below instead.
class _GalleryEmptyState extends StatelessWidget {
  const _GalleryEmptyState();

  /// Test handles for the single-axis assertion and element checks.
  static const Key mountKey = Key('galleryEmptyMount');
  static const Key buttonKey = Key('galleryEmptyOpenFolder');
  static const Key hintKey = Key('galleryEmptyDropHint');

  // Lengths at chrome scale 1 (the gallery welcome mockup), each drawn
  // times the layout's chrome scale s (T4, ruling 10).
  static const double _mountWidth = 432;
  static const double _mountHeight = 288;
  static const double _mountInset = 11;
  static const double _afterMountGap = 38;
  static const double _kickerFontSize = 9;
  static const double _kickerGap = 11;
  static const double _titleFontSize = 19;
  static const double _titleGap = 8;
  static const double _bodyMaximumWidth = 392;
  static const double _bodyFontSize = 12;
  static const double _ruleGapAbove = 20;
  static const double _ruleWidth = 44;
  static const double _ruleGapBelow = 18;
  static const double _buttonHorizontalPadding = 18;
  static const double _buttonVerticalPadding = 9;
  static const double _buttonRadius = 4;
  static const double _buttonIconSize = 15;
  static const double _buttonLabelFontSize = 14;
  static const double _hintGap = 14;
  static const double _hintFontSize = 10.5;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final palette = GalleryPalette.of(context);
    final geometry = LayoutGeometryScope.of(context);
    final scale = sizeClassFor(
      geometry.logicalWidth,
      geometry.logicalHeight,
      geometry.inputKind,
    ).chromeScale;

    return ColoredBox(
      color: palette.mat, // --mat, the mount wall
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // An empty mount at the photo's own 3:2, so the shape is a promise.
            Container(
              key: mountKey,
              width: _mountWidth * scale,
              height: _mountHeight * scale,
              decoration: BoxDecoration(
                color: theme.scaffoldBackgroundColor, // --canvas
                border: Border.all(color: colors.outline), // --hair-strong
              ),
              child: Padding(
                padding: EdgeInsets.all(_mountInset * scale),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: colors.outlineVariant), // --hair
                  ),
                ),
              ),
            ),
            SizedBox(height: _afterMountGap * scale),
            Text(
              // `.empty .kicker{text-transform:uppercase}` — the mockup's own
              // casing, applied here rather than to the literal so the word
              // stays readable as the product name in source.
              'Halcyon'.toUpperCase(),
              style: TextStyle(
                fontSize: _kickerFontSize * scale,
                letterSpacing: 0.22 * _kickerFontSize * scale,
                color: palette.textFaint,
              ),
            ),
            SizedBox(height: _kickerGap * scale),
            Text(
              'No folder open',
              style: TextStyle(
                fontSize: _titleFontSize * scale,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.01 * _titleFontSize * scale,
                color: colors.onSurface,
              ),
            ),
            SizedBox(height: _titleGap * scale),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: _bodyMaximumWidth * scale),
              child: Text(
                'Open a folder of RAW or JPEG files to browse it, star the '
                'keepers, mark the rejects, then copy or move what you kept.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: _bodyFontSize * scale,
                  height: 1.6,
                  letterSpacing: 0.02 * _bodyFontSize * scale,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
            SizedBox(height: _ruleGapAbove * scale),
            Container(
              width: _ruleWidth * scale,
              height: 1,
              color: colors.outline,
            ),
            SizedBox(height: _ruleGapBelow * scale),
            // Alone on its row, shrink-wrapped: the axis rule above.
            FilledButton.icon(
              key: buttonKey,
              onPressed: () => context.read<AppState>().openFolder(),
              style: FilledButton.styleFrom(
                backgroundColor: colors.primary,
                foregroundColor: palette.onAccent, // --on-accent, AA on both
                padding: EdgeInsets.symmetric(
                  horizontal: _buttonHorizontalPadding * scale,
                  vertical: _buttonVerticalPadding * scale,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(_buttonRadius * scale),
                ),
                textStyle: TextStyle(fontSize: _buttonLabelFontSize * scale),
              ),
              icon: Icon(Icons.folder_open, size: _buttonIconSize * scale),
              label: const Text('Open Folder'),
            ),
            SizedBox(height: _hintGap * scale),
            // One centred hint line; the shortcut is separated by colour and a
            // word space only — trailing letter-spacing on the last glyph would
            // shift the whole line off the axis.
            Text.rich(
              key: hintKey,
              TextSpan(
                children: [
                  TextSpan(
                    // Same chord the menu advertises, written for this
                    // platform (see openFolderShortcutLabel).
                    text: openFolderShortcutLabel(),
                    style: TextStyle(color: colors.onSurfaceVariant),
                  ),
                  const TextSpan(text: ' or drop a folder onto the window'),
                ],
              ),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: _hintFontSize * scale,
                letterSpacing: 0.06 * _hintFontSize * scale,
                color: palette.textFaint,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

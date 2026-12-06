// One-finger horizontal drag on an unzoomed photo → next/previous photo, with
// phone-gallery motion: the photo follows the finger and the neighbour in the
// swipe direction slides in beside it. Raw `Listener` outside the gesture
// arena (like MouseClickNav), so it never steals the one-finger pan of the
// zoomed photo. All decisions live in swipe_decision.dart; this file only
// tracks the pointer and moves the photos.
//
// One translation drives both photos: the child sits at `_offset`, the side
// photo (drawn by id with NeighbourPhoto) at `_offset + _side * width`. On a
// committed release the selection moves at once; in the same setState the
// child (now the new current) is re-placed where the incoming neighbour was
// and the side photo becomes the outgoing old id, so nothing jumps. Then
// `_offset` animates to 0.
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import '../../zoom_controller.dart';
import 'neighbour_photo.dart';
import 'swipe_decision.dart';

/// Settle animation after release (slide back, or the full slide to the
/// neighbour).
const Duration kSwipeSettleDuration = Duration(milliseconds: 250);

/// Wraps the photo-present content; reads the zoom scale from [zoom].
class SwipeNav extends StatefulWidget {
  const SwipeNav({super.key, required this.zoom, required this.child});
  final ZoomController zoom;
  final Widget child;

  @override
  State<SwipeNav> createState() => _SwipeNavState();
}

class _SwipeNavState extends State<SwipeNav>
    with SingleTickerProviderStateMixin {
  late final AnimationController _settle =
      AnimationController(vsync: this, duration: kSwipeSettleDuration)
        ..addListener(_onSettleTick)
        ..addStatusListener(_onSettleStatus);

  int _pointersDown = 0;
  int? _pointer; // the armed pointer; null = not tracking
  Offset _downPos = Offset.zero;
  SwipeAxis _axis = SwipeAxis.undecided;
  VelocityTracker? _velocity;
  String? _armedId;
  String? _previousId;
  String? _nextId;

  double _offset = 0; // child translate (logical px)
  double _settleFrom = 0;
  String? _sideId; // photo drawn beside the child; null = none
  double _side = 0; // -1 = left of the child, +1 = right (in widths)

  void _onSettleTick() => setState(
        () => _offset =
            _settleFrom * (1 - Curves.easeOut.transform(_settle.value)),
      );

  void _onSettleStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) setState(() => _sideId = null);
  }

  void _onDown(PointerDownEvent e) {
    _pointersDown++;
    if (_pointer != null) {
      _abort(); // second pointer: pinch proceeds as today
      return;
    }
    final state = context.read<AppState>();
    final id = state.selectedItemID;
    if (id == null) return;
    final size = MediaQuery.sizeOf(context);
    final inset = MediaQuery.systemGestureInsetsOf(context);
    if (!canArmSwipe(
      kind: e.kind,
      buttons: e.buttons,
      pointersDown: _pointersDown,
      zoomScale: widget.zoom.transformCtrl.value.getMaxScaleOnAxis(),
      inSystemGestureInset:
          e.position.dx < inset.left || e.position.dx > size.width - inset.right,
    )) {
      return;
    }
    final items = state.items;
    final index = items.indexWhere((item) => item.id == id);
    _pointer = e.pointer;
    _downPos = e.position;
    _axis = SwipeAxis.undecided;
    _armedId = id;
    _previousId = index > 0 ? items[index - 1].id : null;
    _nextId =
        index >= 0 && index < items.length - 1 ? items[index + 1].id : null;
    _velocity = VelocityTracker.withKind(e.kind)
      ..addPosition(e.timeStamp, e.position);
    // ponytail: a touch during the settle jumps it to rest; catching the
    // photo mid-slide needs the settle position carried into the drag.
    _rest();
  }

  void _onMove(PointerMoveEvent e) {
    if (e.pointer != _pointer) return;
    if (context.read<AppState>().selectedItemID != _armedId) {
      _abort(); // selection changed from elsewhere
      return;
    }
    _velocity!.addPosition(e.timeStamp, e.position);
    final travel = e.position - _downPos;
    if (_axis == SwipeAxis.undecided) _axis = lockAxis(travel);
    if (_axis != SwipeAxis.horizontal) return;
    final offset = swipeOffset(
      travel.dx,
      hasPrevious: _previousId != null,
      hasNext: _nextId != null,
    );
    setState(() {
      _offset = offset;
      _side = offset < 0 ? 1 : -1;
      _sideId = offset < 0 ? _nextId : (offset > 0 ? _previousId : null);
    });
  }

  void _onUp(PointerUpEvent e) {
    _pointersDown = _pointersDown > 0 ? _pointersDown - 1 : 0;
    if (e.pointer != _pointer) return;
    final wasHorizontal = _axis == SwipeAxis.horizontal;
    final sameSelection =
        context.read<AppState>().selectedItemID == _armedId;
    _pointer = null;
    if (!wasHorizontal || !sameSelection) {
      _rest();
      return;
    }
    _velocity!.addPosition(e.timeStamp, e.position);
    final dx = e.position.dx - _downPos.dx;
    final width = context.size!.width;
    final outcome = resolveSwipe(
      dx: dx,
      velocityX: _velocity!.getVelocity().pixelsPerSecond.dx,
      viewportWidth: width,
      hasPrevious: _previousId != null,
      hasNext: _nextId != null,
    );
    final state = context.read<AppState>();
    if (MediaQuery.disableAnimationsOf(context)) {
      _navigate(state, outcome);
      _rest();
      return;
    }
    setState(() {
      // The child becomes the new current at the incoming photo's position;
      // the side slot takes the outgoing (old current) photo.
      switch (outcome) {
        case SwipeOutcome.next:
          _offset += width;
          _side = -1;
          _sideId = _armedId;
        case SwipeOutcome.previous:
          _offset -= width;
          _side = 1;
          _sideId = _armedId;
        case SwipeOutcome.cancel:
          break;
      }
    });
    _navigate(state, outcome); // same frame as the re-placement above
    _settleFrom = _offset;
    _settle.forward(from: 0);
  }

  void _navigate(AppState state, SwipeOutcome outcome) {
    switch (outcome) {
      case SwipeOutcome.next:
        state.nextPhoto();
      case SwipeOutcome.previous:
        state.previousPhoto();
      case SwipeOutcome.cancel:
        break;
    }
  }

  void _onCancel(PointerCancelEvent e) {
    _pointersDown = _pointersDown > 0 ? _pointersDown - 1 : 0;
    if (e.pointer == _pointer) _abort();
  }

  void _abort() {
    _pointer = null;
    _rest();
  }

  void _rest() {
    _settle.stop();
    if (_offset != 0 || _sideId != null) {
      setState(() {
        _offset = 0;
        _sideId = null;
      });
    }
  }

  @override
  void dispose() {
    _settle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sideId = _sideId;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: _onUp,
      onPointerCancel: _onCancel,
      // Clip so the side photo never paints over the panels around the photo.
      child: ClipRect(
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            // Always index 0 with the same wrapper: the child keeps its state.
            Transform.translate(
              offset: Offset(_offset, 0),
              child: widget.child,
            ),
            if (sideId != null)
              Positioned.fill(
                child: IgnorePointer(
                  child: Transform.translate(
                    offset: Offset(_offset, 0),
                    child: FractionalTranslation(
                      translation: Offset(_side, 0),
                      child: NeighbourPhoto(
                        key: ValueKey(sideId),
                        photoId: sideId,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

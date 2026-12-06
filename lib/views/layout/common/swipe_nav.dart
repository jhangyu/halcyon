// One-finger horizontal drag on an unzoomed photo → next/previous photo.
// Raw `Listener` outside the gesture arena (like MouseClickNav), so it never
// steals the one-finger pan of the zoomed photo. All decisions live in
// swipe_decision.dart; this file only tracks the pointer and moves the child.
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import '../../zoom_controller.dart';
import 'swipe_decision.dart';

/// Settle animation after release (snap back, or the new photo settling in).
const Duration kSwipeSettleDuration = Duration(milliseconds: 150);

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
        ..addListener(_onSettleTick);

  int _pointersDown = 0;
  int? _pointer; // the armed pointer; null = not tracking
  Offset _downPos = Offset.zero;
  SwipeAxis _axis = SwipeAxis.undecided;
  VelocityTracker? _velocity;
  String? _armedId;
  bool _hasPrevious = false;
  bool _hasNext = false;

  double _offset = 0; // visual translate (logical px)
  double _settleFrom = 0;

  void _onSettleTick() => setState(
        () => _offset =
            _settleFrom * (1 - Curves.easeOut.transform(_settle.value)),
      );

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
    final index = state.items.indexWhere((item) => item.id == id);
    _settle.stop();
    _pointer = e.pointer;
    _downPos = e.position;
    _axis = SwipeAxis.undecided;
    _armedId = id;
    _hasPrevious = index > 0;
    _hasNext = index >= 0 && index < state.items.length - 1;
    _velocity = VelocityTracker.withKind(e.kind)
      ..addPosition(e.timeStamp, e.position);
    setState(() => _offset = 0);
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
    setState(() => _offset = swipeOffset(
          travel.dx,
          hasPrevious: _hasPrevious,
          hasNext: _hasNext,
        ));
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
    final outcome = resolveSwipe(
      dx: dx,
      velocityX: _velocity!.getVelocity().pixelsPerSecond.dx,
      viewportWidth: context.size!.width,
      hasPrevious: _hasPrevious,
      hasNext: _hasNext,
    );
    final state = context.read<AppState>();
    switch (outcome) {
      case SwipeOutcome.next:
        state.nextPhoto();
      case SwipeOutcome.previous:
        state.previousPhoto();
      case SwipeOutcome.cancel:
        break;
    }
    if (MediaQuery.disableAnimationsOf(context)) {
      _rest();
    } else {
      _settleFrom = _offset;
      _settle.forward(from: 0);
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
    if (_offset != 0) setState(() => _offset = 0);
  }

  @override
  void dispose() {
    _settle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onDown,
        onPointerMove: _onMove,
        onPointerUp: _onUp,
        onPointerCancel: _onCancel,
        child: Transform.translate(
          offset: Offset(_offset, 0),
          child: widget.child,
        ),
      );
}

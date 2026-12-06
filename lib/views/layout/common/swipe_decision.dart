import 'package:flutter/gestures.dart';

/// Zoom scales above 1 by more than this count as zoomed (no photo switch).
const double kSwipeZoomEpsilon = 0.001;

/// Horizontal travel must exceed vertical travel by this factor to lock.
const double kSwipeAxisRatio = 2.0;

/// Fraction of the viewport width that commits a switch on lift.
const double kSwipeCommitFraction = 0.25;

/// Release speed (logical px/s) that commits a switch.
const double kSwipeFlingVelocity = 700;

/// Visual factor applied to travel toward a missing neighbour.
const double kSwipeEdgeResistance = 0.3;

enum SwipeAxis { undecided, horizontal, rejected }

enum SwipeOutcome { next, previous, cancel }

/// Pointer-down gate. Touch and stylus only (user ruling 2026-12-06): both
/// touch the screen; mouse and trackpad never arm a swipe.
bool canArmSwipe({
  required PointerDeviceKind kind,
  required int buttons,
  required int pointersDown,
  required double zoomScale,
  required bool inSystemGestureInset,
}) {
  final isTouchLike =
      kind == PointerDeviceKind.touch || kind == PointerDeviceKind.stylus;
  return isTouchLike &&
      (buttons & ~kPrimaryButton) == 0 &&
      pointersDown == 1 &&
      zoomScale <= 1 + kSwipeZoomEpsilon &&
      !inSystemGestureInset;
}

/// Axis lock; `undecided` while travel.distance <= kTouchSlop.
SwipeAxis lockAxis(Offset travel) {
  if (travel.distance <= kTouchSlop) return SwipeAxis.undecided;
  return travel.dx.abs() >= kSwipeAxisRatio * travel.dy.abs()
      ? SwipeAxis.horizontal
      : SwipeAxis.rejected;
}

/// Visual offset for raw horizontal travel (applies edge resistance).
double swipeOffset(
  double dx, {
  required bool hasPrevious,
  required bool hasNext,
}) {
  final missingNeighbour = dx < 0 ? !hasNext : !hasPrevious;
  return missingNeighbour ? dx * kSwipeEdgeResistance : dx;
}

/// Lift decision. Direction comes from [dx]; a release velocity against it
/// cancels.
SwipeOutcome resolveSwipe({
  required double dx,
  required double velocityX,
  required double viewportWidth,
  required bool hasPrevious,
  required bool hasNext,
}) {
  if (dx == 0) return SwipeOutcome.cancel;
  final toNext = dx < 0;
  if (toNext ? !hasNext : !hasPrevious) return SwipeOutcome.cancel;
  final againstTravel = toNext ? velocityX > 0 : velocityX < 0;
  if (againstTravel && velocityX.abs() >= kSwipeFlingVelocity) {
    return SwipeOutcome.cancel;
  }
  final committed = dx.abs() >= kSwipeCommitFraction * viewportWidth ||
      velocityX.abs() >= kSwipeFlingVelocity && !againstTravel;
  if (!committed) return SwipeOutcome.cancel;
  return toNext ? SwipeOutcome.next : SwipeOutcome.previous;
}

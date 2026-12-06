import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/views/layout/common/swipe_decision.dart';

bool _arm({
  PointerDeviceKind kind = PointerDeviceKind.touch,
  int buttons = kPrimaryButton,
  int pointersDown = 1,
  double zoomScale = 1.0,
  bool inset = false,
}) => canArmSwipe(
  kind: kind,
  buttons: buttons,
  pointersDown: pointersDown,
  zoomScale: zoomScale,
  inSystemGestureInset: inset,
);

SwipeOutcome _lift(
  double dx,
  double v, {
  bool hasPrevious = true,
  bool hasNext = true,
}) => resolveSwipe(
  dx: dx,
  velocityX: v,
  viewportWidth: 1000,
  hasPrevious: hasPrevious,
  hasNext: hasNext,
);

void main() {
  group('canArmSwipe', () {
    test('touch and stylus arm at rest', () {
      expect(_arm(), isTrue);
      expect(_arm(kind: PointerDeviceKind.stylus), isTrue);
    });
    test('mouse and trackpad never arm', () {
      expect(_arm(kind: PointerDeviceKind.mouse), isFalse);
      expect(_arm(kind: PointerDeviceKind.trackpad), isFalse);
    });
    test('rejects zoom, second pointer, secondary button, gesture inset', () {
      expect(_arm(zoomScale: 1.01), isFalse);
      expect(_arm(pointersDown: 2), isFalse);
      expect(_arm(buttons: kSecondaryButton), isFalse);
      expect(_arm(inset: true), isFalse);
    });
  });

  group('lockAxis', () {
    test('undecided within slop', () {
      expect(lockAxis(const Offset(kTouchSlop, 0)), SwipeAxis.undecided);
    });
    test('rejects diagonal, accepts clear horizontal', () {
      expect(lockAxis(const Offset(20, 15)), SwipeAxis.rejected);
      expect(lockAxis(const Offset(-40, 10)), SwipeAxis.horizontal);
    });
  });

  group('resolveSwipe', () {
    test('distance commit', () {
      expect(_lift(-260, 0), SwipeOutcome.next);
      expect(_lift(260, 0), SwipeOutcome.previous);
      expect(_lift(-240, 0), SwipeOutcome.cancel);
    });
    test('fling commit and fling back', () {
      expect(_lift(-40, -800), SwipeOutcome.next);
      expect(_lift(-200, 800), SwipeOutcome.cancel);
    });
    test('edge cancels and resists', () {
      expect(_lift(-500, 0, hasNext: false), SwipeOutcome.cancel);
      expect(
        swipeOffset(-500, hasPrevious: true, hasNext: false),
        closeTo(-500 * kSwipeEdgeResistance, 1e-9),
      );
      expect(swipeOffset(-500, hasPrevious: true, hasNext: true), -500);
    });
  });
}

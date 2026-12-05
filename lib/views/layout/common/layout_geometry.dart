import 'dart:math' as math;

import 'adaptive_geometry.dart' show InputKind;

export 'adaptive_geometry.dart' show InputKind;

// Pure Dart, like `adaptive_geometry.dart`: no Flutter import. The Flutter
// side that fills it from `MediaQuery` lives in `main_screen.dart`.

/// PROVISIONAL (INVARIANTS.md INV-27, STAGE3-PLAN §6): before the first
/// pointer-down is seen, a window whose short side is at most this many
/// logical px starts as [InputKind.touch]. A geometry rule, not a platform
/// name. Pending a device probe on Android and a Windows touch device.
const double touchStartShortSideMaximum = 600.0;

/// The input kind to use before any pointer-down has been seen.
InputKind startInputKind(double logicalWidth, double logicalHeight) =>
    math.min(logicalWidth, logicalHeight) <= touchStartShortSideMaximum
    ? InputKind.touch
    : InputKind.pointer;

/// The one geometry input every layout theme receives: the window area that
/// is safe to draw in (safe-area insets already removed), the device pixel
/// ratio and the current input kind.
class LayoutGeometry {
  const LayoutGeometry({
    required this.logicalWidth,
    required this.logicalHeight,
    required this.devicePixelRatio,
    required this.inputKind,
  });

  final double logicalWidth;
  final double logicalHeight;
  final double devicePixelRatio;
  final InputKind inputKind;

  @override
  bool operator ==(Object other) =>
      other is LayoutGeometry &&
      other.logicalWidth == logicalWidth &&
      other.logicalHeight == logicalHeight &&
      other.devicePixelRatio == devicePixelRatio &&
      other.inputKind == inputKind;

  @override
  int get hashCode =>
      Object.hash(logicalWidth, logicalHeight, devicePixelRatio, inputKind);
}

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';

/// How the user mainly points at the screen.
enum LayoutInputKind { pointer, touch }

/// The one geometry input every layout theme receives: built once per
/// `MainScreen` build from `MediaQuery`, then handed to the theme.
///
/// [compactSurface] selects the phone arrangement. It is still a PLATFORM
/// decision (Android/iOS only, three-round contract round 3), exactly as
/// `main_screen.dart` decided it before this type existed; the adaptive-layout
/// stage replaces only this classifier. [inputKind] follows the same platform
/// rule until then.
@immutable
class LayoutGeometry {
  const LayoutGeometry({
    required this.logicalWidth,
    required this.logicalHeight,
    required this.devicePixelRatio,
    required this.inputKind,
    required this.compactSurface,
  });

  factory LayoutGeometry.fromMediaQuery(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final phonePlatform = !kIsWeb && (Platform.isAndroid || Platform.isIOS);
    return LayoutGeometry(
      logicalWidth: size.width,
      logicalHeight: size.height,
      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
      inputKind: phonePlatform
          ? LayoutInputKind.touch
          : LayoutInputKind.pointer,
      compactSurface: phonePlatform,
    );
  }

  final double logicalWidth;
  final double logicalHeight;
  final double devicePixelRatio;
  final LayoutInputKind inputKind;
  final bool compactSurface;
}

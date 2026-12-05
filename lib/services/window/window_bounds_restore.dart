// Desktop window size and ratio memory: the stored record and the one restore
// rule shared by macOS, Windows and Linux (spec-scaling.md §9, steps 1-6).
// Pure Dart on purpose: no dart:ui, no plugin, so the rule can be checked
// without a window. Positions and sizes are in the OS desktop units the
// native channel reports; each display's [DisplayArea.scale] converts them to
// logical pixels (1 on macOS and Linux, DPI / 96 on Windows).

import 'dart:convert';
import 'dart:math' as math;

/// Smallest desktop window for which the desktop layout rules hold (§3).
const double minimumWindowWidth = 480;
const double minimumWindowHeight = 420;

/// Resting width of the desktop column beside the photo (spec D2).
const double restingColumnWidth = 90;

/// Share of the primary work area that the default window may fill.
const double defaultWorkAreaShare = 0.8;

/// Photo ratio the default window is sized for.
const double defaultPhotoAspectRatio = 1.5;

/// Height of the title-bar band that must stay reachable (§9 step 3).
const double reachableBandHeight = 32;

/// Minimum visible width of that band on the target display.
const double reachableBandMinimumWidth = 120;

class WindowRectangle {
  const WindowRectangle(this.left, this.top, this.width, this.height);

  final double left;
  final double top;
  final double width;
  final double height;

  double get right => left + width;
  double get bottom => top + height;

  /// The overlap with [other]; zero width or height when they do not overlap.
  WindowRectangle intersection(WindowRectangle other) {
    final overlapLeft = math.max(left, other.left);
    final overlapTop = math.max(top, other.top);
    return WindowRectangle(
      overlapLeft,
      overlapTop,
      math.max(0, math.min(right, other.right) - overlapLeft),
      math.max(0, math.min(bottom, other.bottom) - overlapTop),
    );
  }

  Map<String, double> toJson() => {
    'left': left,
    'top': top,
    'width': width,
    'height': height,
  };

  static WindowRectangle fromJson(Object? json, String field) {
    if (json is! Map<String, Object?>) {
      throw FormatException('$field: expected an object, got $json');
    }
    double read(String key) {
      final value = json[key];
      if (value is! num || !value.isFinite) {
        throw FormatException('$field.$key: expected a finite number, got $value');
      }
      return value.toDouble();
    }

    return WindowRectangle(read('left'), read('top'), read('width'), read('height'));
  }

  @override
  bool operator ==(Object other) =>
      other is WindowRectangle &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(left, top, width, height);

  @override
  String toString() => 'WindowRectangle($left, $top, ${width}x$height)';
}

/// One monitor as the native channel reports it.
class DisplayArea {
  const DisplayArea({
    required this.id,
    required this.workArea,
    required this.scale,
  });

  final String id;
  final WindowRectangle workArea;

  /// OS desktop units per logical pixel on this display.
  final double scale;
}

/// The stored record: the last normal-state bounds and where they were taken.
class WindowGeometryRecord {
  const WindowGeometryRecord({
    required this.bounds,
    required this.maximized,
    required this.displayId,
    required this.displayScale,
  });

  final WindowRectangle bounds;
  final bool maximized;
  final String displayId;

  /// Scale of the display the bounds were saved on, so the logical size
  /// survives a move to a display with another scale.
  final double displayScale;

  String encode() => jsonEncode({
    ...bounds.toJson(),
    'maximized': maximized,
    'displayId': displayId,
    'displayScale': displayScale,
  });

  /// Throws [FormatException] naming the bad field when [text] is not a
  /// complete record.
  static WindowGeometryRecord parse(String text) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException catch (error) {
      throw FormatException('window record is not JSON: ${error.message}', text);
    }
    if (json is! Map<String, Object?>) {
      throw FormatException('window record: expected an object, got $json');
    }
    final maximized = json['maximized'];
    final displayId = json['displayId'];
    final displayScale = json['displayScale'];
    if (maximized is! bool) {
      throw FormatException('window record.maximized: expected a bool, got $maximized');
    }
    if (displayId is! String) {
      throw FormatException('window record.displayId: expected a string, got $displayId');
    }
    if (displayScale is! num || displayScale <= 0) {
      throw FormatException('window record.displayScale: expected a positive number, got $displayScale');
    }
    final bounds = WindowRectangle.fromJson(json, 'window record');
    if (bounds.width <= 0 || bounds.height <= 0) {
      throw FormatException('window record: expected a positive size, got $bounds');
    }
    return WindowGeometryRecord(
      bounds: bounds,
      maximized: maximized,
      displayId: displayId,
      displayScale: displayScale.toDouble(),
    );
  }
}

class RestoredWindow {
  const RestoredWindow(this.bounds, {required this.maximized});

  final WindowRectangle bounds;
  final bool maximized;

  @override
  String toString() => 'RestoredWindow($bounds, maximized: $maximized)';
}

/// §9 steps 1-6. [record] is null when nothing (or nothing parsable) is
/// stored. [displays] must contain [primary].
RestoredWindow restoreWindowBounds({
  required WindowGeometryRecord? record,
  required List<DisplayArea> displays,
  required DisplayArea primary,
}) {
  if (record == null) {
    final workArea = primary.workArea;
    final scale = primary.scale;
    final height = math.min(
      defaultWorkAreaShare * workArea.height / scale,
      (defaultWorkAreaShare * workArea.width / scale - restingColumnWidth) /
          defaultPhotoAspectRatio,
    );
    final width = restingColumnWidth + defaultPhotoAspectRatio * height;
    final size = _fitSize(width * scale, height * scale, workArea, scale);
    return RestoredWindow(
      _centred(size.width, size.height, workArea),
      maximized: false,
    );
  }

  final saved = record.bounds;
  final target = _targetDisplay(record, displays, primary);
  final workArea = target.workArea;
  final scale = target.scale;
  // Keep the logical size: convert from the saved display's units.
  final sizeChange = scale / record.displayScale;
  final size = _fitSize(
    saved.width * sizeChange,
    saved.height * sizeChange,
    workArea,
    scale,
  );

  final band = WindowRectangle(
    saved.left,
    saved.top,
    saved.width,
    reachableBandHeight * scale,
  ).intersection(workArea);
  final reachable =
      band.width >= reachableBandMinimumWidth * scale &&
      band.height >= reachableBandHeight * scale;
  if (!reachable) {
    return RestoredWindow(
      _centred(size.width, size.height, workArea),
      maximized: record.maximized,
    );
  }
  // ponytail: step 4 "keep position only on the same display with the same
  // work area" equals the step 6 clamp, which leaves an inside window as is,
  // so the record carries no work area.
  return RestoredWindow(
    WindowRectangle(
      saved.left.clamp(workArea.left, workArea.right - size.width),
      saved.top.clamp(workArea.top, workArea.bottom - size.height),
      size.width,
      size.height,
    ),
    maximized: record.maximized,
  );
}

DisplayArea _targetDisplay(
  WindowGeometryRecord record,
  List<DisplayArea> displays,
  DisplayArea primary,
) {
  for (final display in displays) {
    if (display.id == record.displayId) return display;
  }
  return displayUnder(record.bounds, displays, primary);
}

/// The display whose work area overlaps [bounds] most; [primary] when none
/// overlaps.
DisplayArea displayUnder(
  WindowRectangle bounds,
  List<DisplayArea> displays,
  DisplayArea primary,
) {
  DisplayArea? best;
  var bestArea = 0.0;
  for (final display in displays) {
    final overlap = bounds.intersection(display.workArea);
    final area = overlap.width * overlap.height;
    if (area > bestArea) {
      bestArea = area;
      best = display;
    }
  }
  return best ?? primary;
}

/// Step 5: shrink to the work area keeping the ratio, then grow to the
/// minimum window; a work area below the minimum wins over both.
({double width, double height}) _fitSize(
  double width,
  double height,
  WindowRectangle workArea,
  double scale,
) {
  final shrink = math.min(
    1.0,
    math.min(workArea.width / width, workArea.height / height),
  );
  return (
    width: math.min(math.max(width * shrink, minimumWindowWidth * scale), workArea.width),
    height: math.min(math.max(height * shrink, minimumWindowHeight * scale), workArea.height),
  );
}

WindowRectangle _centred(double width, double height, WindowRectangle workArea) =>
    WindowRectangle(
      workArea.left + (workArea.width - width) / 2,
      workArea.top + (workArea.height - height) / 2,
      width,
      height,
    );

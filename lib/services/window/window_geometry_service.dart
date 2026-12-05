// Desktop window memory: restores the window bounds at launch (spec-scaling.md
// §9 steps 1-8) and saves them while the user moves or resizes the window.
// One Dart path for macOS, Windows and Linux. The runners create the window
// hidden; each runner answers the same `halcyon/window` channel (ruling T3):
//   frame          -> {left, top, width, height, maximized, minimized, fullScreen}
//   displays       -> [{id, left, top, width, height, scale, primary}]  (work areas)
//   setFrame       <- {left, top, width, height}
//   setMinimumSize <- {width, height}  (logical px)
//   maximize, show
//   frameChanged   (native -> Dart, no argument) after a move, resize or state change
// Positions and sizes are OS desktop units; `scale` = units per logical px.

import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'window_bounds_restore.dart';

/// Preferences key of the stored record (JSON, see [WindowGeometryRecord]).
const String windowGeometryPreferenceKey = 'window_geometry';

/// Quiet time after the last window event before the record is written.
const Duration windowGeometrySaveDelay = Duration(milliseconds: 500);

const MethodChannel windowChannel = MethodChannel('halcyon/window');

/// Creates the save timer; a check passes a fake to run the delay by hand.
typedef CreateTimer = Timer Function(Duration delay, void Function() callback);

class WindowGeometryService {
  WindowGeometryService._(this._preferences, this._createTimer);

  final SharedPreferences _preferences;
  final CreateTimer _createTimer;
  Timer? _pendingSave;

  /// Restores and shows the app window, then keeps the record current.
  /// Returns null where no runner answers the channel (Android and iOS: the
  /// OS owns the window bounds there).
  static Future<WindowGeometryService?> start({
    required SharedPreferences preferences,
    CreateTimer createTimer = Timer.new,
  }) async {
    final List<_NativeDisplay> displays;
    try {
      displays = await _displays();
    } on MissingPluginException {
      return null;
    }
    final service = WindowGeometryService._(preferences, createTimer);
    final primary = displays.firstWhere(
      (display) => display.isPrimary,
      orElse: () => throw StateError('no primary display in $displays'),
    );
    final restored = restoreWindowBounds(
      record: service._readRecord(),
      displays: displays,
      primary: primary,
    );
    await windowChannel.invokeMethod<void>('setMinimumSize', {
      'width': minimumWindowWidth,
      'height': minimumWindowHeight,
    });
    await windowChannel.invokeMethod<void>(
      'setFrame',
      restored.bounds.toJson(),
    );
    if (restored.maximized) {
      await windowChannel.invokeMethod<void>('maximize');
    }
    windowChannel.setMethodCallHandler(service._onNativeCall);
    // The binding holds the listener for the life of the app.
    AppLifecycleListener(onExitRequested: service._flushBeforeExit);
    await windowChannel.invokeMethod<void>('show');
    return service;
  }

  WindowGeometryRecord? _readRecord() {
    final text = _preferences.getString(windowGeometryPreferenceKey);
    if (text == null) return null;
    try {
      return WindowGeometryRecord.parse(text);
    } on FormatException catch (error) {
      // A damaged record must not keep the app from opening: log it loudly and
      // fall back to the default window (§9 step 1).
      debugPrint('window.geometry.unparsable|${error.message}|record=$text');
      return null;
    }
  }

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method != 'frameChanged') {
      throw MissingPluginException('halcyon/window: unknown ${call.method}');
    }
    _pendingSave?.cancel();
    _pendingSave = _createTimer(windowGeometrySaveDelay, () {
      unawaited(_save());
    });
  }

  Future<AppExitResponse> _flushBeforeExit() async {
    if (_pendingSave != null) {
      _pendingSave!.cancel();
      await _save();
    }
    return AppExitResponse.exit;
  }

  /// Writes the current normal-state frame. Minimized, maximized and full
  /// screen frames are not normal bounds: a maximized window keeps the last
  /// saved bounds and only updates the flag; full screen is never saved.
  Future<void> _save() async {
    _pendingSave = null;
    final frame = (await windowChannel.invokeMapMethod<String, Object?>('frame'))!;
    if (frame['minimized'] == true || frame['fullScreen'] == true) return;
    final maximized = frame['maximized'] == true;
    final displays = await _displays();
    final previous = _readRecord();
    final bounds = maximized && previous != null
        ? previous.bounds
        : WindowRectangle.fromJson(frame, 'halcyon/window frame');
    final display = displayUnder(
      bounds,
      displays,
      displays.firstWhere((display) => display.isPrimary),
    );
    final record = WindowGeometryRecord(
      bounds: bounds,
      maximized: maximized,
      displayId: display.id,
      displayScale: maximized && previous != null
          ? previous.displayScale
          : display.scale,
    );
    await _preferences.setString(windowGeometryPreferenceKey, record.encode());
  }

  static Future<List<_NativeDisplay>> _displays() async {
    final list = await windowChannel.invokeListMethod<Object?>('displays');
    if (list == null || list.isEmpty) {
      throw StateError('halcyon/window displays: expected at least one, got $list');
    }
    return [
      for (final entry in list)
        _NativeDisplay.fromJson(entry as Map<Object?, Object?>),
    ];
  }
}

class _NativeDisplay extends DisplayArea {
  const _NativeDisplay({
    required super.id,
    required super.workArea,
    required super.scale,
    required this.isPrimary,
  });

  final bool isPrimary;

  static _NativeDisplay fromJson(Map<Object?, Object?> json) {
    final map = json.cast<String, Object?>();
    final id = map['id'];
    final scale = map['scale'];
    final primary = map['primary'];
    if (id is! String || scale is! num || scale <= 0 || primary is! bool) {
      throw FormatException('halcyon/window display: bad entry $map');
    }
    return _NativeDisplay(
      id: id,
      workArea: WindowRectangle.fromJson(map, 'halcyon/window display'),
      scale: scale.toDouble(),
      isPrimary: primary,
    );
  }
}

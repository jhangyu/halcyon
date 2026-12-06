import 'package:flutter/services.dart';

/// Receives files the OS hands to Halcyon ("Open With" in Finder, shell
/// association on Windows, ACTION_VIEW on Android).
///
/// Push-only, on purpose: a cold start races the Flutter engine, and asking
/// the native side for a pending file (Dart -> platform) loses that race --
/// the native handler is not registered yet and the call dies as a
/// MissingPluginException. Platform -> Dart is the direction Flutter buffers
/// (channel buffers hold the message until a handler is registered), so the
/// launch-time file arrives whenever Dart is ready.
///
/// Platform status: macOS, Windows, Linux, Android and iOS all push `openFile`
/// (see macos/Runner/AppDelegate.swift, windows/runner/flutter_window.cpp,
/// linux/runner/halcyon_channels.cc, the Android MainActivity, and
/// ios/Runner/AppDelegate.swift).
///
/// Android resolves its intent URI to a real path before pushing `openFile`,
/// so the enclosing folder loads like any other. A source with no real path
/// is copied into the app's cache and pushed as `openFileCopy` (that one
/// photo is shown alone); a source that cannot be read is pushed as
/// `openFileFailed` with its name. Paths that do not exist are ignored by
/// `AppState.openPhotoAtPath` rather than clearing the folder in view.
class OpenWithChannel {
  static const MethodChannel _channel = MethodChannel('halcyon/open_with');

  /// Wires the native pushes: `openFile` -> [onPath], `openFileCopy` ->
  /// [onCopy], `openFileFailed` -> [onFailed]. A no-op on platforms that never
  /// send them.
  static void listen({
    required void Function(String path) onPath,
    required void Function(String path) onCopy,
    required void Function(String source) onFailed,
  }) {
    _channel.setMethodCallHandler((call) async {
      final arg = call.arguments;
      if (arg is! String || arg.isEmpty) return;
      switch (call.method) {
        case 'openFile':
          onPath(arg);
        case 'openFileCopy':
          onCopy(arg);
        case 'openFileFailed':
          onFailed(arg);
      }
    });
  }
}

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

import '../../models/status_message.dart';

const MethodChannel _channel = MethodChannel('halcyon/storage');

const String _accessDeniedCode = 'ACCESS_DENIED';
const String _unmappableFolderCode = 'UNMAPPABLE_FOLDER';
const String _requestInProgressCode = 'REQUEST_IN_PROGRESS';

/// The single folder-picker entry point; every "choose a folder" action goes
/// through here.
///
/// Android registers a `halcyon/storage` handler that asks for All-files access
/// and returns a real filesystem path (SD/USB included). A platform without
/// that handler throws [MissingPluginException] — a capability fact, the same
/// adapter rule as `trash_service.dart` — and the call falls through to the
/// file_selector dialog, so desktop behaviour is unchanged.
///
/// Returns null when the user cancels or the native side reports a failure;
/// failures are shown through [onFailure].
Future<String?> pickDirectory({
  required void Function(StatusMessage message) onFailure,
  String? confirmButtonText,
}) async {
  try {
    return await _channel.invokeMethod<String>('pickFolder');
  } on MissingPluginException {
    return getDirectoryPath(confirmButtonText: confirmButtonText);
  } on PlatformException catch (e) {
    switch (e.code) {
      case _accessDeniedCode:
        onFailure(const StatusMessage('需要「所有檔案存取權」才能讀取資料夾', isFailure: true));
        return null;
      case _unmappableFolderCode:
        onFailure(
          StatusMessage('無法對應此資料夾的實體路徑：${e.message}', isFailure: true),
        );
        return null;
      case _requestInProgressCode:
        return null;
      default:
        rethrow;
    }
  }
}

/// Whether Halcyon may read arbitrary folders. Android only: the sole caller
/// is the Android-only `openFileCopy` push.
Future<bool> hasAllFilesAccess() async {
  final bool? granted = await _channel.invokeMethod<bool>('hasAllFilesAccess');
  if (granted == null) {
    throw StateError('halcyon/storage hasAllFilesAccess returned null');
  }
  return granted;
}

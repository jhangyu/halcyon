import 'dart:typed_data';

import 'package:halcyon_flutter/providers/app_state.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'fake_display_surface.dart';

/// Shared fixture for provider tests.
///
/// Builds an [AppState] with a stub image loader that
/// always returns the same 3-byte payload.
AppState testState() => AppState(
  imageLoader: bytesStubLoader,
  createDisplaySurface: fakeDisplaySurfaceFactory,
);

/// The `[1, 2, 3]` stub as a bindable top-level, for sites that also pass
/// `scanner:`/`exifReader:`/`trashFile:` and so cannot use [testState].
Future<NativeImageResult> bytesStubLoader(
  String path, {
  required ImageRequestPurpose purpose,
  int? targetLongEdge,
}) async => NativeImageBytes(Uint8List.fromList([1, 2, 3]));

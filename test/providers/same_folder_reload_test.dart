// Targeted removal: a same-folder reload after a batch operation drops only
// the photos whose file is gone from the pipeline (framework-display §1.2).

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/providers/app_state.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/event_loop.dart';
import '../support/fake_display_surface.dart';
import '../support/preload_fixtures.dart';
import '../support/temp_dirs.dart';

Future<NativeImageResult> _loader(
  String path, {
  required ImageRequestPurpose purpose,
  int? targetLongEdge,
}) async => NativeImageBytes(Uint8List.fromList(tinyPngBytes));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    clearImageCacheSetUp();
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'same-folder reload after a delete removes only the deleted photos from '
    'the pipeline',
    () async {
      final controller = ImagePreloadController(
        createDisplaySurface: fakeDisplaySurfaceFactory,
        scheduleFrameCallback: immediateFrameCallback,
        createTimer: ManualTimers().create,
        imageLoader: _loader,
        dngDecoder: (path) async => fail('cheap rung must not RAW-decode'),
      );
      final state = AppState(preloadController: controller);
      addTearDown(state.dispose);
      final dir = makeTempDirSync('halcyon_same_folder_reload');
      for (var i = 0; i < 4; i++) {
        File('${dir.path}/f0$i.jpg').writeAsBytesSync(tinyPngBytes);
      }
      addTempDirTeardown(dir);

      await state.loadFolder(dir, targetSelectionId: 'f00');
      final ids = [for (final item in state.items) item.id];
      await waitForState(
        controller.progress,
        () => ids.take(3).every((id) => controller.debugPayloadFor(id) != null),
        reason: 'the first three photos to hold a payload',
      );
      final kept = {for (final id in ids.take(3)) id: controller.debugPayloadFor(id)};

      File('${dir.path}/f02.jpg').deleteSync();
      await state.processStarred('${dir.path}/out', false);

      expect(state.items.map((i) => i.id), [ids[0], ids[1], ids[3]]);
      expect(controller.debugPayloadFor(ids[2]), isNull);
      for (final id in [ids[0], ids[1]]) {
        expect(
          identical(controller.debugPayloadFor(id), kept[id]),
          isTrue,
          reason: '$id stays untouched by the reload',
        );
      }
    },
  );
}

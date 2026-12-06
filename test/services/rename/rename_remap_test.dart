import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/models/rename_rule.dart';
import 'package:halcyon_flutter/providers/app_state.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_states.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/event_loop.dart';
import '../../support/fake_display_surface.dart';
import '../../support/loader_stubs.dart';
import '../../support/preload_fixtures.dart';

// Rename and rename-undo move each photo's payload, thumbnail and state from
// the old id to the new id (user ruling 2026-12-06, round 4): no re-decode,
// and a reused name never shows the previous photo's content. Driven through
// AppState so the same-folder reload after the rename is the real one.

Future<Uint8List> _png(int width, int height) async {
  final rgba = Uint8List(width * height * 4);
  for (var i = 3; i < rgba.length; i += 4) {
    rgba[i] = 0xFF;
  }
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    rgba,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  final image = await completer.future;
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

DecodedRgba _opaque(int width, int height) {
  final rgba = Uint8List(width * height * 4);
  for (var i = 3; i < rgba.length; i += 4) {
    rgba[i] = 0xFF;
  }
  return DecodedRgba(rgba: rgba, width: width, height: height);
}

/// Records every navigation preload request AppState sends.
class _CountingController extends ImagePreloadController {
  _CountingController({
    required super.createDisplaySurface,
    required super.imageLoader,
    super.scheduleFrameCallback,
    super.createTimer,
    super.dngDecoder,
    super.thumbnailShrink,
    super.payloadEncoder,
  });

  /// Selected id of each [preloadImages] call, in order.
  final preloads = <String>[];

  @override
  Future<void> preloadImages({
    required List<PhotoItem> items,
    required String selectedItemId,
  }) {
    preloads.add(selectedItemId);
    return super.preloadImages(
      items: items,
      selectedItemId: selectedItemId,
    );
  }
}

/// Fail-fast bound on debounce rounds in one settle; a handful is normal.
const int kSettleRoundCap = 50;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('rename moves payload and thumbnail to the new id with no decode, and '
      'an A<->B name swap keeps each photo\'s own content', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('halcyon_rename_remap_');
    addTearDown(() => dir.delete(recursive: true));

    // The file CONTENT names the photo; the decoder reads it, so a payload
    // can be traced to its photo whatever the file is called now.
    await File(p.join(dir.path, 'A.dng')).writeAsString('photo-a');
    await File(p.join(dir.path, 'B.dng')).writeAsString('photo-b');

    var decodes = 0;
    var shrinks = 0;
    final timers = ManualTimers();
    final controller = _CountingController(
      createDisplaySurface: fakeDisplaySurfaceFactory,
      imageLoader: needsRawDecodeLoader,
      scheduleFrameCallback: immediateFrameCallback,
      createTimer: timers.create,
      dngDecoder: (path) async {
        decodes++;
        final content = await File(path).readAsString();
        // Different sizes, so A's and B's payloads differ.
        return content == 'photo-a' ? _opaque(64, 48) : _opaque(48, 64);
      },
      // Counts thumbnail builds: a moved thumbnail is never built again.
      // ponytail: the tile is the full-size payload itself; it keeps the
      // photo's aspect, which is all the row check below reads.
      thumbnailShrink: (full) async {
        shrinks++;
        return full;
      },
      payloadEncoder: (
        rgba, {
        required width,
        required height,
        required quality,
      }) => _png(width, height),
    );

    // {camera} per file basename, per rename step.
    var cameraOf = <String, String>{};
    final state = AppState(
      preloadController: controller,
      createDisplaySurface: fakeDisplaySurfaceFactory,
      exifReader: (paths, {onProgress, isCancelled}) async => [
        for (final path in paths)
          ExifMetadata(camera: cameraOf[p.basenameWithoutExtension(path)]),
      ],
    );
    addTearDown(state.dispose);
    controller.updateTargetSize(32, 32);

    /// Drives the pipeline to rest: fires every armed debounce (band, sidebar
    /// still) and waits on state until nothing is queued, running or armed.
    Future<void> settle() async {
      await state.preloadThumbnails(0, 1);
      for (var round = 0; !controller.isIdle; round++) {
        if (round == kSettleRoundCap) fail('pipeline did not come to rest');
        timers.fireAll();
        await pumpEventQueue();
        await waitForState(
          controller.progress,
          () => controller.isIdle || timers.activeCount > 0,
          reason: 'the pipeline to rest or arm a debounce',
        );
      }
    }

    await state.loadFolder(dir);
    await settle();
    expect(state.selectedItemID, 'A');
    final payloadA = controller.payloadFor('A');
    final payloadB = controller.payloadFor('B');
    expect(payloadA, isNotNull, reason: 'test is vacuous without payload A');
    expect(payloadB, isNotNull, reason: 'test is vacuous without payload B');
    expect(payloadA, isNot(same(payloadB)));
    bool hasThumb(String id) =>
        controller.stateFor(id).value.thumb == PayloadAxis.present;
    expect(
      hasThumb('A') && hasThumb('B'),
      isTrue,
      reason: 'test is vacuous without both thumbnails',
    );
    expect(shrinks, greaterThan(0), reason: 'shrink seam never used');
    decodes = 0;
    shrinks = 0;

    const rule = RenameRule('{camera}');

    /// Runs one batch; it must send exactly one preload, for [selected].
    Future<void> batch(Future<void> Function() run, String selected) async {
      controller.preloads.clear();
      await run();
      await settle();
      expect(state.selectedItemID, selected, reason: 'selection follows');
      expect(controller.preloads, [selected], reason: 'one preload per batch');
    }

    Future<void> rename(Map<String, String> cameras, String selected) {
      cameraOf = cameras;
      return batch(() => state.renameByExif(rule, isCustom: true), selected);
    }

    // Plain rename A -> T.
    await rename({'A': 'T', 'B': 'B'}, 'T');
    expect(controller.payloadFor('T'), same(payloadA));
    expect(hasThumb('T'), isTrue);
    expect(controller.payloadFor('A'), isNull);
    expect(hasThumb('A'), isFalse);
    expect(decodes, 0, reason: 'rename re-decoded an original');

    // Swap the two names through the free name: B -> A, then T -> B.
    await rename({'B': 'A', 'T': 'T'}, 'T');
    await rename({'T': 'B', 'A': 'A'}, 'B');
    expect(state.items.map((i) => i.id).toSet(), {'A', 'B'});
    expect(controller.payloadFor('A'), same(payloadB));
    expect(controller.payloadFor('B'), same(payloadA));
    expect(hasThumb('A') && hasThumb('B'), isTrue);
    // Each row shows its own photo: A's original is landscape, B's portrait.
    final rowA = controller.thumbnailImageFor('A');
    final rowB = controller.thumbnailImageFor('B');
    expect(rowA, isNotNull, reason: 'row A not shown');
    expect(rowB, isNotNull, reason: 'row B not shown');
    expect(
      rowA!.width < rowA.height,
      isTrue,
      reason: 'name A now holds photo B',
    );
    expect(
      rowB!.width > rowB.height,
      isTrue,
      reason: 'name B now holds photo A',
    );
    expect(decodes, 0, reason: 'swap re-decoded an original');

    // Undo the last rename (B -> T).
    await batch(state.undoRename, 'T');
    expect(controller.payloadFor('T'), same(payloadA));
    expect(controller.payloadFor('A'), same(payloadB));

    expect(hasThumb('T') && hasThumb('A'), isTrue);

    expect(decodes, 0, reason: 'undo re-decoded an original');
    expect(
      shrinks,
      0,
      reason: 'a remap must move thumbnails, not rebuild them',
    );
  });
}

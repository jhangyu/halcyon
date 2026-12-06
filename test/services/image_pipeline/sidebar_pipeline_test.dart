// The sidebar thumbnail strip wired into the real pipeline: real
// ImagePreloadController, real SidebarThumbnailController and real
// deriveThumbnail, fake native decoder. Guards the defect the rewrite removed
// (rows of a never-visited region left without a tile, design-thumb-arch-b.md
// C6) and the transient-decode rule (INV-37).
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/jpeg_encoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/retention_policy.dart';
import 'package:halcyon_flutter/services/image_pipeline/sidebar_thumbnail_controller.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../../support/fake_display_surface.dart';
import '../../support/event_loop.dart' show immediateFrameCallback;
import '../../support/preload_fixtures.dart';
import '../../support/rgba_fixtures.dart';
import '../../support/temp_dirs.dart';

/// Rows in the folder; with the visible range 10..30 and the 20-row prefetch
/// margin the sidebar window is all of them.
const int _kRowCount = 41;
const int _kVisibleStart = 10;
const int _kVisibleEnd = 30;

/// The payload cache holds this many payloads, far fewer than the window.
const int _kResidentPayloads = 4;

/// Decodes the lane may run at once, so completions can arrive out of order.
const int _kLaneWidth = 8;

/// Decode frame (landscape); orientation 6 turns it portrait.
const int _kFrameWidth = 400;
const int _kFrameHeight = 300;

/// EXIF orientation "rotate 90 CW" (the portrait-camera case).
const int _kExifRotate90 = 6;

/// One decode in every this many throws (the `throwEvery5th` scenario of
/// rootcause-pipeline.md).
const int _kThrowPeriod = 5;

/// Byte size of one encoded payload, measured once.
late int _payloadBytes;

/// A clock the test drives, firing timers by duration: the sidebar's 100 ms
/// production timer is fired at will, while the 2 s shrink fail-fast and the
/// tier-2 debounce never fire, so no failure is injected by the clock.
class _DurationTimers {
  final List<(Duration, _Timer)> _timers = [];

  Timer create(Duration duration, void Function() callback) {
    final timer = _Timer(callback);
    _timers.add((duration, timer));
    return timer;
  }

  void fire(Duration duration) {
    final due = [
      for (final (d, t) in _timers)
        if (d == duration && t.isActive) t,
    ];
    _timers.removeWhere((entry) => due.contains(entry.$2));
    for (final timer in due) {
      timer.fire();
    }
  }
}

class _Timer implements Timer {
  _Timer(this._callback);
  void Function()? _callback;
  @override
  bool get isActive => _callback != null;
  @override
  int get tick => 0;
  @override
  void cancel() => _callback = null;
  void fire() {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }
}

/// A [ChangeNotifier] the fake decoder fires when a decode call arrives, so the
/// driver wakes for it (a held decode reports nothing to `progress`).
class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

class _Harness {
  _Harness._(this.controller, this.items, this.timers, this.held, this.called);

  final ImagePreloadController controller;
  final List<PhotoItem> items;
  final _DurationTimers timers;

  /// Decodes waiting for the test to complete them.
  final List<Completer<void>> held;
  final _Signal called;

  /// Ids whose decode threw (and keep throwing while [throwing]).
  final Set<String> thrown = {};
  bool throwing = false;
  int _calls = 0;

  static Future<_Harness> create({
    int Function(String id)? orientationFor,
  }) async {
    final dir = await makeTempDir('halcyon_sidebar_pipeline_');
    final items = <PhotoItem>[];
    for (var i = 0; i < _kRowCount; i++) {
      final file = File(p.join(dir.path, 'r${i.toString().padLeft(2, '0')}.dng'));
      await file.writeAsBytes(const [1, 2, 3]);
      items.add(PhotoItem(id: p.basenameWithoutExtension(file.path), files: [file]));
    }
    final timers = _DurationTimers();
    final held = <Completer<void>>[];
    final called = _Signal();
    late final _Harness harness;
    Future<DecodedRgba> decoder(String path) async {
      final n = harness._calls++;
      final gate = Completer<void>();
      held.add(gate);
      called.fire();
      await gate.future;
      // A row picked by the every-5th rule keeps failing while [throwing]
      // holds: every landing reconciles and re-requests it, so a one-off
      // throw would heal within the same settle.
      final id = p.basenameWithoutExtension(path);
      if (harness.throwing &&
          (n % _kThrowPeriod == _kThrowPeriod - 1 || harness.thrown.contains(id))) {
        harness.thrown.add(id);
        throw StateError('fake native decode failure #$n');
      }
      return opaqueRgba(_kFrameWidth, _kFrameHeight);
    }

    final controller = ImagePreloadController(
      createDisplaySurface: fakeDisplaySurfaceFactory,
      imageLoader: (path, {required purpose, targetLongEdge}) async =>
          NativeImageNeedsRawDecode(
            exifOrientation:
                orientationFor?.call(p.basenameWithoutExtension(path)) ?? 1,
          ),
      dngDecoder: decoder,
      payloadEncoder: encodeJpegFromRgba,
      pointerPayloadEncoder: null,
      pointerYuv420PayloadEncoder: null,
      scheduleFrameCallback: immediateFrameCallback,
      createTimer: timers.create,
      decodeLaneWidth: _kLaneWidth,
      inflightByteBudget: 1 << 40,
      retention: RetentionPolicy(
        before: 0,
        after: 0,
        payloadByteBudget: _kResidentPayloads * _payloadBytes,
      ),
    );
    addTearDown(controller.dispose);
    addTearDown(called.dispose);
    return harness = _Harness._(controller, items, timers, held, called);
  }

  Future<void> showRange() => controller.preloadThumbnails(
    items: items,
    startIdx: _kVisibleStart,
    endIdx: _kVisibleEnd,
  );

  /// Runs the pipeline to idle, completing held decodes one at a time in a
  /// seeded random order and firing the sidebar's production timer whenever
  /// it is armed.
  Future<void> settle(Random random) async {
    final wake = Listenable.merge([controller.progress, called]);
    while (true) {
      await waitForState(wake, () {
        timers.fire(kSidebarProductionStill);
        return held.isNotEmpty || controller.isIdle;
      }, reason: 'a held decode or an idle pipeline');
      if (held.isEmpty) return;
      held.removeAt(random.nextInt(held.length)).complete();
    }
  }

  List<String> idsWithoutTile() => [
    for (final item in items)
      if (controller.thumbnailPayloadFor(item.id) == null) item.id,
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(disposeJpegEncoderPool);
  setUpAll(() async {
    final frame = opaqueRgba(_kFrameWidth, _kFrameHeight);
    _payloadBytes = (await encodeJpegFromRgba(
      frame.rgba,
      width: _kFrameWidth,
      height: _kFrameHeight,
      quality: kDisplayJpegQuality,
    )).lengthInBytes;
  });

  test('41-row window, cache for 4 payloads, random completion order: '
      'every row has a tile at idle', () async {
    final h = await _Harness.create();
    await h.showRange();
    await h.settle(Random(1));
    expect(h.idsWithoutTile(), isEmpty);
    expect(h.thrown, isEmpty);
  });

  test('throwEvery5th: only rows whose decode threw lack a tile, and the next '
      'navigation gives them one', () async {
    final h = await _Harness.create()..throwing = true;
    await h.showRange();
    await h.settle(Random(2));
    expect(h.thrown, isNotEmpty);
    expect(h.idsWithoutTile().toSet(), h.thrown);
    for (final id in h.thrown) {
      expect(h.controller.hasFailed(id), isFalse, reason: '$id is transient');
    }

    h.throwing = false;
    await h.controller.preloadImages(
      items: h.items,
      selectedItemId: h.items[_kVisibleStart].id,
    );
    await h.settle(Random(3));
    expect(h.idsWithoutTile(), isEmpty);
  });

  test('a tile derived from an orientation-6 payload is portrait', () async {
    final h = await _Harness.create(orientationFor: (_) => _kExifRotate90);
    await h.showRange();
    await h.settle(Random(4));
    final tile = h.controller.thumbnailPayloadFor(h.items[_kVisibleStart].id);
    expect(tile, isA<EncodedPayload>());
    final decoded = img.decodeJpg((tile! as EncodedPayload).bytes);
    expect(decoded, isNotNull, reason: 'tile bytes must be a JPEG');
    expect(decoded!.width, lessThan(decoded.height));
  });
}

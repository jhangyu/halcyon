// Regression for the Windows sidebar-thumbnail stall (2026-12-06): a photo
// requested again while its decode ran got a second admission that overwrote
// the first, so one full-frame reservation was never released and, once the
// decode byte budget filled, no photo decoded again.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/frame_bytes.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/retention_policy.dart';

import '../../support/fake_display_surface.dart';
import '../../support/event_loop.dart' show immediateFrameCallback;
import '../../support/preload_fixtures.dart';
import '../../support/rgba_fixtures.dart';

/// Rows in the folder: A, the 20-row sidebar prefetch margin after it, and B
/// just outside that margin, so only a navigation request ever asks for B.
const int _kRows = 22;

/// The sidebar's production still time (INV-37).
const Duration _kSidebarStill = Duration(milliseconds: 100);

/// A clock the test drives; only timers of one chosen duration are fired.
class _Clock {
  final List<(Duration, _Timer)> _timers = [];

  Timer create(Duration duration, void Function() callback) {
    final timer = _Timer(callback);
    _timers.add((duration, timer));
    return timer;
  }

  void advance(Duration duration) {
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

/// Fired by the fake decoder when a decode call arrives, so a wait wakes for
/// it (a held decode reports nothing to `progress`).
class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a photo requested again while its decode runs releases its bytes '
      'exactly once', () async {
    final items = <PhotoItem>[
      for (var i = 0; i < _kRows; i++)
        PhotoItem(id: 'r$i', files: [File('/leak/r$i.dng')]),
    ];
    final a = items.first.id;
    final b = items.last.id;
    final clock = _Clock();
    final called = _Signal();
    addTearDown(called.dispose);
    final decodes = <String>[];
    final holdA = Completer<void>();

    Future<DecodedRgba> decoder(String path) async {
      final id = path.split('/').last.split('.').first;
      decodes.add(id);
      called.fire();
      if (id == a) await holdA.future;
      return opaqueRgba(4, 3);
    }

    final controller = ImagePreloadController(
      createDisplaySurface: fakeDisplaySurfaceFactory,
      imageLoader: (path, {required purpose, targetLongEdge}) async =>
          const NativeImageNeedsRawDecode(exifOrientation: 1),
      dngDecoder: decoder,
      payloadEncoder: fakeJpegEncoder,
      pointerPayloadEncoder: null,
      pointerYuv420PayloadEncoder: null,
      scheduleFrameCallback: immediateFrameCallback,
      createTimer: clock.create,
      decodeLaneWidth: 2,
      // One full frame: a single leaked reservation blocks every later
      // charged decode.
      inflightByteBudget: kNominalFullFrameBytes,
      retention: const RetentionPolicy(
        before: 0,
        after: 0,
        payloadByteBudget: 1 << 30,
      ),
    );
    addTearDown(controller.dispose);
    final wake = Listenable.merge([controller.progress, called]);

    // Select expensive A: its decode starts and is held.
    await controller.preloadImages(items: items, selectedItemId: a);
    await waitForState(wake, () => decodes.contains(a), reason: 'A decoding');

    // The sidebar shows A; after the still time it asks for A again.
    await controller.preloadThumbnails(items: items, startIdx: 0, endIdx: 0);
    await pumpEventQueue();
    clock.advance(_kSidebarStill);
    await pumpEventQueue();

    holdA.complete();
    await waitForState(wake, () {
      clock.advance(_kSidebarStill);
      return controller.isIdle;
    }, reason: 'the pipeline to settle after A');
    final leaked = controller.debugMemoryLedgerSnapshot.decodeInflightBytes;
    printOnFailure('decodeInflightBytes=$leaked decodes=$decodes');
    expect(leaked, 0);

    // B is only reachable through a charged navigation request.
    await controller.preloadImages(items: items, selectedItemId: b);
    await waitForState(wake, () => decodes.contains(b), reason: 'B decoding');
  });
}

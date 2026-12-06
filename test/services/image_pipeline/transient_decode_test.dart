import 'dart:typed_data';

import 'package:ceyx/ceyx.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';

import '../../support/event_loop.dart';
import '../../support/fake_display_surface.dart';
import '../../support/loader_stubs.dart';
import '../../support/preload_fixtures.dart';

/// INV-37 / ruling 七.1: only a verdict on the file latches a permanent miss;
/// any other thrown native decode is transient and retried on the next pass.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<DecodedRgba> okFrame(String path) async {
    final rgba = Uint8List(4 * 4 * 4);
    for (var i = 3; i < rgba.length; i += 4) {
      rgba[i] = 0xFF;
    }
    return DecodedRgba(rgba: rgba, width: 4, height: 4);
  }

  final timers = ManualTimers();

  ImagePreloadController build(Future<DecodedRgba> Function(String) decoder) {
    final controller = ImagePreloadController(
      createTimer: timers.create,
      createDisplaySurface: fakeDisplaySurfaceFactory,
      imageLoader: needsRawDecodeLoader,
      dngDecoder: decoder,
      payloadEncoder: fakeJpegEncoder,
      decodeLaneWidth: 1,
    );
    addTearDown(controller.dispose);
    controller.updateTargetSize(32, 32);
    return controller;
  }

  Future<void> pass(ImagePreloadController c) => c.preloadImages(
    items: rawItems(['a']),
    selectedItemId: 'a',
  );

  test('a transient throw is not latched and the next band settle decodes it',
      () async {
    var calls = 0;
    final controller = build((path) {
      calls++;
      if (calls == 1) throw StateError('buffer pool exhausted');
      return okFrame(path);
    });

    await pass(controller);
    await waitForState(controller.progress, () => calls == 1);
    await pumpEventLoop(24);
    expect(controller.hasFailed('a'), isFalse);
    expect(controller.payloadFor('a'), isNull);

    // Re-selecting the same photo is no trigger; the 250 ms band settle is.
    await pass(controller);
    timers.fireAll();
    await waitForState(controller.progress, () => controller.payloadFor('a') != null);
    expect(controller.payloadFor('a'), isA<EncodedPayload>());
    expect(controller.hasFailed('a'), isFalse);
    expect(calls, 2);
  });

  for (final permanent in <Object>[
    DngDecodeException(DngErrorCode.parseFailed, 'corrupt'),
    UnsupportedError('no codec'),
  ]) {
    test('${permanent.runtimeType} still latches a permanent miss', () async {
      final controller = build((path) async => throw permanent);
      await pass(controller);
      await waitForState(controller.progress, () => controller.hasFailed('a'));
      expect(controller.hasFailed('a'), isTrue);
    });
  }
}

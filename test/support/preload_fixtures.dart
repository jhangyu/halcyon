import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';

import 'event_loop.dart';

// Shared fixtures for the image-pipeline tests.
//
// Extracted 2026-09-03 (ROI refactor T2) from the byte-identical copies that
// had accumulated in 18 test files.

/// Upper bound on one [waitForState] wait: a fail-fast cap that turns a state
/// the pipeline never reaches into a failure naming it, not a wait for work.
const Duration kStateWaitFailFastCap = Duration(seconds: 5);

/// Waits until [condition] holds, re-reading it each time [progress] notifies
/// (the controller's `progress`, or a test's own `PipelineProgress` wired into
/// standalone lanes). Event-driven: no clock decides when [condition] is read.
///
/// Must never run inside FakeAsync (G-020/G-021): the pipeline crosses real
/// engine futures, which a fake clock never flushes.
Future<void> waitForState(
  Listenable progress,
  bool Function() condition, {
  String? reason,
}) async {
  while (!condition()) {
    final settled = Completer<void>();
    void onSettled() {
      if (!settled.isCompleted) settled.complete();
    }

    progress.addListener(onSettled);
    try {
      await settled.future.timeout(
        kStateWaitFailFastCap,
        onTimeout: () => fail(
          'no pipeline progress within $kStateWaitFailFastCap while waiting '
          'for: ${reason ?? 'condition'}',
        ),
      );
    } finally {
      progress.removeListener(onSettled);
    }
  }
}

/// Waits until [controller] has no queued, running or armed work
/// ([ImagePreloadController.isIdle]). A debounce held by a [ManualTimers]
/// clock stays unfired: the test fires it (see [settleWithClock]).
Future<void> waitForIdle(ImagePreloadController controller, {String? reason}) =>
    waitForState(
      controller.progress,
      () => controller.isIdle,
      reason: reason ?? 'the pipeline to go idle',
    );

/// Drives [controller] to rest under a test-owned debounce clock: waits for
/// idle, fires every armed debounce, and repeats until a wait for idle ends
/// with no debounce armed. Stands in for "wait out the debounce, then let
/// everything it started land" without any wall-clock wait.
Future<void> settleWithClock(
  ImagePreloadController controller,
  ManualTimers timers,
) async {
  while (true) {
    await waitForIdle(controller);
    if (timers.activeCount == 0) return;
    timers.fireAll();
  }
}

/// A minimal valid 1x1 transparent PNG: exercises a REAL engine decode without
/// shipping a binary fixture file.
final Uint8List tinyPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAA'
  'AAYAAjCB0C8AAAAASUVORK5CYII=',
);

/// A minimal valid 1x1 baseline JPEG (APP segments stripped): decodes for real,
/// so a payload built from it does not take the decode-failure fallback.
final Uint8List tinyJpegBytes = base64Decode(
  '/9j/wAALCAABAAEBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIE'
  'AwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0'
  'NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWm'
  'p6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9sAQwAGBgYG'
  'BgYKBgYKDgoKCg4SDg4ODhIXEhISEhIXHBcXFxcXFxwcHBwcHBwcIiIiIiIiJycnJycsLCwsLCwsLCws'
  '/90ABAAB/9oACAEBAAA/APqmv//Z',
);

/// A fresh encoded payload holding its OWN bytes object, so two payloads never
/// collide on the MemoryImage cache key (which is bytes identity + scale).
EncodedPayload freshEncodedPayload() =>
    EncodedPayload(Uint8List.fromList(tinyPngBytes));

/// A 1x1 fully transparent decoded image, for the full-res publish paths.
Future<ui.Image> tinyImage() {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    Uint8List(4),
    1,
    1,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}

/// `count` items with id `<idPrefix><i>` and file `<dir>/<idPrefix><i>.<extension>`.
///
/// The defaults reproduce the `p0../x/p0.jpg` shape; call sites that used
/// `a$i`/`/tmp` or `.arw` pass those explicitly. Every existing call site's
/// strings are reproduced exactly — no call site's ids or paths change.
List<PhotoItem> photoItems(
  int count, {
  String idPrefix = 'p',
  String dir = '/x',
  String extension = 'jpg',
}) => <PhotoItem>[
  for (var i = 0; i < count; i++)
    PhotoItem(
      id: '$idPrefix$i',
      files: <File>[File('$dir/$idPrefix$i.$extension')],
    ),
];

/// `count` items with the zero-padded `IMG_0000` id shape under `/tmp`.
List<PhotoItem> paddedItems(int count, {String extension = 'jpg'}) =>
    List<PhotoItem>.generate(count, (index) {
      final id = 'IMG_${index.toString().padLeft(4, '0')}';
      return PhotoItem(id: id, files: <File>[File('/tmp/$id.$extension')]);
    });

/// The shared `setUp` body: a live ImageCache entry from a previous test is a
/// cross-test dependency, and these tests assert on cache membership.
void clearImageCacheSetUp() {
  PaintingBinding.instance.imageCache.clear();
  PaintingBinding.instance.imageCache.clearLiveImages();
}

/// The canonical fake encoder for this suite: a real, decodable 1x1 JPEG
/// ([tinyJpegBytes], fresh copy per call), produced synchronously.
///
/// Task 2 (compressed-residency v2) made `PayloadEncoder` a REQUIRED
/// dependency of `PhotoSource`/`ImagePreloadController`, so "no encoder" is no
/// longer expressible by omission. A test that just needs SOME encoder binds
/// this one.
Future<Uint8List> fakeJpegEncoder(
  Uint8List rgba, {
  required int width,
  required int height,
  required int quality,
}) async => Uint8List.fromList(tinyJpegBytes);

/// The encoder a test binds when its INTENT is the old decode-only path.
///
/// A throwing encoder routes through `reencodePayload`'s catch exit, which
/// returns the caller's fallback: window-resolution pixels on the RAW decode
/// path (exactly what the deleted `encoder == null` arm produced) and the
/// ORIGINAL bytes on `normalizeEncodedPayload`'s path (exactly what the
/// deleted `_normalizedEncoded` early return produced). So the old behaviour
/// stays reachable per test, it is just never reachable by omission.
Future<Uint8List> throwingPayloadEncoder(
  Uint8List rgba, {
  required int width,
  required int height,
  required int quality,
}) async => throw StateError('decode-only binding: encoder deliberately absent');

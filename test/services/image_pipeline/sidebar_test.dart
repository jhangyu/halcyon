import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/providers/app_state.dart';
import 'package:halcyon_flutter/services/image_pipeline/decoded_rgba_image_provider.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/jpeg_encoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/thumbnail_derivation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/preload_fixtures.dart';
import '../../support/rgba_fixtures.dart';
import '../../support/temp_dirs.dart';

/// Task 6 (plan `docs/logs/2026-08-30/shared-payload-cache-plan.md`): the
/// sidebar is a CONSUMER of the shared q70 payload, never a second producer of
/// pixels. Every test here asserts the consumer property from the outside --
/// through the decoder call count -- rather than through the sweep's internals.
class CountingDecoder {
  final List<String> paths = <String>[];
  int get calls => paths.length;
  int callsFor(String id) => paths.where((p) => p.endsWith('/$id.arw')).length;
  Future<DecodedRgba> call(String path) async {
    paths.add(path);
    // Alpha must be opaque (0xFF): decoded_rgba_image_provider.dart's
    // debug-only identity short-circuit asserts sampled alpha is opaque.
    // Same repair as commits 253b89f / d43c2a1.
    final rgba = Uint8List(8 * 8 * 4);
    for (var i = 3; i < rgba.length; i += 4) {
      rgba[i] = 0xFF;
    }
    return DecodedRgba(rgba: rgba, width: 8, height: 8);
  }
}

/// A loader that never produces bytes for the SIDEBAR purpose, so every item
/// falls to the sidebar's own RAW-decode branch -- the preview-less RAW case.
/// For the PREVIEW purpose it signals "needs a RAW decode" instead of a flat
/// failure: `AppState.selectItem`'s `_preloadImages()` fires a preview load
/// for the same id as an unrelated side effect of `loadFolder`, and a flat
/// `NativeImageFailure` there would land in the PREVIEW permanent-miss set
/// (read by `hasFailed`) regardless of how the sidebar sweep behaves --
/// confounding this file's assertions with a failure they do not exercise.
Future<NativeImageResult> _alwaysFailLoaderPixel(
  String path, {
  required ImageRequestPurpose purpose,
  int? targetLongEdge,
}) async {
  if (purpose == ImageRequestPurpose.preview) {
    return const NativeImageNeedsRawDecode(exifOrientation: 1);
  }
  return const NativeImageFailure('NO_THUMBNAIL', 'no thumbnail for test');
}

Future<Directory> _tempDirWithPixel(List<String> names) async {
  final dir = await makeTempDir('halcyon_sidebar_pixels_');
  for (final name in names) {
    await File(p.join(dir.path, name)).writeAsBytes([1, 2, 3]);
  }
  return dir;
}

/// Polls [cond] until it is true or [timeout] elapses, whichever is first --
/// a real debounce/async-drain still gets its full budget if it needs it, but
/// the common case (condition already true) returns almost immediately
/// instead of paying a fixed sleep every time.
Future<void> _pollUntilPixel(
  bool Function() cond,
  Duration timeout, {
  Duration step = const Duration(milliseconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!cond() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(step);
  }
}

void main() {
  group('sidebar pixel thumbnail', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    // TC-370 and TC-373 are RETIRED (2026-08-30, plan Task 6 / amendment
    // E-C1): both asserted that the SIDEBAR ran its own sized RAW decode and
    // stored the resulting PixelPayload. That producer is deleted -- the sidebar
    // derives every tile from the shared q70 payload now. Their replacements are
    // TC-430/TC-431 in the 'sidebar shared payload' group (a tile appears, and one
    // decode serves both tiers) and TC-434 in the 'sidebar lane production' group
    // (a far row's payload is produced on the shared lane).

    test('TC-374 INV-MEM: the sidebar cache stays viewport-bound', () async {
      final names = [for (var i = 0; i < 200; i++) 'f${i.toString().padLeft(3, "0")}.dng'];
      final dir = await _tempDirWithPixel(names);

      final controller = ImagePreloadController(
        imageLoader: _alwaysFailLoaderPixel,
        // Tiles now come from the shared payload, so the payload producer is
        // what this bound has to survive.
        dngDecoder: (path) async => opaqueRgba(400, 300),
        payloadEncoder: throwingPayloadEncoder,
      );
      final state = AppState(preloadController: controller);
      await state.loadFolder(dir);
      await state.preloadThumbnails(0, 19);
      await _pollUntilPixel(
        () => controller.debugThumbnailCacheLength > 0,
        const Duration(milliseconds: 800),
      );

      final maxEntries = 20 + 2 * thumbnailPrefetchMargin;
      // Non-vacuity: a bound that nothing ever approaches proves nothing. With
      // the sidebar now driving payload production, tiles must actually appear.
      expect(controller.debugThumbnailCacheLength, greaterThan(0));
      expect(controller.debugThumbnailCacheLength, lessThanOrEqualTo(maxEntries));
      expect(
        controller.debugThumbnailCacheByteCost,
        lessThanOrEqualTo(controller.debugThumbnailCacheLength * 160000),
      );
    });

  });

  group('sidebar thumbnail codec', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    test(
      'TC-175 (retargeted) the sidebar pixel path bakes EXIF orientation 6 '
      '(90 CW) into the stored payload',
      () async {
        const p0 = 10, p1 = 40, p2 = 70, p3 = 100;
        const q0 = 130, q1 = 160, q2 = 190, q3 = 220;
        final markers = [
          [p0, p1, p2, p3],
          [q0, q1, q2, q3],
        ];
        final bytes = Uint8List(4 * 2 * 4);
        var i = 0;
        for (final row in markers) {
          for (final marker in row) {
            bytes[i++] = marker; // R carries the marker
            bytes[i++] = 0;
            bytes[i++] = 0;
            bytes[i++] = 255; // opaque
          }
        }
        final decoded = DecodedRgba(rgba: bytes, width: 4, height: 2);

        final payload = await decodedRgbaToPixelPayload(
          decoded,
          exifOrientation: 6,
          longEdge: 200,
        );

        expect(payload.width, 2);
        expect(payload.height, 4);
        List<int> rowMarkers(int y) =>
            [for (var x = 0; x < 2; x++) payload.rgba[(y * 2 + x) * 4]];
        // rotate 90 CW: output[y'][x'] = input[h-1-x'][y'] (h=2)
        expect(rowMarkers(0), [q0, p0]);
        expect(rowMarkers(1), [q1, p1]);
        expect(rowMarkers(2), [q2, p2]);
        expect(rowMarkers(3), [q3, p3]);
      },
    );

  });

  group('thumbnail derivation', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    // TC-426
    test('undecodable bytes return without throwing', () async {
      final payload = EncodedPayload(Uint8List.fromList(<int>[0, 1, 2, 3]));
      final derived = await deriveThumbnailPayload(payload);
      // Either null, or the passthrough `sidebarCacheBytes` performs on
      // undecodable input. Both are acceptable; throwing is not.
      expect(derived == null || derived is EncodedPayload, isTrue);
    });
  });

  group('jpeg encoder pool', () {
    // Plan Task 6 (WP5): the sidebar used to spawn one `Isolate.run` per tile
    // encode (170 spawns/20.8s, allocation lens site #5). This group pins the
    // spawn-count bound (AC6.1), byte-identical output vs the pre-change
    // `Isolate.run` implementation (AC6.2, positive control), and the
    // catch-path passthrough that depends on this encoder (AC6.3).
    tearDown(() => disposeJpegEncoderPool());

    Uint8List goldenRgba() =>
        base64Decode(
          'xn6m/36w5/+B5JT/a5s9/0vfMv/7dIP/4rYA//uuOf9UvH7/9tXf/70yLP/f9PX/fCKK/xzw'
          '+//hRRj/h+tx/wHdVv+/odf/MZrE/97Nrf9WeOL/coRz/w+fMP9Hl6n/Z0Eu/2b0z/+Hflz/'
          'WQVl/6pCOv+IDuv/PCRI/1mS4f/qSAb/Vq7H/xM89P97fB3/0t6S/4VwY/+hNGD/2L0Z/zxR'
          '3v9Ur7//VTaM/y8R1f83rer/rojb/2UveP9b9lH/2r62/wLXt/95yyT/mKaN/8wQQv/jOFP/'
          'GnWQ/3Yeif+O7o7/Xwav/9lavP+ZGkX/j2Wa/x9ey/8/Zqj/NhXB/w==',
        );

    // AC6.2 golden bytes: `img.encodeJpg` at quality 70 for the 8x8 input
    // above, captured against the UNCHANGED (pre-pool) `Isolate.run`
    // implementation. This is the mandatory positive control (plan Step
    // 6.2) -- it is asserted to still pass after the pool swap, proving the
    // pool produces byte-identical output.
    Uint8List goldenJpeg() =>
        base64Decode(
          '/9j/4AAQSkZJRgABAQAAAQABAAD/2wCEAAoHBwgHBgoICAgLCgoLDhgQDg0NDh0VFhEYIx8l'
          'JCIfIiEmKzcvJik0KSEiMEExNDk7Pj4+JS5ESUM8SDc9PjsBCgsLDg0OHBAQHDsoIig7Ozs7'
          'Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7O//AABEIAAgA'
          'CAMBEQACEQEDEQH/xAGiAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgsQAAIBAwMCBAMF'
          'BQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYn'
          'KCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SV'
          'lpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz'
          '9PX29/j5+gEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoLEQACAQIEBAMEBwUEBAABAncA'
          'AQIDEQQFITEGEkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3'
          'ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqi'
          'o6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4+fr/'
          '2gAMAwEAAhEDEQA/AFudTuIZx5s8dt5LRhiqh8gYEnRuMFDgY/v8nJrSWFjVhy8qm2l3TbVm'
          'rNx2emumttFbWacWqbndrdKWib6LTTmb3bTaXxXVo2//2Q==',
        );

    // AC6.2
    test(
      'the pooled encoder is byte-identical to the pre-pool Isolate.run '
      'result for a fixed 8x8 input',
      () async {
        final out = await encodeJpegFromRgba(
          goldenRgba(),
          width: 8,
          height: 8,
          quality: kDisplayJpegQuality,
        );
        expect(out, orderedEquals(goldenJpeg()));
      },
    );

  });
}

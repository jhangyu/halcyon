import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/decoded_rgba_image_provider.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/exif_orientation.dart';
import 'package:halcyon_flutter/services/image_pipeline/full_decoder_dispatch.dart';
import 'package:halcyon_flutter/services/image_pipeline/still_decode_service.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:image/image.dart' as img;

import '../../support/synthetic_dng.dart';
import '../../support/temp_dirs.dart';

/// A 2x3 opaque source: R carries a per-pixel marker so a wrong permutation
/// cannot pass by accident, and A is 0xFF everywhere so the premultiplied
/// (readback) and straight (short-circuit) encodings are byte-identical.
DecodedRgba _sourceShort() {
  const markers = <int>[10, 50, 90, 130, 170, 210];
  final bytes = Uint8List(2 * 3 * 4);
  for (var i = 0; i < markers.length; i++) {
    bytes[i * 4] = markers[i];
    bytes[i * 4 + 3] = 255;
  }
  return DecodedRgba(rgba: bytes, width: 2, height: 3);
}

/// A gate the test opens by hand. `requests` counts slot requests, so
/// "gated exactly once" and "never gated" are both directly assertable.
class ManualGate {
  final List<Completer<void>> _waiting = [];
  int requests = 0;

  Future<void> call() {
    requests++;
    final completer = Completer<void>();
    _waiting.add(completer);
    return completer.future;
  }

  void openAll() {
    final due = List<Completer<void>>.of(_waiting);
    _waiting.clear();
    for (final completer in due) {
      completer.complete();
    }
  }
}

// A 2x3 source image whose every pixel is a distinct marker, so a wrong
// orientation cannot pass by accident. Shape-only assertions have no
// discriminating power here: 90CW and 90CCW produce the SAME 3x2 shape, and
// mirrored/unmirrored produce the same shape as each other. Only per-pixel
// identity separates all 8 EXIF cases.
//
//   src (w=2, h=3):   A B
//                     C D
//                     E F
const int a = 10, b = 50, c = 90, d = 130, e = 170, f = 210;

DecodedRgba _sourceProvider() {
  const rows = <List<int>>[
    [a, b],
    [c, d],
    [e, f],
  ];
  final bytes = Uint8List(2 * 3 * 4);
  var i = 0;
  for (final row in rows) {
    for (final marker in row) {
      bytes[i++] = marker; // R carries the marker
      bytes[i++] = 0;
      bytes[i++] = 0;
      bytes[i++] = 255; // opaque, so premultiplication is a no-op
    }
  }
  return DecodedRgba(rgba: bytes, width: 2, height: 3);
}

/// T2 (docs/logs/2026-09-06/h1h2-plan.md ticket T2, spec §1.6/§3 AC-H1-3):
/// pins H1-A's `pixelPayloadFromOrientedImage` (decoded_rgba_image_provider.dart)
/// mechanically -- byte-equivalence against the OLD shape
/// (`decodedRgbaToPixelPayload` alone) for all 8 EXIF orientations at scale
/// 1.0, plus a downscale-arm shape/placement check.
///
/// Marker fixture and `_expected` table borrowed verbatim from
/// the 'decoded rgba image provider' group (same file, same convention) so a
/// wrong orientation cannot pass by shape alone -- 90CW/90CCW share a shape,
/// mirrored/unmirrored share a shape, only per-pixel markers discriminate
/// all 8 cases.
const int aO = 10, bO = 50, cO = 90, dO = 130, eO = 170, fO = 210;

DecodedRgba source2x3() {
  const rows = <List<int>>[
    [aO, bO],
    [cO, dO],
    [eO, fO],
  ];
  final bytes = Uint8List(2 * 3 * 4);
  var i = 0;
  for (final row in rows) {
    for (final marker in row) {
      bytes[i++] = marker;
      bytes[i++] = 0;
      bytes[i++] = 0;
      bytes[i++] = 255; // opaque: premultiplied/straight agree
    }
  }
  return DecodedRgba(rgba: bytes, width: 2, height: 3);
}

const _expectedO = <int, List<List<int>>>{
  1: [
    [aO, bO],
    [cO, dO],
    [eO, fO],
  ],
  2: [
    [bO, aO],
    [dO, cO],
    [fO, eO],
  ],
  3: [
    [fO, eO],
    [dO, cO],
    [bO, aO],
  ],
  4: [
    [eO, fO],
    [cO, dO],
    [aO, bO],
  ],
  5: [
    [aO, cO, eO],
    [bO, dO, fO],
  ],
  6: [
    [eO, cO, aO],
    [fO, dO, bO],
  ],
  7: [
    [fO, dO, bO],
    [eO, cO, aO],
  ],
  8: [
    [bO, dO, fO],
    [aO, cO, eO],
  ],
};

List<List<int>> gridOfO(PixelPayload payload) => List.generate(
  payload.height,
  (y) =>
      List.generate(payload.width, (x) => payload.rgba[(y * payload.width + x) * 4]),
);

/// Runs the NEW shape (spec §1.1's branch): full-res oriented pixels first,
/// then EITHER the identity short-circuit (fullRes.image == null) OR
/// `pixelPayloadFromOrientedImage` derived from the retained oriented image.
/// Disposes the oriented image itself (test-owned here; production ownership
/// is the caller's per OrientedFullRes's doc, ticket T1/T5 territory).
Future<PixelPayload> newShapePixels(
  DecodedRgba decoded, {
  required int exifOrientation,
  required int longEdge,
}) async {
  final fullRes = await decodedRgbaToOrientedFullRes(
    decoded,
    exifOrientation: exifOrientation,
  );
  try {
    if (fullRes.image == null) {
      return await decodedRgbaToPixelPayload(
        decoded,
        exifOrientation: exifOrientation,
        longEdge: longEdge,
      );
    }
    return await pixelPayloadFromOrientedImage(
      fullRes.image!,
      longEdge: longEdge,
    );
  } finally {
    fullRes.image?.dispose();
  }
}

/// A 4x2 RGBA buffer whose first pixel is a distinct marker, so a test cannot
/// pass by receiving "some" DecodedRgba.
DecodedRgba _fakeDecoded({int width = 4, int height = 2}) {
  final rgba = Uint8List(width * height * 4);
  rgba[0] = 0xA5;
  return DecodedRgba(rgba: rgba, width: width, height: height);
}

void main() {
  group('decoded rgba shortcircuit', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    // TC-1277 -- T6 (SR-2). BOTH halves are load-bearing: identity alone would
    // also pass for a copy holding the wrong bytes, and equality alone would
    // pass for the alias this task deletes.
    test('identity short-circuit returns an owned copy, not the pooled buffer',
        () async {
      final src = _sourceShort();
      final payload =
          await decodedRgbaToPixelPayload(src, exifOrientation: 1, longEdge: 0);
      expect(
        identical(payload.rgba, src.rgba),
        isFalse,
        reason: 'the pooled slot must stay returnable on every outcome',
      );
      expect(
        payload.rgba,
        orderedEquals(src.rgba),
        reason: 'the copy must be byte-identical to the buffer it copies',
      );
      // A copy, not a view onto the same store: mutating the source must not
      // be visible through the payload.
      src.rgba[0] = src.rgba[0] ^ 0xFF;
      expect(payload.rgba[0], isNot(src.rgba[0]));
    });

    // TC-821 -- the short-circuit must be byte-equal to the GPU round trip it
    // replaces. `decodedRgbaToImage` is the same upload+orient path the old
    // implementation used, so its readback is the reference output.
    test('short-circuit bytes equal the GPU round trip for an opaque frame',
        () async {
      final src = _sourceShort();
      final image = await decodedRgbaToImage(src, exifOrientation: 1);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      final reference = data!.buffer.asUint8List();

      final payload =
          await decodedRgbaToPixelPayload(src, exifOrientation: 1, longEdge: 0);
      expect(payload.rgba, orderedEquals(reference));
    });

    // TC-822 -- the out-of-bounds guard must survive the short-circuit.
    test('buffer/dimension mismatch still throws on the short-circuit path',
        () async {
      final bad = DecodedRgba(rgba: Uint8List(4), width: 2, height: 3);
      expect(
        () => decodedRgbaToPixelPayload(bad, exifOrientation: 1, longEdge: 0),
        throwsArgumentError,
      );
    });

    // TC-1280 -- T7 (mem8 SR-3): the assumption Step 7.1's release rests on.
    // `ui.decodeImageFromPixels` COPIES out of the source buffer before its
    // callback fires, so returning the slot at that point cannot tear the
    // image. If that were false, the next decode into the same slot would
    // corrupt an already-materialized frame -- silently, with no exception.
    // The measured corpus is 0% rotated, so nothing but this test covers it.
    test('rotated image survives a subsequent write into the source buffer',
        () async {
      final rgba = Uint8List(2 * 3 * 4);
      for (var i = 0; i < rgba.length; i += 4) {
        rgba[i] = 0x40;
        rgba[i + 1] = 0x80;
        rgba[i + 2] = 0xC0;
        rgba[i + 3] = 0xFF;
      }
      final src = DecodedRgba(rgba: rgba, width: 2, height: 3);

      final full = await decodedRgbaToOrientedFullRes(src, exifOrientation: 6);
      final before =
          await full.image!.toByteData(format: ui.ImageByteFormat.rawRgba);
      final expected = Uint8List.fromList(before!.buffer.asUint8List());

      // Simulate the next decode landing in the same pooled slot.
      rgba.fillRange(0, rgba.length, 0x5A);

      final after =
          await full.image!.toByteData(format: ui.ImageByteFormat.rawRgba);
      expect(
        after!.buffer.asUint8List(),
        orderedEquals(expected),
        reason: 'the engine must have copied at decodeImageFromPixels; if this '
            'fails, T7 Step 7.1 is unsound and the release must move back',
      );
      full.image!.dispose();
    });

  });

  group('decoded rgba image provider', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    group('applyExifOrientation caller-owns contract', () {
      test(
        'never disposes src, for either the identity or a real transform',
        () async {
          final src = await decodedRgbaToImage(_sourceProvider(), exifOrientation: 1);
          addTearDown(src.dispose);

          final identity = await applyExifOrientation(src, 1);
          expect(src.debugDisposed, isFalse);
          expect(identical(identity, src), isTrue);

          final rotated = await applyExifOrientation(src, 6);
          addTearDown(rotated.dispose);
          expect(
            src.debugDisposed,
            isFalse,
            reason: 'the caller owns src; this function must never dispose it',
          );
          expect(rotated.width, 3);
          expect(rotated.height, 2);
        },
      );
    });

    test('TC-322: a TIFF with Orientation 6 renders 90 degrees clockwise, '
        'swapping width and height exactly once', () async {
      // A real 2x3 TIFF whose six pixels carry six distinct R-channel markers.
      // Shape alone cannot separate 90CW from 90CCW (both give 3x2), so the
      // marker grid is what makes this test discriminating.
      const rows = <List<int>>[
        [a, b],
        [c, d],
        [e, f],
      ];
      final source = img.Image(width: 2, height: 3);
      for (var y = 0; y < 3; y++) {
        for (var x = 0; x < 2; x++) {
          source.setPixelRgb(x, y, rows[y][x], 0, 0);
        }
      }
      final tmp = makeTempDirSync('halcyon_tiff_orient');
      final path = '${tmp.path}${Platform.pathSeparator}orient6.tif';
      File(path).writeAsBytesSync(img.encodeTiff(source));

      // The real TIFF arm: package:image does NOT bake orientation, so applying
      // it downstream is required, not belt-and-braces.
      final decoded = await decodeTiffFull(path);
      expect(decoded.width, 2);
      expect(decoded.height, 3);

      final payload = await decodedRgbaToPixelPayload(
        decoded,
        exifOrientation: 6,
        longEdge: 2800,
      );
      expect(payload.width, 3, reason: 'orientation 6 swaps the axes');
      expect(payload.height, 2);
      expect(payload.rgba.length, 3 * 2 * 4);

      // Orientation 6 = rotate 90 clockwise:
      //   A B          E C A
      //   C D    ->    F D B
      //   E F
      final grid = <List<int>>[];
      for (var y = 0; y < 2; y++) {
        final row = <int>[];
        for (var x = 0; x < 3; x++) {
          row.add(payload.rgba[(y * 3 + x) * 4]);
        }
        grid.add(row);
      }
      expect(grid, [
        [e, c, a],
        [f, d, b],
      ]);
    });
  });

  group('decoded rgba image provider orientation', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    group('TC-1002: OLD vs NEW shape, byte-equal at scale 1.0, all 8 orientations', () {
      for (final orientation in _expectedO.keys) {
        test('orientation $orientation', () async {
          final oldPayload = await decodedRgbaToPixelPayload(
            source2x3(),
            exifOrientation: orientation,
            longEdge: 0, // 0 = never-upscale rule's "no cap" -> scale stays 1.0
          );
          final newPayload = await newShapePixels(
            source2x3(),
            exifOrientation: orientation,
            longEdge: 0,
          );

          expect(newPayload.width, oldPayload.width);
          expect(newPayload.height, oldPayload.height);
          expect(
            newPayload.rgba,
            oldPayload.rgba,
            reason:
                'pixelPayloadFromOrientedImage must be byte-identical to the '
                'old decodedRgbaToPixelPayload shape at scale 1.0 for '
                'orientation $orientation',
          );
          // Cross-check against the hand-written table too, not just OLD==NEW
          // (a bug shared by both call shapes would otherwise be invisible).
          expect(gridOfO(newPayload), _expectedO[orientation]);
        });
      }
    });

    group('TC-1003: downscale arm (dimensions + corner placement, not byte-exactness)', () {
      // Same 2x3 marker layout, each marker inflated to a uniform 2x2 block so
      // a 0.5x downscale collapses each block back to one pixel of its own
      // marker -- same recipe as the 'decoded rgba image provider' group's
      // blockySource(), reused here rather than re-derived so a formula bug in
      // one file cannot rubber-stamp the same bug in the other.
      DecodedRgba blockySource() {
        const rows = <List<int>>[
          [aO, bO],
          [cO, dO],
          [eO, fO],
        ];
        final bytes = Uint8List(4 * 6 * 4);
        for (var y = 0; y < 6; y++) {
          for (var x = 0; x < 4; x++) {
            final marker = rows[y ~/ 2][x ~/ 2];
            final i = (y * 4 + x) * 4;
            bytes[i] = marker;
            bytes[i + 3] = 255;
          }
        }
        return DecodedRgba(rgba: bytes, width: 4, height: 6);
      }

      for (final orientation in _expectedO.keys) {
        test('orientation $orientation downscaled to longEdge 3', () async {
          // Oriented long edge is 6 for every case (4x6 <-> 6x4), so longEdge 3
          // is a clean 0.5x for all eight -- same convention as the existing
          // decodedRgbaToPixelPayload TC-069 suite.
          final payload = await newShapePixels(
            blockySource(),
            exifOrientation: orientation,
            longEdge: 3,
          );
          final expected = _expectedO[orientation]!;
          expect(payload.width, expected.first.length);
          expect(payload.height, expected.length);
          // Corner-colour placement, not byte-exactness (spec §1.6 / plan T2
          // step 2): resampling legitimately differs in rounding between the
          // old single-pass rotate+scale and the new two-pass (rotate once,
          // then a SEPARATE scaled draw off the retained oriented image) --
          // this fixture's blocks are uniform so the corners survive either
          // rounding path unambiguously.
          final grid = gridOfO(payload);
          expect(grid.first.first, expected.first.first, reason: 'top-left corner');
          expect(grid.first.last, expected.first.last, reason: 'top-right corner');
          expect(grid.last.first, expected.last.first, reason: 'bottom-left corner');
          expect(grid.last.last, expected.last.last, reason: 'bottom-right corner');
        });
      }

    });

    test(
      'pixelPayloadFromOrientedImage borrows its argument: never disposes it',
      () async {
        final fullRes = await decodedRgbaToOrientedFullRes(
          source2x3(),
          exifOrientation: 6, // non-identity: image is non-null
        );
        final oriented = fullRes.image!;
        addTearDown(oriented.dispose);

        await pixelPayloadFromOrientedImage(oriented, longEdge: 0);
        expect(
          oriented.debugDisposed,
          isFalse,
          reason: 'the caller owns OrientedFullRes.image; this function must '
              'never dispose it (spec §1.2/§1.4)',
        );

        // And again, on the downscale arm.
        await pixelPayloadFromOrientedImage(oriented, longEdge: 1);
        expect(oriented.debugDisposed, isFalse);
      },
    );

    // NOTE (attempted, not included): spec §1.2 step 4 documents a `StateError`
    // for a null `toByteData` readback, mirroring `:206-208`'s wording family.
    // That arm could not be exercised independently here: the only way to make
    // a LIVE `ui.Image` return null from `toByteData` is to dispose it first,
    // and a disposed image instead trips the engine's own
    // `debugAssertNotDisposed` (an `AssertionError` inside `dart:ui`, before
    // this function's own null-check ever runs) -- observed directly rather
    // than assumed. Not a T2 finding to act on (T1's code is out of scope for
    // this ticket); noted here as an uncertainty for the report rather than
    // silently dropped.
  });

  group('full decoder dispatch', () {
    late Directory tmp;

    setUpAll(() {
      tmp = Directory.systemTemp.createTempSync('halcyon_dispatch');
    });
    tearDownAll(() => deleteTempDir(tmp));

    Future<String> write(String name, Uint8List bytes) async {
      final file = File('${tmp.path}${Platform.pathSeparator}$name');
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    }

    /// A real, decodable 4x2 TIFF with a distinguishable pixel pattern.
    Uint8List realTiff({int width = 4, int height = 2}) {
      final image = img.Image(width: width, height: height);
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          image.setPixelRgb(x, y, (x * 30) & 0xFF, (y * 60) & 0xFF, 7);
        }
      }
      return img.encodeTiff(image);
    }

    group('dispatchFullDecode', () {
      test('TC-309: throws UnsupportedError for an unroutable extension',
          () async {
        Future<DecodedRgba> never(String path) async => fail('must not run');
        for (final name in ['a.xyz', 'b.jpg', 'c.webp', 'd.cr2']) {
          await expectLater(
            dispatchFullDecode(
              '${tmp.path}${Platform.pathSeparator}$name',
              rawArm: never,
              tiffArm: never,
            ),
            throwsUnsupportedError,
            reason: '$name has no full-decode route',
          );
        }
      });
    });

    group('TIFF arm', () {
      test('decodes a real TIFF to a self-consistent RGBA buffer', () async {
        final path = await write('good.tif', realTiff());
        final decoded = await decodeTiffFull(path);
        expect(decoded.width, 4);
        expect(decoded.height, 2);
        expect(decoded.rgba.length, 4 * 2 * 4);
      });

      test('throws on a TIFF package:image cannot decode', () async {
        // buildSyntheticTiffHeader carries no pixel data. The plan assumed
        // `img.decodeTiff` returns null on this input (-> StateError), but
        // package:image ^4.9.2 instead THROWS a TypeError from `_decodeTile`
        // (no StripOffsets). The plan already treats a decodeTiff throw as an
        // unchanged rethrow / permanent miss, so this widens only the assertion
        // to match on-disk reality: an undecodable TIFF makes the full arm
        // throw (StateError from the null path OR the library's own Error).
        final path = await write(
          'corrupt.tif',
          buildSyntheticTiffHeader(width: 800, height: 600),
        );
        await expectLater(decodeTiffFull(path), throwsA(isA<Error>()));
      });

      test('TC-308: the TIFF arm refuses an over-budget extent BEFORE any '
          'decode is attempted', () async {
        var decodeAttempts = 0;
        Future<DecodedRgba> spy(Uint8List bytes, {int? maxDim}) async {
          decodeAttempts++;
          return _fakeDecoded();
        }

        final path = await write(
          'huge_sidebar.tif',
          buildSyntheticTiffHeader(width: 30000, height: 30000),
        );
        await expectLater(
          decodeTiffFull(path, decodeBytes: spy),
          throwsA(
            isA<ImageTooLargeException>().having(
              (e) => e.message,
              'message',
              contains('IMAGE_TOO_LARGE'),
            ),
          ),
        );
        expect(
          decodeAttempts,
          0,
          reason: 'the budget refusal must precede the decode, not follow it',
        );
      });

    });

    group('phase-2 HEIC arm', () {
      test('TC-328: a length/geometry mismatch is rejected before it can reach '
          'decodeImageFromPixels', () async {
        // The adapter's own check. A buffer that disagrees with its declared
        // geometry would otherwise blow _imageFromPixels' assert deep inside the
        // provider, where the message names neither the file nor the decoder.
        await expectLater(
          stillImageToDecodedRgba(
            rgba: Uint8List(4 * 2 * 4 - 1),
            width: 4,
            height: 2,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('31'), contains('32')),
            ),
          ),
        );
      });

      test('TC-328: a consistent buffer passes through unchanged', () async {
        final rgba = Uint8List(4 * 2 * 4);
        rgba[0] = 0xA5;
        final decoded =
            await stillImageToDecodedRgba(rgba: rgba, width: 4, height: 2);
        expect(decoded.width, 4);
        expect(decoded.height, 2);
        expect(decoded.rgba[0], 0xA5);
      });
    });

    group('codec expansion: AVIF and JXL routing', () {
      late List<String> firedArms;

      Future<DecodedRgba> spyArm(String name) async {
        firedArms.add(name);
        return DecodedRgba(rgba: Uint8List(4), width: 1, height: 1);
      }

      setUp(() => firedArms = []);

      test('an unknown extension still throws UnsupportedError', () async {
        expect(
          () => dispatchFullDecode('tmp/x.xyz',
              stillArm: (p) => spyArm('still'),
              tiffArm: (p) => spyArm('tiff'),
              rawArm: (p) => spyArm('raw'),
              ),
          throwsA(isA<UnsupportedError>()),
        );
      });

    });
  });

  group('decoded rgba residual orientation', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    /// A 2x3 opaque frame whose decoder already applied orientation
    /// [appliedOrientation].
    DecodedRgba nativelyOriented(int appliedOrientation) {
      final bytes = Uint8List(2 * 3 * 4);
      for (var p = 0; p < 6; p++) {
        bytes[p * 4] = 10 + p * 20;
        bytes[p * 4 + 3] = 0xFF;
      }
      return DecodedRgba(
        rgba: bytes,
        width: 2,
        height: 3,
        appliedOrientation: appliedOrientation,
      );
    }

    // TC-1086 -- AC-7.1: declared == applied means the residual is identity,
    // so the short-circuit runs and the native buffer is kept, not copied.
    test('declared 6 + applied 6 short-circuits and keeps the native buffer',
        () async {
      final src = nativelyOriented(6);
      final full =
          await decodedRgbaToOrientedFullRes(src, exifOrientation: 6);
      expect(full.image, isNull);
      expect(identical(full.rgba, src.rgba), isTrue);
    });

    // TC-1087 -- AC-7.2: the legacy arm (decoder applied nothing) is
    // untouched -- a GPU pass still runs and a handle comes back.
    test('declared 6 + applied 1 still runs the GPU pass', () async {
      final src = nativelyOriented(1);
      final full =
          await decodedRgbaToOrientedFullRes(src, exifOrientation: 6);
      expect(full.image, isNotNull);
      full.image!.dispose();
    });

  });

  group('exif orientation', () {
    test('TC-213 exifTransformFor maps all eight EXIF values', () {
      expect(exifTransformFor(1), (quarterTurnsCw: 0, mirrored: false));
      expect(exifTransformFor(2), (quarterTurnsCw: 0, mirrored: true));
      expect(exifTransformFor(3), (quarterTurnsCw: 2, mirrored: false));
      expect(exifTransformFor(4), (quarterTurnsCw: 2, mirrored: true));
      expect(exifTransformFor(5), (quarterTurnsCw: 1, mirrored: true));
      expect(exifTransformFor(6), (quarterTurnsCw: 1, mirrored: false));
      expect(exifTransformFor(7), (quarterTurnsCw: 3, mirrored: true));
      expect(exifTransformFor(8), (quarterTurnsCw: 3, mirrored: false));
    });

    test('TC-213b an unrecognised orientation is identity, not a guess', () {
      expect(exifTransformFor(0), (quarterTurnsCw: 0, mirrored: false));
      expect(exifTransformFor(9), (quarterTurnsCw: 0, mirrored: false));
      expect(exifTransformFor(-1), (quarterTurnsCw: 0, mirrored: false));
    });
  });
}

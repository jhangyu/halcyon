import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ceyx/ceyx.dart'
    show CeyxImageFormat, CeyxOutputFormat, ceyxOutputFormatByteCount;
import 'package:exif/exif.dart' as pkg_exif;
import 'package:ffi/ffi.dart' show malloc;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../support/temp_dirs.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/decoded_rgba_image_provider.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/library/photo_export_service.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../../support/sample_photos.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('halcyon_export_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  // M6 P3.6 (F-11): default export byte source is decode -> resize -> encode
  // in pure Dart (exportBytesFor), not the halcyon/thumbnail channel. This is
  // the Appendix-B rewrite of this file's default-fetch case (the seam it
  // exercises changed: ExportBytesFetch's DEFAULT implementation moved off
  // the channel; the typedef signature itself is unchanged).
  group('default fetch (no fetchBytes injected): pure-Dart export pipeline', () {
    const thumbnailChannel = MethodChannel('halcyon/thumbnail');

    setUp(() {
      // Proves the default path never reaches the channel (AC of this task):
      // any call is a hard failure of the test, not a silent fallback.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(thumbnailChannel, (call) async {
        throw MissingPluginException(
          'halcyon/thumbnail must not be reached by the default export path',
        );
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(thumbnailChannel, null);
    });

    test(
      'a no-preview DNG with an injected decoder exports via the raw-decode '
      'branch, no channel call',
      () async {
        final noPreview = File('${sampleRootDir.path}/$kSampleNoPreviewDng');

        final destDir = Directory(p.join(tempDir.path, 'out'));
        await destDir.create();
        final items = [
          PhotoItem(
            id: 'sample',
            status: PhotoStatus.starred,
            files: [File(noPreview.path)],
          ),
        ];

        Future<DecodedRgba> fakeDecoder(String path) async {
          // 4x2, two solid colours (red left half, blue right half) so an
          // orientation bug would be visible if this test asserted pixels;
          // here we assert only that a valid JPEG comes out.
          final width = 4, height = 2;
          final rgba = Uint8List(width * height * 4);
          for (var y = 0; y < height; y++) {
            for (var x = 0; x < width; x++) {
              final i = (y * width + x) * 4;
              final isLeft = x < width ~/ 2;
              rgba[i] = isLeft ? 255 : 0;
              rgba[i + 1] = 0;
              rgba[i + 2] = isLeft ? 0 : 255;
              rgba[i + 3] = 255;
            }
          }
          return DecodedRgba(rgba: rgba, width: width, height: height);
        }

        final service = PhotoExportService(decoder: fakeDecoder);
        final outcome = await service.exportStarred(items, destDir);

        expect(outcome.failures, isEmpty);
        expect(outcome.exportedCount, 1);
        final outFile = File(
          p.join(
            destDir.path,
            '${p.basenameWithoutExtension(noPreview.path)}.jpg',
          ),
        );
        final decoded = img.decodeJpg(await outFile.readAsBytes());
        expect(decoded, isNotNull);
      },
    );

  }, skip: samplePhotosSkipReason);

  // M6 P3 review (task #6), P-14 ruling: exported JPEGs must carry the
  // source file's EXIF metadata again, with Orientation forced to 1. The
  // source is a small TIFF with known tags (a real sample costs ~1 s of
  // full-size preview decode and carries no DateTimeOriginal on some bodies);
  // its Orientation is 6 so the forcing to 1 is actually exercised.
  group('exportBytesFor: yuv420 decoder frame', () {
    test('a yuv420 decoder frame is converted and exports a JPEG', () async {
      addTearDown(debugResetUpconvertSeam);
      const width = 4, height = 2;
      debugUpconvertConverter = ({
        required srcAddress,
        required srcCapacity,
        required dstAddress,
        required dstCapacity,
        required width,
        required height,
      }) {
        ffi.Pointer<ffi.Uint8>.fromAddress(dstAddress)
            .asTypedList(dstCapacity)
            .fillRange(0, dstCapacity, 0xFF);
      };
      var sourceReleases = 0;
      // Native memory: the converter reads the source by address (a frame
      // without one is refused). Freed when the test ends.
      final length =
          ceyxOutputFormatByteCount(CeyxOutputFormat.yuv420, width, height);
      final native = malloc<ffi.Uint8>(length);
      addTearDown(() => malloc.free(native));
      final yuv = DecodedRgba(
        rgba: native.asTypedList(length),
        width: width,
        height: height,
        format: CeyxOutputFormat.yuv420,
        nativeAddress: native.address,
        releaseNative: () => sourceReleases++,
      );
      // A TIFF routes to the decoder (NativeImageNeedsRawDecode) with no
      // sample files needed, so this test always runs.
      final tmp = makeTempDirSync('halcyon_yuv_export');
      final tif = File('${tmp.path}${Platform.pathSeparator}s.tif')
        ..writeAsBytesSync(img.encodeTiff(img.Image(width: 8, height: 4)));
      final bytes = await PhotoExportService.exportBytesFor(
        tif.path,
        decoder: (_) async => yuv,
      );
      expect(bytes, isNotNull);
      expect(img.decodeJpg(bytes!), isNotNull);
      expect(sourceReleases, 1);
    });

  });

  group('exportBytesFor: source EXIF carry-over (P3 review P-14 ruling)', () {
    test(
      'export carries source Make/Model/DateTimeOriginal into the output '
      'JPEG, with Orientation forced to 1',
      () async {
        final source = img.Image(width: 60, height: 40);
        source.exif.imageIfd['Make'] = 'TestMake';
        source.exif.imageIfd['Model'] = 'TestModel';
        source.exif.imageIfd.orientation = 6;
        source.exif.exifIfd['DateTimeOriginal'] = '2026:10:24 12:00:00';
        final tmp = makeTempDirSync('halcyon_exif_export');
        final path = '${tmp.path}${Platform.pathSeparator}source.tif';
        File(path).writeAsBytesSync(img.encodeTiff(source));
        final sourceTags = await pkg_exif.readExifFromFile(File(path));
        expect(sourceTags['Image Make']?.printable, 'TestMake');
        expect(sourceTags['EXIF DateTimeOriginal']?.printable,
            '2026:10:24 12:00:00');

        final rgba = Uint8List(600 * 400 * 4);
        for (var i = 3; i < rgba.length; i += 4) {
          rgba[i] = 255; // opaque
        }
        final exported = await PhotoExportService.exportBytesFor(
          path,
          decoder: (p) async =>
              DecodedRgba(rgba: rgba, width: 600, height: 400),
          longEdge: 480,
        );
        expect(exported, isNotNull);

        // Read the output through an INDEPENDENT oracle (pkg:exif on the raw
        // bytes): `img.decodeJpg` clears the Orientation tag on every decode
        // because it bakes orientation into pixel layout, so the decoded
        // image can never show what bytes were written.
        final outputTags = await pkg_exif.readExifFromBytes(exported!);
        expect(outputTags['Image Make']?.printable, 'TestMake');
        expect(outputTags['Image Model']?.printable, 'TestModel');
        expect(outputTags['EXIF DateTimeOriginal']?.printable,
            '2026:10:24 12:00:00');
        expect(outputTags['Image Orientation']?.values.firstAsInt(), 1,
            reason: 'orientation must be forced to 1 in the exported bytes');
      },
    );
  });

  // M6 P3.6 (F-11): the 8-case EXIF orientation mapping applied to raw
  // (unrotated) FFI decode output. A 2x1 two-colour image makes a wrong
  // rotate/flip choice visible via pixel position.
  group('bakeExifOnDecoded: all 8 EXIF orientation values', () {
    img.Image twoByOne() {
      final image = img.Image(width: 2, height: 1, numChannels: 4);
      image.setPixelRgba(0, 0, 255, 0, 0, 255); // left = red
      image.setPixelRgba(1, 0, 0, 0, 255, 255); // right = blue
      return image;
    }

    (int, int, int, int) rgbaAt(img.Image image, int x, int y) {
      final px = image.getPixel(x, y);
      return (px.r.toInt(), px.g.toInt(), px.b.toInt(), px.a.toInt());
    }

    const red = (255, 0, 0, 255);
    const blue = (0, 0, 255, 255);

    test('orientation 1: identity', () {
      final out = bakeExifOnDecoded(twoByOne(), 1);
      expect(out.width, 2);
      expect(out.height, 1);
      expect(rgbaAt(out, 0, 0), red);
      expect(rgbaAt(out, 1, 0), blue);
    });

    test('orientation 2: flip horizontal', () {
      final out = bakeExifOnDecoded(twoByOne(), 2);
      expect(out.width, 2);
      expect(out.height, 1);
      expect(rgbaAt(out, 0, 0), blue);
      expect(rgbaAt(out, 1, 0), red);
    });

    test('orientation 3: rotate 180', () {
      final out = bakeExifOnDecoded(twoByOne(), 3);
      expect(out.width, 2);
      expect(out.height, 1);
      expect(rgbaAt(out, 0, 0), blue);
      expect(rgbaAt(out, 1, 0), red);
    });

    test('orientation 4: flip vertical (no-op on a 1-row image, colours'
        ' unchanged)', () {
      final out = bakeExifOnDecoded(twoByOne(), 4);
      expect(out.width, 2);
      expect(out.height, 1);
      expect(rgbaAt(out, 0, 0), red);
      expect(rgbaAt(out, 1, 0), blue);
    });

    test('orientation 5: transpose (rotate 90 + flip horizontal)', () {
      final out = bakeExifOnDecoded(twoByOne(), 5);
      expect(out.width, 1);
      expect(out.height, 2);
      expect(rgbaAt(out, 0, 0), red);
      expect(rgbaAt(out, 0, 1), blue);
    });

    test('orientation 6: rotate 90 CW', () {
      final out = bakeExifOnDecoded(twoByOne(), 6);
      expect(out.width, 1);
      expect(out.height, 2);
      expect(rgbaAt(out, 0, 0), red);
      expect(rgbaAt(out, 0, 1), blue);
    });

    test('orientation 7: transverse (rotate 270 + flip horizontal)', () {
      final out = bakeExifOnDecoded(twoByOne(), 7);
      expect(out.width, 1);
      expect(out.height, 2);
      expect(rgbaAt(out, 0, 0), blue);
      expect(rgbaAt(out, 0, 1), red);
    });

    test('orientation 8: rotate 270 CW', () {
      final out = bakeExifOnDecoded(twoByOne(), 8);
      expect(out.width, 1);
      expect(out.height, 2);
      expect(rgbaAt(out, 0, 0), blue);
      expect(rgbaAt(out, 0, 1), red);
    });
  });

  group('A7 offset-view export regression', () {
    test('TC-214 an offset-view RGBA buffer exports the same pixels', () async {
      const width = 4;
      const height = 4;
      final pixels = Uint8List(width * height * 4);
      for (var i = 0; i < pixels.length; i += 4) {
        pixels[i] = 200; // R
        pixels[i + 1] = 40; // G
        pixels[i + 2] = 10; // B
        pixels[i + 3] = 255; // A
      }
      // The FFI decoder can hand back a VIEW into a larger buffer. Build one
      // with a non-zero offsetInBytes holding the identical pixels.
      final backing = Uint8List(64 + pixels.length)
        ..setRange(64, 64 + pixels.length, pixels);
      final view = Uint8List.view(backing.buffer, 64, pixels.length);
      expect(view.offsetInBytes, 64);

      final flat = await exportJpegForTest(
        DecodedRgba(rgba: pixels, width: width, height: height),
      );
      final offset = await exportJpegForTest(
        DecodedRgba(rgba: view, width: width, height: height),
      );

      expect(offset, isNotNull);
      expect(offset, equals(flat));
    });

    test('TC-215 a length/dimension mismatch returns null, not garbage', () async {
      final short = Uint8List(4 * 4 * 4 - 8);
      final result = await exportJpegForTest(
        DecodedRgba(rgba: short, width: 4, height: 4),
      );
      expect(result, isNull);
    });
  });

  test('TC-323: exporting a TIFF caps the long edge at the chosen stop and '
      'forces Orientation == 1', () async {
    final tmp = makeTempDirSync('halcyon_tiff_export');
    // A real TIFF file must exist at this path: exportBytesFor calls
    // dartImageLoad, whose bitmap branch reads the IFD0 extent and
    // orientation from the file before returning NeedsRawDecode, and
    // _attachSourceExif re-reads the same file with package:exif.
    final path = '${tmp.path}${Platform.pathSeparator}scan.tif';
    File(path).writeAsBytesSync(
      img.encodeTiff(img.Image(width: 60, height: 40)),
    );

    // 600x400 (long edge > 480, 3:2) forces the resize at the smallest stop
    // without a production-resolution buffer; the fake decoder stands in for
    // the dispatching decoder so the test never loads a real dylib.
    final rgba = Uint8List(600 * 400 * 4);
    for (var i = 3; i < rgba.length; i += 4) {
      rgba[i] = 255; // opaque
    }
    final jpeg = await PhotoExportService.exportBytesFor(
      path,
      decoder: (p) async => DecodedRgba(rgba: rgba, width: 600, height: 400),
      longEdge: 480,
    );

    expect(jpeg, isNotNull);
    final out = img.decodeJpg(jpeg!)!;
    expect(out.width, 480);
    expect(out.height, 320);
    // Orientation must be read from the exported bytes via an INDEPENDENT
    // oracle (pkg:exif), NOT `out.exif.imageIfd['Orientation']`: `img.decodeJpg`
    // unconditionally clears the Orientation tag on every decode because it
    // bakes orientation into pixel layout (documented in the P-14 carry-over
    // test above), so the tag can never be observed through the decoded image.
    final outputTags = await pkg_exif.readExifFromBytes(jpeg);
    expect(outputTags['Image Orientation']?.values.firstAsInt(), 1,
        reason: 'pixels are already rotated; the tag must not double-apply');
  });

  group('round 2: settable export longEdge (docs/logs/2026-08-30 spec)', () {
    Future<String> tiffFixture(String name) async {
      final tmp = makeTempDirSync('halcyon_size_export');
      final path = '${tmp.path}${Platform.pathSeparator}$name.tif';
      File(path)
          .writeAsBytesSync(img.encodeTiff(img.Image(width: 60, height: 40)));
      return path;
    }

    Future<Uint8List> rgbaFixture(int width, int height) async {
      final rgba = Uint8List(width * height * 4);
      for (var i = 3; i < rgba.length; i += 4) {
        rgba[i] = 255; // opaque
      }
      return rgba;
    }

    test('TC-474 the Original sentinel (0) skips resizing entirely: a '
        'source larger than every named stop reaches the encoder unresized',
        () async {
      final path = await tiffFixture('scanOriginal');
      // 2200x1320: long edge exceeds every named stop below Original. A fake
      // encoder reports the size it was handed, avoiding a JPEG encode.
      final rgba = await rgbaFixture(2200, 1320);
      final handed = <(int, int)>[];

      final bytes = await PhotoExportService.exportBytesFor(
        path,
        decoder: (p) async =>
            DecodedRgba(rgba: rgba, width: 2200, height: 1320),
        longEdge: kOriginalExportLongEdge,
        filetype: ExportFiletype.webpLossless,
        stillEncode: (rgba, {required format, required width, required height,
            required quality, required lossless, exif}) async {
          handed.add((width, height));
          return Uint8List.fromList([1, 2, 3, 4]);
        },
      );

      expect(bytes, isNotNull);
      expect(handed, [(2200, 1320)]);
    });
  });

  group('codec expansion: all six export filetypes', () {
    late List<({CeyxImageFormat format, int quality, bool lossless, bool hasExif})>
        calls;

    Future<Uint8List> fakeEncode(
      Uint8List rgba, {
      required CeyxImageFormat format,
      required int width,
      required int height,
      required int quality,
      required bool lossless,
      Uint8List? exif,
    }) async {
      calls.add((
        format: format,
        quality: quality,
        lossless: lossless,
        hasExif: exif != null && exif.isNotEmpty,
      ));
      return Uint8List.fromList([1, 2, 3, 4]);
    }

    Future<String> tiffFixture(String name) async {
      final tmp = makeTempDirSync('halcyon_codec_export');
      final path = '${tmp.path}${Platform.pathSeparator}$name.tif';
      File(path)
          .writeAsBytesSync(img.encodeTiff(img.Image(width: 60, height: 40)));
      return path;
    }

    setUp(() => calls = []);

    test('every non-JPEG format is handed an EXIF block', () async {
      final path = await tiffFixture('exifAllFormats');
      final rgba = Uint8List(64 * 64 * 4);
      for (var i = 3; i < rgba.length; i += 4) {
        rgba[i] = 255;
      }
      for (final ft in [
        ExportFiletype.webpLossy,
        ExportFiletype.webpLossless,
        ExportFiletype.heif,
        ExportFiletype.avif,
        ExportFiletype.jxl,
      ]) {
        calls = [];
        await PhotoExportService.exportBytesFor(
          path,
          decoder: (p) async => DecodedRgba(rgba: rgba, width: 64, height: 64),
          filetype: ft,
          stillEncode: fakeEncode,
        );
        expect(calls.single.hasExif, isTrue,
            reason: '${ft.name} exported without EXIF');
      }
    });

  });
}

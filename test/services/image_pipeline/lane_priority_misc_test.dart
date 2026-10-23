import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/bitmap_container_probe.dart';
// `prefetch_scheduler.dart` re-exports `SourceCost`, which is the only thing
// from `photo_source.dart` this file names.

import '../../support/synthetic_dng.dart';
import '../../support/temp_dirs.dart';

void main() {
  group('bitmap container probe', () {
    late Directory tmp;

    setUpAll(() {
      tmp = Directory.systemTemp.createTempSync('halcyon_bitmap_probe');
    });
    tearDownAll(() => deleteTempDir(tmp));

    Future<String> write(String name, Uint8List bytes) async {
      final file = File('${tmp.path}${Platform.pathSeparator}$name');
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    }

    group('TC-330: the probe seam routes by container family', () {
      test('a .tif is read by the IFD0 walker, not the still probe', () async {
        var stillCalls = 0;
        Future<BitmapContainerExtent?> neverStill(String path) async {
          stillCalls++;
          return null;
        }

        final path = await write(
          'scan.tif',
          buildSyntheticTiffHeader(width: 800, height: 600, orientation: 6),
        );
        final extent = await probeBitmapContainer(path, stillProbe: neverStill);
        expect(extent, isNotNull);
        expect(extent!.width, 800);
        expect(extent.height, 600);
        expect(extent.orientation, 6);
        expect(
          stillCalls,
          0,
          reason: 'a TIFF must never reach the native still probe — that would '
              'load a dylib on a path that has a pure-Dart answer',
        );
      });

      test('a .heic is read by the still probe, not the IFD0 walker', () async {
        var stillCalls = 0;
        Future<BitmapContainerExtent?> fakeStill(String path) async {
          stillCalls++;
          return (width: 4032, height: 3024, orientation: 1);
        }

        // Content is irrelevant: the IFD0 walker would return null on ISO-BMFF
        // anyway, so a non-null answer can only have come from the still arm.
        final path = await write('shot.heic', Uint8List.fromList([0, 0, 0, 24]));
        final extent = await probeBitmapContainer(path, stillProbe: fakeStill);
        expect(stillCalls, 1);
        expect(extent, isNotNull);
        expect(extent!.width, 4032);
        expect(extent.height, 3024);
        expect(extent.orientation, 1);
      });

      test('a throwing still probe is swallowed into null', () async {
        Future<BitmapContainerExtent?> boom(String path) async =>
            throw StateError('dylib exploded');
        final path = await write('shot3.heic', Uint8List.fromList([0, 0, 0, 24]));
        // The loader is documented as never throwing, so the seam beneath it
        // must absorb everything.
        expect(await probeBitmapContainer(path, stillProbe: boom), isNull);
      });

      test('a throwing JXL probe becomes null, never an exception', () async {
        // The loader above this layer is documented as never throwing
        // (`stillExtentProbe`); a new arm must not break that.
        final extent = await probeBitmapContainer(
          'tmp/x.jxl',
          stillProbe: (_) async => throw StateError('boom'),
        );
        expect(extent, isNull);
      });

    });
  });

}

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/views/layout/common/photo_thumbnail.dart';
import 'package:halcyon_flutter/views/layout/main_surface.dart';
import 'package:material_ui/material_ui.dart';

PixelPayload _pixelTile() =>
    PixelPayload(rgba: Uint8List(2 * 2 * 4), width: 2, height: 2);

Future<ui.Image> _realImage() {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    Uint8List(4),
    1,
    1,
    ui.PixelFormat.rgba8888,
    done.complete,
  );
  return done.future;
}

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: child));

class _Strip {
  _Strip(this.tiles);
  final Map<String, SourcePayload?> tiles;
  final ChangeNotifier changed = ChangeNotifier();

  PhotoStripModel get model => PhotoStripModel(
    items: const <PhotoItem>[],
    selectedId: null,
    recycleMode: false,
    onSelect: (_) {},
    payloadFor: (id) => tiles[id],
    tilesChanged: changed,
    onVisibleRange: (_, _) {},
  );

  // ponytail: ChangeNotifier.notifyListeners is @protected; subclass-free
  // access is through this thin wrapper.
  void notify() => (changed as dynamic).notifyListeners();
}

void main() {
  // TC-1486: a decoded thumbnail is owned by its chip; the global ImageCache
  // (which holds decoded images for the full-resolution band) never sees it.
  testWidgets('TC-1486 decoded thumbnails never enter the global ImageCache', (
    tester,
  ) async {
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
    final png = await tester.runAsync(() async {
      final image = await _realImage();
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return EncodedPayload(data!.buffer.asUint8List());
    });
    for (final tile in <SourcePayload>[png!, _pixelTile()]) {
      // Decode in the real zone (the fake-async zone never sees the engine's
      // callbacks), then hand the finished image to the widget.
      final decoded = await tester.runAsync(() => decodeThumbnailTile(tile));
      await tester.pumpWidget(
        _host(
          ThumbnailImage(
            tile: tile,
            width: 10,
            height: 10,
            decode: (_) async => decoded!,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(RawImage), findsOneWidget, reason: tile.kind.name);
      expect(imageCache.currentSize, 0, reason: tile.kind.name);
      expect(imageCache.currentSizeBytes, 0, reason: tile.kind.name);
      expect(imageCache.liveImageCount, 0, reason: tile.kind.name);
      expect(imageCache.pendingImageCount, 0, reason: tile.kind.name);
      await tester.pumpWidget(const SizedBox());
      expect(imageCache.currentSize, 0, reason: tile.kind.name);
    }
  });

  testWidgets('a decode completing after unmount raises nothing and the image is disposed', (
    tester,
  ) async {
    final pending = Completer<ui.Image>();
    await tester.pumpWidget(
      _host(
        ThumbnailImage(
          tile: _pixelTile(),
          width: 10,
          height: 10,
          decode: (_) => pending.future,
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox());
    final image = (await tester.runAsync(_realImage))!;
    pending.complete(image);
    await tester.runAsync(() => Future<void>.value());
    expect(image.debugDisposed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('new tile object decodes again, same tile object and a width change do not', (
    tester,
  ) async {
    var decodes = 0;
    Future<ui.Image> fake(SourcePayload _) {
      decodes++;
      return Completer<ui.Image>().future;
    }

    Widget thumb(SourcePayload tile, double width) => _host(
      Builder(
        builder: (_) => PhotoThumbnailUnderTest(
          tile: tile,
          width: width,
          decode: fake,
        ),
      ),
    );

    final a = _pixelTile();
    await tester.pumpWidget(thumb(a, 100));
    expect(decodes, 1);
    await tester.pumpWidget(thumb(a, 100));
    expect(decodes, 1, reason: 'same tile object');
    await tester.pumpWidget(thumb(a, 160));
    expect(decodes, 1, reason: 'column width change');
    await tester.pumpWidget(thumb(_pixelTile(), 160));
    expect(decodes, 2, reason: 'new tile object');
  });

  testWidgets('notify with only row A changed runs only row A builder', (
    tester,
  ) async {
    final strip = _Strip({'a': _pixelTile(), 'b': _pixelTile()});
    final builds = <String, int>{'a': 0, 'b': 0};
    Widget row(String id) => StripTile(
      strip: strip.model,
      id: id,
      builder: (_, tile) {
        builds[id] = builds[id]! + 1;
        return const SizedBox();
      },
    );
    await tester.pumpWidget(_host(Column(children: [row('a'), row('b')])));
    expect(builds, {'a': 1, 'b': 1});

    strip.tiles['a'] = _pixelTile();
    strip.notify();
    await tester.pump();
    expect(builds, {'a': 2, 'b': 1});

    strip.notify();
    await tester.pump();
    expect(builds, {'a': 2, 'b': 1}, reason: 'no identity change, no rebuild');
  });
}

/// [ThumbnailImage] with the same keying [PhotoThumbnail] applies, but with
/// the decoder injected.
class PhotoThumbnailUnderTest extends StatelessWidget {
  const PhotoThumbnailUnderTest({
    super.key,
    required this.tile,
    required this.width,
    required this.decode,
  });

  final SourcePayload tile;
  final double width;
  final ThumbnailDecoder decode;

  @override
  Widget build(BuildContext context) => ThumbnailImage(
    key: ObjectKey(tile),
    tile: tile,
    width: width,
    height: 50,
    decode: decode,
  );
}

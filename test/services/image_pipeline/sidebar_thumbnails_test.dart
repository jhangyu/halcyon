import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/sidebar_thumbnails.dart';
import 'package:image/image.dart' as img;

class _FakeTimer implements Timer {
  _FakeTimer(this.duration, this._callback);

  final Duration duration;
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

/// Timers fired only by the test, selected by duration.
class _Timers {
  final List<_FakeTimer> _all = [];

  Timer create(Duration duration, void Function() callback) {
    final timer = _FakeTimer(duration, callback);
    _all.add(timer);
    return timer;
  }

  int armed(Duration duration) => _all.where((t) => t.isActive && t.duration == duration).length;

  void fire(Duration duration) {
    for (final timer in _all.where((t) => t.isActive && t.duration == duration).toList()) {
      timer.fire();
    }
    _all.removeWhere((t) => !t.isActive);
  }
}

/// [SidebarThumbnails] plus fakes: a payload cache, recorded callbacks, and a
/// shrink that is either immediate or held until the test completes it.
class _Rig {
  _Rig({int count = 200, bool realShrink = false, EncodedPayload Function(EncodedPayload)? tileOf}) {
    items = [
      for (var i = 0; i < count; i++)
        PhotoItem(id: 'p${i.toString().padLeft(4, '0')}', files: [File('/fake/p$i.dng')]),
    ];
    Future<EncodedPayload> fakeShrink(EncodedPayload payload) {
      shrinkCalls.add(payload);
      if (immediateShrink) return Future.value((tileOf ?? tileFor)(payload));
      final completer = Completer<EncodedPayload>();
      heldShrinks.add((payload, completer));
      return completer.future;
    }

    void record(String kind, String id) => events.add('$kind $id');
    thumbs = realShrink
        ? SidebarThumbnails(
            currentId: () => currentId,
            peekPayload: (id) => cache[id],
            onRangeChanged: () => rangeChanges++,
            onStill: () => stills++,
            onTileEvicted: evicted.add,
            onThumbProducing: (id) => record('producing', id),
            onThumbSettled: (id) => record('settled', id),
            onThumbTransient: (id) => record('transient', id),
            onBrokenPayload: (id, _) => record('broken', id),
            track: (_) {},
            createTimer: timers.create,
          )
        : SidebarThumbnails(
            currentId: () => currentId,
            peekPayload: (id) => cache[id],
            onRangeChanged: () => rangeChanges++,
            onStill: () => stills++,
            onTileEvicted: evicted.add,
            onThumbProducing: (id) => record('producing', id),
            onThumbSettled: (id) => record('settled', id),
            onThumbTransient: (id) => record('transient', id),
            onBrokenPayload: (id, _) => record('broken', id),
            track: (_) {},
            createTimer: timers.create,
            shrink: fakeShrink,
          );
  }

  late final List<PhotoItem> items;
  late final SidebarThumbnails thumbs;
  final _Timers timers = _Timers();
  final Map<String, SourcePayload> cache = {};
  final List<String> events = [];
  final List<String> evicted = [];
  final List<EncodedPayload> shrinkCalls = [];
  final Queue<(EncodedPayload, Completer<EncodedPayload>)> heldShrinks = Queue();
  final Map<EncodedPayload, EncodedPayload> _tiles = Map.identity();
  String? currentId;
  bool immediateShrink = false;
  int rangeChanges = 0;
  int stills = 0;

  String id(int index) => items[index].id;

  EncodedPayload tileFor(EncodedPayload payload) =>
      _tiles.putIfAbsent(payload, () => EncodedPayload(Uint8List(16)));

  void setRange(int start, int end) => thumbs.setRange(items, start, end);

  Future<void> completeOldestShrink() async {
    final (payload, completer) = heldShrinks.removeFirst();
    completer.complete(tileFor(payload));
    await pumpEventQueue();
  }
}

/// A real 8x6 JPEG tile the engine can decode.
EncodedPayload _jpegTile() =>
    EncodedPayload(Uint8List.fromList(img.encodeJpg(img.Image(width: 8, height: 6))), width: 8, height: 6);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('(a) makeThumbnail stores a tile and reports thumb settled', () async {
    final rig = _Rig()..immediateShrink = true;
    var repaints = 0;
    rig.thumbs.tilesChanged.addListener(() => repaints++);
    final full = EncodedPayload(Uint8List(32));
    await rig.thumbs.makeThumbnail(rig.id(0), full);
    expect(rig.thumbs.hasTile(rig.id(0)), isTrue);
    expect(identical(rig.thumbs.thumbnailPayloadFor(rig.id(0)), rig.tileFor(full)), isTrue);
    expect(rig.events, ['producing ${rig.id(0)}', 'settled ${rig.id(0)}']);
    expect(repaints, 1);
  });

  test('(c) a payload evicted during makeThumbnail still becomes a tile', () async {
    final rig = _Rig();
    final full = EncodedPayload(Uint8List(32));
    rig.cache[rig.id(1)] = full;
    final job = rig.thumbs.recoverThumbnail(rig.id(1), detached: () => false);
    rig.cache.remove(rig.id(1)); // payload cache eviction while the shrink runs
    await rig.completeOldestShrink();
    await job;
    expect(identical(rig.shrinkCalls.single, full), isTrue);
    expect(rig.thumbs.hasTile(rig.id(1)), isTrue);
    expect(rig.events.last, 'settled ${rig.id(1)}');
  });

  test('(f) a thumbnail past 2 s is reported transient, and its late success still writes', () async {
    final rig = _Rig();
    var jobDone = false;
    unawaited(rig.thumbs.makeThumbnail(rig.id(2), EncodedPayload(Uint8List(32))).then((_) => jobDone = true));
    await pumpEventQueue();
    expect(jobDone, isFalse);
    rig.timers.fire(kThumbnailShrinkFailFast);
    await pumpEventQueue();
    expect(jobDone, isTrue, reason: 'the queue slot is freed at the 2 s fail-fast');
    expect(rig.events, ['producing ${rig.id(2)}', 'transient ${rig.id(2)}']);
    expect(rig.thumbs.hasTile(rig.id(2)), isFalse);
    await rig.completeOldestShrink(); // late success
    expect(rig.thumbs.hasTile(rig.id(2)), isTrue);
    expect(rig.events.last, 'settled ${rig.id(2)}');
  });

  test('(g) the still callback fires only after the sidebar is still 100 ms', () async {
    final rig = _Rig();
    rig.setRange(0, 9);
    rig.setRange(1, 10); // moving again re-arms: one timer, not two
    expect(rig.stills, 0);
    expect(rig.rangeChanges, 2);
    expect(rig.timers.armed(kSidebarProductionStill), 1);
    // Making a thumbnail from a resident payload does not wait for stillness.
    rig.cache[rig.id(3)] = EncodedPayload(Uint8List(32));
    unawaited(rig.thumbs.recoverThumbnail(rig.id(3), detached: () => false));
    expect(rig.shrinkCalls, hasLength(1));
    rig.timers.fire(kSidebarProductionStill);
    expect(rig.stills, 1);
    rig.timers.fire(kSidebarProductionStill);
    expect(rig.stills, 1, reason: 'one still per range change');
  });

  test('(i) reset during makeThumbnail leaves the new folder without that tile', () async {
    final rig = _Rig();
    final job = rig.thumbs.makeThumbnail(rig.id(0), EncodedPayload(Uint8List(32)));
    rig.thumbs.reset();
    final before = List.of(rig.events);
    await rig.completeOldestShrink();
    await job;
    expect(rig.thumbs.hasTile(rig.id(0)), isFalse);
    expect(rig.events, before, reason: 'late work reports nothing into the new folder');
  });

  test('broken payload bytes are reported as broken, never as transient', () async {
    final rig = _Rig(realShrink: true);
    final garbage = EncodedPayload(Uint8List.fromList(List<int>.filled(64, 7)));
    await rig.thumbs.makeThumbnail(rig.id(4), garbage);
    expect(rig.events, ['producing ${rig.id(4)}', 'broken ${rig.id(4)}']);
    expect(rig.thumbs.hasTile(rig.id(4)), isFalse);
  });

  test('recoverThumbnail derives from the resident payload and does nothing when none is resident', () async {
    final rig = _Rig()..immediateShrink = true;
    await rig.thumbs.recoverThumbnail(rig.id(5), detached: () => false);
    expect(rig.shrinkCalls, isEmpty);
    expect(rig.events, isEmpty);

    final full = EncodedPayload(Uint8List(32));
    rig.cache[rig.id(5)] = full;
    await rig.thumbs.recoverThumbnail(rig.id(5), detached: () => true);
    expect(rig.shrinkCalls, isEmpty, reason: 'a detached job does nothing');

    await rig.thumbs.recoverThumbnail(rig.id(5), detached: () => false);
    expect(identical(rig.shrinkCalls.single, full), isTrue);
    expect(rig.thumbs.hasTile(rig.id(5)), isTrue);

    await rig.thumbs.recoverThumbnail(rig.id(5), detached: () => false);
    expect(rig.shrinkCalls, hasLength(1), reason: 'a row that has a tile is not remade');
  });

  test('TC-374 INV-25: window tiles plus a 64 MiB retention area evicted farthest from the current photo first',
      () async {
    const tileBytes = 4 * 1024 * 1024;
    const retainedTiles = kSidebarThumbnailRetentionAreaByteBudget ~/ tileBytes;
    // One shared buffer: every tile reports 4 MiB without allocating it.
    final shared = Uint8List(tileBytes);
    final rig = _Rig(tileOf: (_) => EncodedPayload(Uint8List.view(shared.buffer)))..immediateShrink = true;
    Future<void> fillWindow(int start, int end) async {
      rig.setRange(start, end);
      for (var i = start - 20; i <= end + 20; i++) {
        if (i < 0) continue;
        await rig.thumbs.makeThumbnail(rig.id(i), EncodedPayload(Uint8List(1)));
      }
    }

    rig.currentId = rig.id(5);
    await fillWindow(0, 9); // window 0..29
    rig.currentId = rig.id(65);
    await fillWindow(60, 69); // window 40..89; 0..29 left the window
    expect(rig.thumbs.retentionAreaByteCost, retainedTiles * tileBytes);
    for (var i = 40; i <= 89; i++) {
      expect(rig.thumbs.hasTile(rig.id(i)), isTrue, reason: 'window row $i never evicted');
    }
    // Farthest from photo 65 first: 0..13 evicted, the 16 nearest (14..29) kept.
    expect(rig.evicted.toSet(), {for (var i = 0; i < 14; i++) rig.id(i)});
    expect(rig.evicted, hasLength(14), reason: 'each evicted id reported once');
    final kept = {for (var i = 14; i < 30; i++) i: rig.thumbs.thumbnailPayloadFor(rig.id(i))};
    expect(kept.values, everyElement(isNotNull));

    // Scroll back: served from the area, the very same tile objects, no new shrink.
    final shrinks = rig.shrinkCalls.length;
    rig.setRange(10, 19);
    for (final MapEntry(key: i, value: tile) in kept.entries) {
      expect(identical(rig.thumbs.thumbnailPayloadFor(rig.id(i)), tile), isTrue, reason: 'row $i retained');
    }
    expect(rig.shrinkCalls.length, shrinks);

    rig.thumbs.reset();
    expect(rig.thumbs.retentionAreaByteCost, 0);
    expect(rig.thumbs.hasTile(rig.id(20)), isFalse);
  });

  test('TC-1486 decoded thumbnails never enter the global ImageCache', () async {
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
    final rig = _Rig(tileOf: (_) => _jpegTile())..immediateShrink = true;
    rig.setRange(0, 9);
    await rig.thumbs.makeThumbnail(rig.id(0), EncodedPayload(Uint8List(32)));
    await rig.thumbs.decodeRowImage(rig.id(0), detached: () => false);
    expect(rig.thumbs.rowImageReady(rig.id(0)), isTrue);
    expect(rig.thumbs.rowImageFor(rig.id(0))!.width, 8);
    expect(imageCache.currentSize, 0);
    expect(imageCache.currentSizeBytes, 0);
    expect(imageCache.liveImageCount, 0);
    expect(imageCache.pendingImageCount, 0);
    rig.thumbs.dispose();
  });

  test('a row image is disposed when its row leaves the screen', () async {
    final rig = _Rig(tileOf: (_) => _jpegTile())..immediateShrink = true;
    rig.setRange(0, 9);
    for (final i in [0, 1]) {
      await rig.thumbs.makeThumbnail(rig.id(i), EncodedPayload(Uint8List(32)));
      await rig.thumbs.decodeRowImage(rig.id(i), detached: () => false);
    }
    final row0 = rig.thumbs.rowImageFor(rig.id(0))!;
    final row1 = rig.thumbs.rowImageFor(rig.id(1))!;
    rig.setRange(1, 10); // row 0 leaves the screen (its tile stays in the window)
    expect(row0.debugDisposed, isTrue);
    expect(rig.thumbs.rowImageReady(rig.id(0)), isFalse);
    expect(rig.thumbs.hasTile(rig.id(0)), isTrue);
    expect(row1.debugDisposed, isFalse);

    // A decode that finishes after its job was detached is disposed on arrival.
    var detached = false;
    final late = rig.thumbs.decodeRowImage(rig.id(0), detached: () => detached);
    expect(rig.thumbs.rowImageReady(rig.id(0)), isFalse);
    detached = true;
    await late;
    expect(rig.thumbs.rowImageReady(rig.id(0)), isFalse);

    rig.thumbs.forget([rig.id(1)]);
    expect(row1.debugDisposed, isTrue);
    expect(rig.thumbs.hasTile(rig.id(1)), isFalse);
  });
}

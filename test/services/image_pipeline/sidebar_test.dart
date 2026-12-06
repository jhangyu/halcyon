import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/decode_lane.dart';
import 'package:halcyon_flutter/services/image_pipeline/lane_priority.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/sidebar_thumbnail_controller.dart';

/// A lane the test drains by hand: records every enqueue, runs nothing until
/// [runAll].
class _FakeLane implements DecodeLane {
  final Map<LaneKey, ({int priority, Future<void> Function() body})> pending = {};
  final List<LaneKey> enqueued = [];

  @override
  int? pendingPriorityOf(LaneKey key) => pending[key]?.priority;

  @override
  void enqueue(
    LaneKey key, {
    required int priority,
    required Future<void> Function() body,
    int estimatedBytes = 0,
  }) {
    enqueued.add(key);
    pending[key] = (priority: priority, body: body);
  }

  /// Runs pending bodies lowest priority first until none is left.
  Future<void> runAll() async {
    const maxBodies = 10000;
    for (var run = 0; pending.isNotEmpty; run++) {
      if (run == maxBodies) fail('lane never drained: work re-requested endlessly');
      final next = pending.entries.reduce((a, b) => a.value.priority <= b.value.priority ? a : b);
      pending.remove(next.key);
      await next.value.body();
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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

  bool isArmed(Duration duration) => _all.any((t) => t.isActive && t.duration == duration);

  void fire(Duration duration) {
    for (final timer in _all.where((t) => t.isActive && t.duration == duration).toList()) {
      timer.fire();
    }
    _all.removeWhere((t) => !t.isActive);
  }
}

/// Controller under test plus fakes: a payload cache holding at most
/// [cacheCapacity] payloads (oldest evicted first), a hand-driven shrink, a
/// hand-driven lane and producer.
class _Rig {
  _Rig({int count = 200, this.cacheCapacity = 1 << 20}) {
    items = [
      for (var i = 0; i < count; i++)
        PhotoItem(id: 'p${i.toString().padLeft(4, '0')}', files: [File('/fake/p$i.dng')]),
    ];
    controller = SidebarThumbnailController(
      peekPayload: (id) => cache[id],
      isUnreadable: unreadable.contains,
      currentId: () => currentId,
      decodeLane: lane,
      ensurePayload: (item) async {
        produced.add(item.id);
        if (producerThrows) throw StateError('fake producer failure for ${item.id}');
        land(item.id);
      },
      onDemandChanged: () => demandChanges++,
      track: (_) {},
      createTimer: timers.create,
      shrink: (payload) {
        shrinkCalls.add(payload);
        if (immediateShrink) return Future.value(tileFor(payload));
        final completer = Completer<EncodedPayload>();
        heldShrinks.add((payload, completer));
        return completer.future;
      },
    );
  }

  final int cacheCapacity;
  late final List<PhotoItem> items;
  late final SidebarThumbnailController controller;
  final _FakeLane lane = _FakeLane();
  final _Timers timers = _Timers();
  final LinkedHashMap<String, SourcePayload> cache = LinkedHashMap();
  final Set<String> unreadable = {};
  final List<String> produced = [];
  final List<SourcePayload> shrinkCalls = [];
  final Queue<(SourcePayload, Completer<EncodedPayload>)> heldShrinks = Queue();
  final Map<SourcePayload, EncodedPayload> _tiles = Map.identity();
  String? currentId;
  bool immediateShrink = false;
  bool producerThrows = false;
  int demandChanges = 0;

  String id(int index) => items[index].id;

  EncodedPayload tileFor(SourcePayload payload) =>
      _tiles.putIfAbsent(payload, () => EncodedPayload(Uint8List(16)));

  /// The pipeline put a payload: cache it (evicting the oldest past capacity)
  /// and report the landing.
  SourcePayload land(String id) {
    final payload = EncodedPayload(Uint8List(32));
    cache.remove(id);
    cache[id] = payload;
    while (cache.length > cacheCapacity) {
      cache.remove(cache.keys.first);
    }
    controller.onPayloadLanded(id, payload);
    return payload;
  }

  void setRange(int start, int end) {
    controller.setRange(items, start, end);
    controller.reconcile();
  }

  /// Completes the oldest held shrink.
  Future<void> completeOldestShrink() async {
    final (payload, completer) = heldShrinks.removeFirst();
    completer.complete(tileFor(payload));
    await pumpMicrotasks();
  }

  Future<void> completeAllShrinks() async {
    while (heldShrinks.isNotEmpty) {
      await completeOldestShrink();
    }
  }

  /// The sidebar is still: production timer fires, the lane drains, shrinks
  /// finish -- until nothing new happens.
  Future<void> settle() async {
    const maxRounds = 50;
    for (var round = 0; round < maxRounds; round++) {
      timers.fire(kSidebarProductionStill);
      final before = lane.pending.length + heldShrinks.length;
      await lane.runAll();
      await completeAllShrinks();
      if (before == 0 && lane.pending.isEmpty && heldShrinks.isEmpty) return;
    }
    fail('sidebar did not settle within $maxRounds rounds');
  }

  List<int> missingTiles(int start, int end) => [
    for (var i = start; i <= end; i++)
      if (controller.thumbnailPayloadFor(id(i)) == null) i,
  ];
}

Future<void> pumpMicrotasks() => Future<void>.value();

void main() {
  test('(a) a landing with no further range report produces a tile', () async {
    final rig = _Rig();
    rig.setRange(0, 9);
    rig.land(rig.id(3));
    await rig.completeAllShrinks();
    expect(rig.controller.thumbnailPayloadFor(rig.id(3)), isNotNull);
  });

  test('(b) cascade regression: 300 browse steps with slow shrinks, then idle, every visible row has a tile',
      () async {
    final rig = _Rig(count: 600, cacheCapacity: 4);
    const span = 10;
    const stepsPerShrink = 3;
    late int start;
    for (var step = 1; step <= 300; step++) {
      rig.currentId = rig.id(step);
      start = step - 4 < 0 ? 0 : step - 4;
      rig.setRange(start, start + span - 1);
      // Navigation lands the current photo and its neighbour, then reconciles.
      rig.land(rig.id(step));
      rig.land(rig.id(step + 1));
      rig.controller.reconcile();
      // The sidebar was still 100 ms before the next key press: production
      // runs and lands rows, each landing starting a shrink.
      rig.timers.fire(kSidebarProductionStill);
      await rig.lane.runAll();
      // Shrinks finish slower than the user browses.
      if (step % stepsPerShrink == 0 && rig.heldShrinks.isNotEmpty) {
        await rig.completeOldestShrink();
      }
    }
    expect(rig.heldShrinks, isNotEmpty, reason: 'non-vacuity: shrinks lagged behind browsing');
    await rig.settle();
    expect(rig.missingTiles(start, start + span - 1), isEmpty);
  });

  test('(c) payload evicted right after landing still becomes a tile', () async {
    final rig = _Rig();
    rig.setRange(0, 9);
    // The cache already evicted the payload when the landing is reported.
    rig.controller.onPayloadLanded(rig.id(2), EncodedPayload(Uint8List(32)));
    expect(rig.cache, isEmpty);
    await rig.completeAllShrinks();
    expect(rig.controller.thumbnailPayloadFor(rig.id(2)), isNotNull);
  });

  test('(d) a throwing producer latches nothing, the next reconcile requests again', () async {
    final rig = _Rig()..producerThrows = true;
    rig.setRange(0, 0);
    rig.timers.fire(kSidebarProductionStill);
    final key = (LaneTaskKind.payload, rig.id(0));
    expect(rig.lane.pending.containsKey(key), isTrue);
    await rig.lane.runAll();
    expect(rig.produced, contains(rig.id(0)));
    expect(rig.lane.pending.containsKey(key), isFalse);
    expect(rig.controller.payloadDemand, contains(rig.id(0)));
    rig.controller.reconcile();
    expect(rig.lane.pending.containsKey(key), isTrue);
  });

  test('(e) an unreadable row is never requested', () async {
    final rig = _Rig();
    rig.unreadable.add(rig.id(1));
    rig.setRange(0, 3);
    rig.timers.fire(kSidebarProductionStill);
    rig.controller.reconcile();
    expect(rig.lane.enqueued.map((k) => k.$2), isNot(contains(rig.id(1))));
    expect(rig.lane.enqueued, isNotEmpty, reason: 'non-vacuity: other rows were requested');
    expect(rig.controller.payloadDemand, isNot(contains(rig.id(1))));
  });

  test('(f) a shrink past 2 s is retried by the next reconcile, and its late success still writes', () async {
    final rig = _Rig();
    rig.setRange(0, 0);
    rig.land(rig.id(0));
    expect(rig.shrinkCalls, hasLength(1));
    rig.controller.reconcile();
    expect(rig.shrinkCalls, hasLength(1), reason: 'in-flight entry prevents a duplicate');
    rig.timers.fire(kThumbnailShrinkFailFast);
    rig.controller.reconcile();
    expect(rig.shrinkCalls, hasLength(2), reason: 'timed-out entry removed, new shrink started');
    await rig.completeOldestShrink();
    expect(rig.controller.thumbnailPayloadFor(rig.id(0)), isNotNull);
  });

  test('(g) no production request until the sidebar is still 100 ms; resident shrink starts before', () async {
    final rig = _Rig();
    rig.cache[rig.id(5)] = EncodedPayload(Uint8List(32));
    rig.setRange(0, 9);
    rig.setRange(1, 10);
    expect(rig.timers.isArmed(kSidebarProductionStill), isTrue);
    expect(rig.lane.enqueued, isEmpty);
    expect(rig.shrinkCalls, hasLength(1), reason: 'resident payload shrinks at once');
    rig.timers.fire(kSidebarProductionStill);
    expect(rig.lane.enqueued, isNotEmpty);
    expect(rig.lane.enqueued.map((k) => k.$2), isNot(contains(rig.id(5))));
  });

  test('(h) a pending navigation-priority entry is never re-ranked', () async {
    final rig = _Rig();
    final key = (LaneTaskKind.payload, rig.id(4));
    final navigationPriority = laneBaseFor(LaneGroup.sidebarVisible) - 1;
    rig.lane.enqueue(key, priority: navigationPriority, body: () async {});
    rig.lane.enqueued.clear();
    rig.setRange(0, 9);
    rig.timers.fire(kSidebarProductionStill);
    rig.controller.reconcile();
    expect(rig.lane.pendingPriorityOf(key), navigationPriority);
    expect(rig.lane.enqueued, isNot(contains(key)));
    expect(rig.lane.enqueued, isNotEmpty, reason: 'non-vacuity: other rows were requested');
  });

  test('(i) reset during a shrink leaves the new folder without that tile', () async {
    final rig = _Rig();
    rig.setRange(0, 9);
    rig.land(rig.id(0));
    rig.controller.reset();
    await rig.completeAllShrinks();
    expect(rig.controller.thumbnailPayloadFor(rig.id(0)), isNull);
  });

  test('a row that has a tile is never shrunk again by any trigger', () async {
    final rig = _Rig()..immediateShrink = true;
    rig.setRange(0, 9);
    rig.land(rig.id(0));
    await pumpMicrotasks();
    expect(rig.controller.thumbnailPayloadFor(rig.id(0)), isNotNull);
    final calls = rig.shrinkCalls.length;
    rig.setRange(0, 9); // range report
    rig.setRange(1, 10);
    rig.controller.reconcile(); // navigation
    rig.timers.fire(kSidebarProductionStill);
    rig.land(rig.id(0)); // landing
    await pumpMicrotasks();
    expect(rig.shrinkCalls.length, calls);
    expect(rig.controller.payloadDemand, isNot(contains(rig.id(0))));
  });

  test('TC-374 INV-25: window tiles plus a 64 MiB retention area evicted farthest from the current photo first',
      () async {
    const tileBytes = 4 * 1024 * 1024;
    const retainedTiles = kSidebarThumbnailRetentionAreaByteBudget ~/ tileBytes;
    // One shared buffer: every tile reports 4 MiB without allocating it.
    final shared = Uint8List(tileBytes);
    final rig = _Rig();
    final controller = SidebarThumbnailController(
      peekPayload: (_) => null,
      isUnreadable: (_) => false,
      currentId: () => rig.currentId,
      decodeLane: rig.lane,
      ensurePayload: (_) async {},
      onDemandChanged: () {},
      track: (_) {},
      createTimer: rig.timers.create,
      shrink: (_) async => EncodedPayload(Uint8List.view(shared.buffer)),
    );
    Future<void> fillWindow(int start, int end) async {
      controller.setRange(rig.items, start, end);
      for (var i = start - 20; i <= end + 20; i++) {
        if (i < 0) continue;
        controller.onPayloadLanded(rig.id(i), EncodedPayload(Uint8List(1)));
      }
      await pumpMicrotasks();
    }

    rig.currentId = rig.id(5);
    await fillWindow(0, 9); // window 0..29
    rig.currentId = rig.id(65);
    await fillWindow(60, 69); // window 40..89; 0..29 left the window
    expect(controller.retentionAreaByteCost, retainedTiles * tileBytes);
    for (var i = 40; i <= 89; i++) {
      expect(controller.thumbnailPayloadFor(rig.id(i)), isNotNull, reason: 'window row $i never evicted');
    }
    // Farthest from photo 65 first: 0..13 evicted, the 16 nearest (14..29) kept.
    for (var i = 0; i < 14; i++) {
      expect(controller.thumbnailPayloadFor(rig.id(i)), isNull, reason: 'row $i is farthest');
    }
    final kept = {for (var i = 14; i < 30; i++) i: controller.thumbnailPayloadFor(rig.id(i))};
    expect(kept.values, everyElement(isNotNull));

    // Scroll back: served from the area, the very same tile objects, no new shrink.
    controller.setRange(rig.items, 10, 19);
    controller.reconcile();
    for (final MapEntry(key: i, value: tile) in kept.entries) {
      expect(identical(controller.thumbnailPayloadFor(rig.id(i)), tile), isTrue, reason: 'row $i retained');
    }
    expect(controller.payloadDemand.intersection({for (var i = 14; i < 30; i++) rig.id(i)}), isEmpty,
        reason: 'retained tiles keep no payload demand');

    controller.reset();
    expect(controller.retentionAreaByteCost, 0);
    expect(controller.thumbnailPayloadFor(rig.id(20)), isNull);
  });
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/retention_policy.dart';
import 'package:halcyon_flutter/services/image_pipeline/sidebar_thumbnails.dart';
import 'package:halcyon_flutter/services/image_pipeline/thumbnail_derivation.dart';
import 'package:halcyon_flutter/services/image_pipeline/lane_priority.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_queue.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_states.dart';
import 'package:halcyon_flutter/services/image_pipeline/queue_router.dart';

import '../../support/event_loop.dart' show immediateFrameCallback;
import '../../support/fake_display_surface.dart';
import '../../support/preload_fixtures.dart';
import '../../support/rgba_fixtures.dart';

/// Real [PhotoQueue]s with fake jobs: every start is recorded and held by a
/// completer until the test finishes it. A queue starts only while its gate
/// is open, so waiting entries and ranks can be inspected.
class _Harness {
  _Harness() {
    states = PhotoStates(
      fullPresent: full.contains,
      thumbPresent: thumb.contains,
      displayReady: fullReady.contains,
    );
    PhotoQueue make(int n) => PhotoQueue(
      name: 'queue $n',
      width: 4,
      job: (ticket) {
        starts[n]!.add(ticket.id);
        final c = Completer<void>();
        held[(n, ticket.id)] = c;
        tickets[(n, ticket.id)] = ticket;
        return c.future;
      },
      onJobError: (id, error, stack) =>
          fail('queue $n job for $id threw $error'),
      mayStart: () => open.contains(n),
      onSettled: n <= 2 ? () => router.originalSettled() : null,
    );
    queues = {for (var n = 1; n <= 5; n++) n: make(n)};
    router = QueueRouter(
      states: states,
      mainOriginal: queues[1]!,
      otherOriginal: queues[2]!,
      fullDisplay: queues[3]!,
      thumbDisplay: queues[4]!,
      thumbRecovery: queues[5]!,
      dropFullPayload: full.remove,
      fullImageReady: fullReady.contains,
      rowImageReady: rowReady.contains,
      retainFullImages: retained.add,
    );
  }

  final full = <String>{};
  final thumb = <String>{};
  final fullReady = <String>{};
  final rowReady = <String>{};
  final retained = <Set<String>>[];
  final open = <int>{};
  final starts = {for (var n = 1; n <= 5; n++) n: <String>[]};
  final held = <(int, String), Completer<void>>{};
  final tickets = <(int, String), QueueTicket>{};
  late final PhotoStates states;
  late final Map<int, PhotoQueue> queues;
  late final QueueRouter router;

  PhotoQueue q(int n) => queues[n]!;

  bool holds(int n, String id) => q(n).isWaiting(id) || q(n).isRunning(id);

  /// Queue numbers that hold [id] (waiting or running).
  Set<int> where(String id) => {
    for (var n = 1; n <= 5; n++)
      if (holds(n, id)) n,
  };

  void demand(Demand d) => router.handle(DemandChanged(d));

  Future<void> start(int n) async {
    open.add(n);
    q(n).pump();
    await pumpEventQueue();
    open.remove(n);
  }

  /// Lets the running job of [id] in queue [n] end; [land] runs inside the
  /// job, as a real job's landing does.
  Future<void> finish(int n, String id, {void Function()? land}) async {
    land?.call();
    held.remove((n, id))!.complete();
    await pumpEventQueue();
  }
}

Demand _nav(
  String main,
  Map<String, int> others, {
  Map<String, int> sidebarRank = const {},
  Set<String> onScreen = const {},
  bool still = false,
}) => Demand(
  mainId: main,
  navDistance: {main: 0, ...others},
  sidebarRank: sidebarRank,
  sidebarOnScreen: onScreen,
  sidebarStill: still,
);

void main() {
  test('a photo with a full-size payload gets no queue 1 or 2 entry', () async {
    final h = _Harness()..full.addAll({'a', 'b', 'c'});
    h.demand(_nav('a', {'b': 1, 'c': 4}));
    await pumpEventQueue();
    for (final id in ['a', 'b', 'c']) {
      expect(h.holds(1, id) || h.holds(2, id), isFalse, reason: id);
    }
    expect(h.q(3).rankOf('a'), 0);
    expect(h.q(3).rankOf('b'), laneRankForDistance(1));
    expect(h.holds(3, 'c'), isFalse, reason: 'outside band -1..+2');
    expect(h.retained.last, {'a', 'b'});
  });

  test('main without payload goes to queue 1, a window photo to queue 2', () {
    final h = _Harness();
    h.demand(_nav('a', {'b': 1, 'c': -3}));
    expect(h.q(1).rankOf('a'), 0);
    expect(h.where('a'), {1});
    expect(h.q(2).rankOf('b'), navigationPriorityFor(1));
    expect(h.q(2).rankOf('c'), navigationPriorityFor(-3));
    expect(h.q(2).debugWaitingIds, ['b', 'c']);
  });

  test('a waiting queue-2 photo that becomes main moves to queue 1', () {
    final h = _Harness();
    h.demand(_nav('a', {'b': 1}));
    expect(h.where('b'), {2});
    h.demand(_nav('b', {'a': -1}));
    expect(h.where('b'), {1});
    expect(h.where('a'), {2});
  });

  test('a running queue-2 photo that becomes main stays, then gets queue 3 at '
      'rank 0', () async {
    final h = _Harness();
    h.demand(_nav('a', {'b': 1}));
    await h.start(2);
    expect(h.q(2).isRunning('b'), isTrue);
    h.demand(_nav('b', {'a': -1}));
    expect(h.where('b'), {2}, reason: 'running entry stays; no queue-1 entry');
    await h.finish(
      2,
      'b',
      land: () {
        h.full.add('b');
        h.router.route(['b']);
      },
    );
    expect(h.where('b'), {3});
    expect(h.q(3).rankOf('b'), 0);
    expect(h.starts[1], isEmpty);
  });

  test('queues 1 and 2 never hold one photo twice', () async {
    final h = _Harness();
    final ids = ['a', 'b', 'c', 'd'];
    void check(String step) {
      for (final id in ids) {
        expect(h.holds(1, id) && h.holds(2, id), isFalse, reason: '$id $step');
      }
    }

    final steps = <(String, Future<void> Function())>[
      ('a main', () async => h.demand(_nav('a', {'b': 1, 'c': 2}))),
      ('queue 1 runs a', () => h.start(1)),
      (
        'b main while a runs',
        () async => h.demand(_nav('b', {'a': -1, 'c': 1})),
      ),
      ('band settled', () async => h.router.handle(const BandSettled())),
      ('a main again while running', () async => h.demand(_nav('a', {'b': 1}))),
      ('c main', () async => h.demand(_nav('c', {'a': -2, 'b': -1}))),
      ('queue 2 runs', () => h.start(2)),
      (
        'a main while in queue 2',
        () async => h.demand(_nav('a', {'b': 1, 'c': 2})),
      ),
      (
        'queue-1 a skips memory step',
        () => h.finish(
          1,
          'a',
          land: () {
            h.states.markSettled('a', full: true);
            h.router.route(['a']);
          },
        ),
      ),
      ('d main', () async => h.demand(_nav('d', {'a': 1, 'b': 2, 'c': 3}))),
      (
        'b lands transient',
        () => h.finish(
          2,
          'b',
          land: () {
            h.states.markTransient('b', full: true, thumb: true);
            h.router.route(['b']);
          },
        ),
      ),
      (
        'eviction of c',
        () async => h.router.handle(const PayloadEvicted('c', full: true)),
      ),
      ('broken payload of d', () async => h.router.reportBrokenPayload('d')),
      ('queue 1 runs d', () => h.start(1)),
      ('band settled again', () async => h.router.handle(const BandSettled())),
    ];
    for (final (name, run) in steps) {
      await run();
      check(name);
    }
  });

  test('a queue-1 job that ends without a payload after the main changed is '
      'routed to queue 2 when its run ends', () async {
    final h = _Harness();
    h.demand(_nav('a', {'b': 1}));
    await h.start(1);
    h.demand(_nav('b', {'a': -1}));
    expect(h.where('a'), {1});
    await h.finish(
      1,
      'a',
      land: () {
        h.states.markSettled('a', full: true);
        h.router.route(['a']);
      },
    );
    expect(h.where('a'), {2});
    expect(h.q(2).rankOf('a'), navigationPriorityFor(-1));
  });

  test('a queue-1 photo that loses main mid-job ends with exactly one queue-2 '
      'entry, whether originalSettled or an early close-then-route runs '
      'first, or both', () async {
    // Path 1: the job ends without an early close; only originalSettled()
    // (onSettled) routes it. A second originalSettled() adds nothing.
    final h = _Harness();
    h.demand(_nav('a', {'b': 1}));
    await h.start(1);
    h.demand(_nav('b', {'a': -1}));
    await h.finish(1, 'a');
    expect(h.where('a'), {2});
    final waiting = h.q(2).waitingCount;
    h.router.originalSettled();
    h.router.route(['a']);
    expect(h.q(2).waitingCount, waiting);

    // Path 2: the job closes its own ticket and calls route(id) from inside
    // the job; then the job ends and onSettled runs originalSettled().
    final g = _Harness();
    g.demand(_nav('a', {'b': 1}));
    await g.start(1);
    g.demand(_nav('b', {'a': -1}));
    await g.finish(
      1,
      'a',
      land: () {
        g.tickets[(1, 'a')]!.close();
        g.router.route(['a']);
        expect(g.where('a'), {2}, reason: 'routed at once after the close');
        expect(g.q(2).waitingCount, 1);
      },
    );
    expect(g.where('a'), {2});
    expect(g.q(2).waitingCount, 1, reason: 'originalSettled added nothing');
    g.router.originalSettled();
    expect(g.q(2).waitingCount, 1);
  });

  test('thumbnail present, full-size evicted, main: queue 1 and queue 4 at '
      'once', () {
    final h = _Harness()..thumb.add('a');
    h.demand(_nav('a', {}, sidebarRank: {'a': 3000}, onScreen: {'a'}));
    expect(h.where('a'), {1, 4});
    expect(h.q(4).rankOf('a'), 3000);
  });

  test('thumbnail present, full-size evicted, window photo: queue 2 and queue '
      '4 at once', () {
    final h = _Harness()..thumb.add('b');
    h.demand(_nav('a', {'b': 1}, sidebarRank: {'b': 3001}, onScreen: {'b'}));
    expect(h.where('b'), {2, 4});
    expect(h.q(2).rankOf('b'), navigationPriorityFor(1));
  });

  test('full-size present, thumbnail missing: queue 5 without the 100 ms '
      'hold, never while the thumbnail is producing', () {
    final h = _Harness()..full.addAll({'s', 't'});
    h.demand(_nav('a', {}, sidebarRank: {'s': 3002, 't': 3003}));
    expect(h.q(5).rankOf('s'), 3002, reason: 'not held by sidebarStill');
    expect(h.where('s'), {5});
    h.states.markProducing('s', thumb: true);
    h.router.route(['s']);
    expect(h.holds(5, 's'), isFalse);
    h.states.markProducing('t', thumb: true);
    h.demand(_nav('a', {}, sidebarRank: {'s': 3002, 't': 3004}, still: true));
    expect(h.holds(5, 't'), isFalse);
  });

  test('a sidebar-only row is requested only after the sidebar is still, and '
      'never demotes a navigation rank', () {
    final h = _Harness();
    final ranks = {'b': 3000, 'r': 3001};
    h.demand(_nav('a', {'b': 1}, sidebarRank: ranks));
    expect(h.holds(2, 'r'), isFalse);
    expect(h.q(2).rankOf('b'), navigationPriorityFor(1));
    h.demand(_nav('a', {'b': 1}, sidebarRank: ranks, still: true));
    expect(h.q(2).rankOf('r'), 3001);
    expect(h.q(2).rankOf('b'), navigationPriorityFor(1));
    h.demand(
      _nav('a', {'b': 1}, sidebarRank: {'b': 3005, 'r': 3001}, still: true),
    );
    expect(h.q(2).rankOf('b'), navigationPriorityFor(1));
  });

  test('unreadable photos get no entry; a transient failure is not retried '
      'when the clock advances, and is retried on the next trigger', () async {
    final h = _Harness();
    h.states.markUnreadable('u');
    h.demand(
      _nav(
        'u',
        {'b': 1},
        sidebarRank: {'u': 3000},
        onScreen: {'u'},
        still: true,
      ),
    );
    expect(h.where('u'), isEmpty);
    expect(h.states.full('u'), PayloadAxis.failedPermanent);

    await h.start(2);
    await h.finish(
      2,
      'b',
      land: () {
        h.states.markTransient('b', full: true, thumb: true);
        h.router.route(['b']);
      },
    );
    await pumpEventQueue();
    expect(h.where('b'), isEmpty, reason: 'landing does not retry');
    h.router.handle(const BandSettled());
    expect(h.where('b'), {2});
    expect(h.states.full('b'), PayloadAxis.none);
    expect(h.where('u'), isEmpty, reason: 'permanent survives the trigger');
  });

  test('a broken payload is remade once with the full decoder, then marked '
      'unreadable', () {
    final h = _Harness()..full.add('a');
    h.demand(_nav('a', {}));
    expect(h.where('a'), {3});
    h.router.reportBrokenPayload('a');
    expect(h.full.contains('a'), isFalse, reason: 'broken payload dropped');
    expect(h.where('a'), {1});
    expect(h.states.remakeWithFullDecoder('a'), isTrue);

    // The remake stores a payload that again does not decode.
    h.full.add('a');
    h.states.markSettled('a', full: true);
    expect(h.states.remakeWithFullDecoder('a'), isFalse);
    h.router.route(['a']);
    h.router.reportBrokenPayload('a');
    expect(h.states.full('a'), PayloadAxis.failedPermanent);
    expect(h.where('a'), isEmpty);
  });

  test('folder switch clears all five queues and states; file removal clears '
      'only the given photos', () {
    final h = _Harness()
      ..full.addAll({'p', 'q'})
      ..thumb.addAll({'m', 'q'});
    h.states.markTransient('x', full: true);
    final d = _nav(
      'm',
      {'p': 1, 'n': 2},
      sidebarRank: {'m': 3000, 'p': 3001, 'q': 3002},
      onScreen: {'m', 'q'},
    );
    h.demand(d);
    expect(h.where('m'), {1, 4});
    expect(h.where('n'), {2});
    expect(h.where('p'), {3, 5});

    h.router.handle(const FilesRemoved({'m', 'p'}));
    expect(h.where('m'), isEmpty);
    expect(h.where('p'), isEmpty);
    expect(h.where('n'), {2});
    expect(h.where('q'), {4});
    h.router.handle(const BandSettled());
    expect(h.where('p'), isEmpty, reason: 'removed ids left the demand');

    h.router.handle(const FolderSwitched());
    for (var n = 1; n <= 5; n++) {
      expect(h.q(n).waitingCount, 0, reason: 'queue $n');
    }
    expect(h.states.full('x'), PayloadAxis.none);
    expect(h.router.demand.mainId, isNull);
  });

  test('a row that has a tile and a row image is never requested again by '
      'any trigger', () {
    final h = _Harness()
      ..full.add('r')
      ..thumb.add('r')
      ..rowReady.add('r');
    Demand at(int rank, {bool still = false}) =>
        _nav('a', {}, sidebarRank: {'r': rank}, onScreen: {'r'}, still: still);
    final triggers = <void Function()>[
      () => h.demand(at(3000)),
      () => h.demand(at(3001)),
      () => h.demand(at(3001, still: true)),
      () => h.router.handle(const BandSettled()),
      () => h.router.handle(const PayloadEvicted('r', full: false)),
      () => h.router.route(['r']),
    ];
    for (final t in triggers) {
      t();
      expect(h.holds(4, 'r'), isFalse);
      expect(h.holds(5, 'r'), isFalse);
      expect(h.holds(2, 'r'), isFalse);
    }
  });

  _controllerLevel();
}

// ---------------------------------------------------------------------------
// Controller level: the real ImagePreloadController with fake decoders.
// ---------------------------------------------------------------------------

/// A clock the test drives, firing timers by duration: the 100 ms sidebar
/// still and the 250 ms band settle are fired at will, the 2 s thumbnail
/// fail-fast never.
class _Clock {
  final List<(Duration, _ClockTimer)> _timers = [];

  Timer create(Duration duration, void Function() callback) {
    final timer = _ClockTimer(callback);
    _timers.add((duration, timer));
    return timer;
  }

  void fire(Duration duration) {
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

class _ClockTimer implements Timer {
  _ClockTimer(this._callback);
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

class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// Bytes that are no image at all.
final Uint8List _corrupt = Uint8List.fromList([1, 2, 3, 4]);

bool _isCorrupt(Uint8List bytes) =>
    bytes.length == _corrupt.length && listEquals(bytes, _corrupt);

/// The controller with counting fakes. An "original decode" is a decoder call,
/// a GPU surface decode, or a loader answer that carried file bytes.
class _Rig {
  _Rig({
    required this.items,
    this.loader,
    this.encodeCorrupt = false,
    this.holdShrinks = false,
    RetentionPolicy retention = const RetentionPolicy(
      before: 1,
      after: 1,
      payloadByteBudget: 1 << 30,
    ),
    int width = 2,
  }) {
    FakeDisplaySurface.decodedPaths.clear();
    controller = ImagePreloadController(
      createDisplaySurface: fakeDisplaySurfaceFactory,
      imageLoader: (path, {required purpose, targetLongEdge}) async {
        final answer = await (loader ?? _jpegLoader)(path);
        if (answer is NativeImageBytes) _count(path);
        return answer;
      },
      dngDecoder: (path) async {
        _count(path);
        decoderCalls[path] = (decoderCalls[path] ?? 0) + 1;
        called.fire();
        await decoderGate?.future;
        return opaqueRgba(4, 3);
      },
      payloadEncoder: (rgba, {required width, required height, required quality}) async =>
          encodeCorrupt ? Uint8List.fromList(_corrupt) : Uint8List.fromList(tinyJpegBytes),
      pointerPayloadEncoder: null,
      pointerYuv420PayloadEncoder: null,
      scheduleFrameCallback: immediateFrameCallback,
      createTimer: clock.create,
      decodeLaneWidth: width,
      inflightByteBudget: 1 << 40,
      retention: retention,
      thumbnailShrink: _shrink,
    );
    addTearDown(controller.dispose);
    addTearDown(called.dispose);
  }

  final List<PhotoItem> items;
  final Future<NativeImageResult> Function(String path)? loader;
  bool encodeCorrupt;
  final bool holdShrinks;
  final _Clock clock = _Clock();
  final _Signal called = _Signal();
  late final ImagePreloadController controller;
  final Map<String, int> decodes = {};
  final Map<String, int> decoderCalls = {};
  final List<Completer<void>> heldShrinks = [];

  /// Holds every decoder call while set.
  Completer<void>? decoderGate;

  static Future<NativeImageResult> _jpegLoader(String path) async =>
      path.endsWith('.jpg')
      ? NativeImageBytes(Uint8List.fromList(tinyJpegBytes))
      : const NativeImageNeedsRawDecode(exifOrientation: 1);

  void _count(String path) {
    final id = path.split('/').last.split('.').first;
    decodes[id] = (decodes[id] ?? 0) + 1;
  }

  int get totalDecodes =>
      decodes.values.fold(0, (a, b) => a + b) +
      FakeDisplaySurface.decodedPaths.length;

  void resetCounts() {
    decodes.clear();
    decoderCalls.clear();
    FakeDisplaySurface.decodedPaths.clear();
  }

  Future<EncodedPayload> _shrink(EncodedPayload full) async {
    if (_isCorrupt(full.bytes)) throw PayloadDecodeError('corrupt payload');
    if (holdShrinks) {
      final gate = Completer<void>();
      heldShrinks.add(gate);
      called.fire();
      await gate.future;
    }
    return EncodedPayload(Uint8List.fromList(tinyJpegBytes));
  }

  String id(int i) => items[i].id;

  Future<void> select(int i) =>
      controller.preloadImages(items: items, selectedItemId: id(i));

  Future<void> show(int start, int end) =>
      controller.preloadThumbnails(items: items, startIdx: start, endIdx: end);

  bool hasTile(String id) =>
      controller.stateFor(id).value.thumb == PayloadAxis.present;

  /// Runs to idle, firing the sidebar still and releasing held shrinks.
  Future<void> settle() async {
    final wake = Listenable.merge([controller.progress, called]);
    while (true) {
      await waitForState(wake, () {
        clock.fire(kSidebarProductionStill);
        return heldShrinks.isNotEmpty || controller.isIdle;
      }, reason: 'a held shrink or an idle pipeline');
      if (heldShrinks.isEmpty) return;
      heldShrinks.removeAt(0).complete();
    }
  }
}

List<PhotoItem> _items(int count, String extension) => [
  for (var i = 0; i < count; i++)
    PhotoItem(
      id: 'q${i.toString().padLeft(3, '0')}',
      files: [File('/routing/q${i.toString().padLeft(3, '0')}.$extension')],
    ),
];

void _controllerLevel() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(clearImageCacheSetUp);

  group('decoder call counts (contract acceptance 5)', () {
    test('full-size payload present → original decoder count 0', () async {
      // Every photo stays in the retention window for the whole test.
      final rig = _Rig(
        items: _items(3, 'dng'),
        retention: const RetentionPolicy(before: 2, after: 2, payloadByteBudget: 1 << 30),
      );
      await rig.select(1);
      await rig.settle();
      expect(rig.totalDecodes, greaterThan(0), reason: 'non-vacuity');
      for (var i = 0; i < 3; i++) {
        expect(rig.controller.payloadFor(rig.id(i)), isNotNull);
      }
      rig.resetCounts();
      await rig.select(0);
      await rig.settle();
      await rig.select(2);
      await rig.settle();
      expect(rig.totalDecodes, 0);
    });

    test('main RAW without payload → surface decode then memory decode, '
        'count 2', () async {
      final rig = _Rig(
        items: _items(1, 'dng'),
        retention: const RetentionPolicy(before: 0, after: 0, payloadByteBudget: 1 << 30),
      );
      await rig.select(0);
      await rig.settle();
      expect(FakeDisplaySurface.decodedPaths, ['/routing/q000.dng']);
      expect(rig.decoderCalls, {'/routing/q000.dng': 1});
      expect(rig.totalDecodes, 2);
      expect(rig.controller.payloadFor('q000'), isNotNull);
    });

    test('main encoded-bitstream → loader count 1', () async {
      final rig = _Rig(
        items: _items(1, 'jpg'),
        retention: const RetentionPolicy(before: 0, after: 0, payloadByteBudget: 1 << 30),
      );
      await rig.select(0);
      await rig.settle();
      expect(rig.decodes, {'q000': 1});
      expect(FakeDisplaySurface.decodedPaths, isEmpty);
      expect(rig.decoderCalls, isEmpty);
      expect(rig.controller.payloadFor('q000'), isNotNull);
    });

    test('non-main without payload → count 1', () async {
      final rig = _Rig(
        items: [..._items(1, 'jpg'), ..._items(2, 'dng').skip(1)],
        retention: const RetentionPolicy(before: 0, after: 1, payloadByteBudget: 1 << 30),
      );
      await rig.select(0);
      await rig.settle();
      expect(rig.controller.payloadFor('q001'), isNotNull);
      expect(rig.decodes['q001'], 1);
      expect(FakeDisplaySurface.decodedPaths, isEmpty);
    });
  });

  test('after 300 navigation steps every visible row has a tile', () async {
    final rig = _Rig(
      items: _items(320, 'jpg'),
      holdShrinks: true,
      width: 4,
      retention: RetentionPolicy(
        before: 0,
        after: 1,
        payloadByteBudget: 4 * tinyJpegBytes.length,
      ),
    );
    const span = 10;
    late int start;
    for (var step = 1; step <= 300; step++) {
      start = step - 4 < 0 ? 0 : step - 4;
      await rig.select(step);
      await rig.show(start, start + span - 1);
      await pumpEventQueue();
      rig.clock.fire(kSidebarProductionStill);
      await pumpEventQueue();
      // Thumbnails finish slower than the user browses.
      if (step % 3 == 0 && rig.heldShrinks.isNotEmpty) {
        rig.heldShrinks.removeAt(0).complete();
      }
    }
    expect(rig.heldShrinks, isNotEmpty, reason: 'non-vacuity: shrinks lagged');
    await rig.settle();
    final missing = [
      for (var i = start; i < start + span; i++)
        if (!rig.hasTile(rig.id(i))) rig.id(i),
    ];
    expect(missing, isEmpty);
  });

  test('only rows whose decode threw lack a tile, and the next trigger fixes '
      'them', () async {
    final thrown = <String>{};
    var throwing = true;
    var calls = 0;
    final rig = _Rig(
      items: _items(41, 'jpg'),
      width: 8,
      retention: const RetentionPolicy(before: 0, after: 0, payloadByteBudget: 1 << 30),
      loader: (path) async {
        final id = path.split('/').last.split('.').first;
        if (throwing && (++calls % 5 == 0 || thrown.contains(id))) {
          thrown.add(id);
          throw StateError('fake loader failure for $id');
        }
        return NativeImageBytes(Uint8List.fromList(tinyJpegBytes));
      },
    );
    await rig.show(10, 30);
    await rig.settle();
    expect(thrown, isNotEmpty);
    final missing = {
      for (final item in rig.items)
        if (!rig.hasTile(item.id)) item.id,
    };
    expect(missing, thrown);
    for (final id in thrown) {
      expect(rig.controller.hasFailed(id), isFalse, reason: '$id is transient');
    }

    throwing = false;
    await rig.show(10, 31);
    await rig.settle();
    expect([
      for (final item in rig.items)
        if (!rig.hasTile(item.id)) item.id,
    ], isEmpty);
  });

  group('broken stored payload', () {
    test('a corrupt stored JPEG is remade once from the original, then shown '
        'as unreadable', () async {
      final rig = _Rig(
        items: _items(1, 'jpg'),
        retention: const RetentionPolicy(before: 0, after: 0, payloadByteBudget: 1 << 30),
        loader: (path) async => NativeImageBytes(Uint8List.fromList(_corrupt)),
        encodeCorrupt: true,
      );
      await rig.select(0);
      await waitForState(
        rig.controller.progress,
        () => rig.controller.hasFailed('q000'),
        reason: 'the photo to be marked unreadable',
      );
      await rig.settle();
      expect(rig.decoderCalls, {'/routing/q000.jpg': 1}, reason: 'one remake');
      expect(rig.controller.payloadFor('q000'), isNull);
    });

    test('a payload reported broken by both queue 3 and the thumbnail maker is '
        'remade once and not marked unreadable', () async {
      final rig = _Rig(
        items: _items(1, 'jpg'),
        retention: const RetentionPolicy(before: 0, after: 0, payloadByteBudget: 1 << 30),
        loader: (path) async => NativeImageBytes(Uint8List.fromList(_corrupt)),
      );
      await rig.select(0);
      await waitForState(
        rig.controller.progress,
        () => rig.decoderCalls.isNotEmpty && rig.controller.isIdle,
        reason: 'the remake to run',
      );
      await rig.settle();
      expect(rig.decoderCalls, {'/routing/q000.jpg': 1});
      expect(rig.controller.hasFailed('q000'), isFalse);
      expect(rig.controller.payloadFor('q000'), isNotNull);
      expect(rig.hasTile('q000'), isTrue);
    });

    test('a re-trigger before the remake lands does not re-report or re-show '
        'the broken payload', () async {
      final rig = _Rig(
        items: _items(1, 'jpg'),
        retention: const RetentionPolicy(before: 0, after: 0, payloadByteBudget: 1 << 30),
        loader: (path) async => NativeImageBytes(Uint8List.fromList(_corrupt)),
      )..decoderGate = Completer<void>();
      await rig.select(0);
      final wake = Listenable.merge([rig.controller.progress, rig.called]);
      await waitForState(wake, () => rig.decoderCalls.isNotEmpty,
          reason: 'the remake decode to start');
      // Every trigger while the remake is held.
      rig.clock.fire(tierTwoNavigationDebounce);
      rig.clock.fire(kSidebarProductionStill);
      await rig.show(0, 0);
      await rig.select(0);
      await pumpEventQueue();
      expect(rig.controller.hasFailed('q000'), isFalse,
          reason: 'a second report would mark the photo unreadable');
      // The broken payload left the cache at the first report, so queue 3 has
      // nothing to show for the photo until the remake lands.
      expect(rig.controller.payloadFor('q000'), isNull);
      expect(rig.controller.debugTierTwoKeyIds, isNot(contains('q000')));
      expect(rig.decoderCalls, {'/routing/q000.jpg': 1});
      rig.decoderGate!.complete();
      await rig.settle();
      expect(rig.decoderCalls, {'/routing/q000.jpg': 1});
      expect(rig.controller.hasFailed('q000'), isFalse);
      expect(rig.controller.payloadFor('q000'), isNotNull);
    });
  });
}

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/lane_priority.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_queue.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_states.dart';
import 'package:halcyon_flutter/services/image_pipeline/queue_router.dart';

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
}

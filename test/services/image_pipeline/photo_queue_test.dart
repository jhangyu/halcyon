import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/inflight_bytes_budget.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_queue.dart';

const int _frame = 100;

/// A queue whose jobs park on a completer per start, so a test decides when
/// each job ends.
class _Harness {
  _Harness({
    int width = 1,
    InflightBytesBudget? ledger,
    int estimatedBytes = _frame,
    bool Function()? mayStart,
    QueuePacing? pacing,
  }) {
    queue = PhotoQueue(
      name: 'test',
      width: width,
      ledger: ledger,
      estimatedBytes: estimatedBytes,
      mayStart: mayStart,
      pacing: pacing,
      onJobError: (id, error, stack) => errors.add(id),
      job: (ticket) {
        starts.add(ticket.id);
        tickets.add(ticket);
        final done = Completer<void>();
        pending[ticket.id] = done;
        return done.future;
      },
    );
  }

  late final PhotoQueue queue;
  final List<String> starts = [];
  final List<QueueTicket> tickets = [];
  final List<String> errors = [];
  final Map<String, Completer<void>> pending = {};

  Future<void> finish(String id) async {
    pending.remove(id)!.complete();
    await pumpEventQueue();
  }
}

void main() {
  test('request on a running id adds no entry and the ledger returns to zero',
      () async {
    final ledger = InflightBytesBudget(maxBytes: 3 * _frame);
    final h = _Harness(width: 2, ledger: ledger);
    for (var round = 0; round < 3; round++) {
      h.queue.request('K', 0);
      await pumpEventQueue();
      h.queue.request('K', 0); // second request while K runs
      await pumpEventQueue();
      expect(h.queue.waitingCount, 0);
      expect(h.queue.runningCount, 1);
      await h.finish('K');
      expect(ledger.inFlightBytes, 0);
    }
    expect(h.starts, ['K', 'K', 'K']);
    h.queue.request('B', 0);
    await pumpEventQueue();
    expect(h.starts.last, 'B');
  });

  test('request on a waiting id only replaces its rank', () async {
    final h = _Harness(width: 1);
    h.queue
      ..request('A', 5)
      ..request('B', 3)
      ..request('A', 1);
    expect(h.queue.waitingCount, 2);
    expect(h.queue.rankOf('A'), 1);
    expect(h.queue.debugWaitingIds, ['A', 'B']);
    h.queue.request('B', 1); // tie: request order refreshed, B after A
    expect(h.queue.debugWaitingIds, ['A', 'B']);
    await pumpEventQueue();
    expect(h.starts, ['A']);
  });

  test('unrequest drops a waiting entry and leaves a running one', () async {
    final h = _Harness(width: 1);
    h.queue
      ..request('A', 0)
      ..request('B', 1);
    await pumpEventQueue();
    h.queue
      ..unrequest('A')
      ..unrequest('B');
    expect(h.queue.isRunning('A'), isTrue);
    expect(h.queue.isWaiting('B'), isFalse);
    await h.finish('A');
    expect(h.starts, ['A']);
  });

  test('remove on a running id detaches its ticket and releases bytes once at '
      'job end', () async {
    final ledger = InflightBytesBudget(maxBytes: 2 * _frame);
    final h = _Harness(width: 2, ledger: ledger);
    h.queue.request('A', 0);
    await pumpEventQueue();
    final ticket = h.tickets.single;
    final firstRun = h.pending.remove('A')!;
    h.queue.remove('A');
    expect(ticket.detached, isTrue);
    expect(h.queue.isRunning('A'), isFalse);
    expect(ledger.inFlightBytes, _frame); // held until the job ends
    h.queue.request('A', 0); // a new entry for the same id
    await pumpEventQueue();
    expect(ledger.inFlightBytes, 2 * _frame);
    firstRun.complete(); // the detached job ends
    await pumpEventQueue();
    expect(ledger.inFlightBytes, _frame);
    expect(h.queue.isRunning('A'), isTrue); // the new entry is untouched
    await h.finish('A');
    expect(ledger.inFlightBytes, 0);
    expect(h.queue.runningCount, 0);
  });

  test('closing a ticket twice releases once', () async {
    final ledger = InflightBytesBudget(maxBytes: 3 * _frame);
    final h = _Harness(width: 2, ledger: ledger);
    h.queue
      ..request('A', 0)
      ..request('B', 1);
    await pumpEventQueue();
    expect(ledger.inFlightBytes, 2 * _frame);
    h.tickets.first.close();
    h.tickets.first.close();
    expect(ledger.inFlightBytes, _frame);
    expect(h.queue.runningCount, 1);
    await h.finish('A'); // the queue's own close after the job is a no-op
    expect(ledger.inFlightBytes, _frame);
    expect(h.queue.runningCount, 1);
  });

  test('a ticket closed after clear does not touch the ledger or a new entry '
      'for the same id', () async {
    final ledger = InflightBytesBudget(maxBytes: 2 * _frame);
    final h = _Harness(width: 2, ledger: ledger);
    h.queue.request('A', 0);
    await pumpEventQueue();
    final stale = h.tickets.single;
    h.queue.clear();
    ledger.clear(); // folder switch: new epoch
    stale.adjust(5 * _frame);
    expect(ledger.inFlightBytes, 0);
    h.queue.request('A', 0);
    await pumpEventQueue();
    final fresh = h.tickets.last;
    expect(identical(fresh, stale), isFalse);
    expect(ledger.inFlightBytes, _frame);
    stale.close();
    expect(ledger.inFlightBytes, _frame);
    expect(fresh.detached, isFalse);
    expect(h.queue.isRunning('A'), isTrue);
  });

  test('a byte-refused start holds no slot, a release re-pumps, mayStart false '
      'blocks', () async {
    final ledger = InflightBytesBudget(maxBytes: _frame);
    var allowB = false;
    final a = _Harness(width: 2, ledger: ledger);
    final b = _Harness(width: 2, ledger: ledger, mayStart: () => allowB);
    a.queue
      ..request('A1', 0)
      ..request('A2', 1);
    b.queue.request('B1', 0);
    await pumpEventQueue();
    expect(a.starts, ['A1']);
    expect(a.queue.runningCount, 1); // A2 refused by bytes, holds no slot
    expect(a.queue.isWaiting('A2'), isTrue);
    await a.finish('A1');
    expect(a.starts, ['A1', 'A2']); // release re-pumped
    await a.finish('A2');
    b.queue.pump();
    await pumpEventQueue();
    expect(b.starts, isEmpty); // ledger free, mayStart false
    allowB = true;
    b.queue.pump();
    await pumpEventQueue();
    expect(b.starts, ['B1']);
  });

  test('pacing starts at most startsPerFrame per frame within the byte quota '
      'and exempt ids start at once', () async {
    final frames = <VoidCallback>[];
    final costs = {'n1': 10, 'n2': 10, 'n3': 10, 'big': 50, 'tail': 10};
    final h = _Harness(
      width: 10,
      estimatedBytes: 0,
      pacing: QueuePacing(
        frameHook: frames.add,
        startsPerFrame: 2,
        bytesPerFrame: 40,
        costOf: (id) => costs[id] ?? 0,
        exempt: (id) => id == 'main',
      ),
    );
    h.queue
      ..request('n1', 1)
      ..request('n2', 2)
      ..request('n3', 3)
      ..request('main', 9);
    await pumpEventQueue();
    expect(h.starts, ['main']);
    expect(frames, hasLength(1));
    frames.removeAt(0)();
    expect(h.starts, ['main', 'n1', 'n2']); // start cap 2
    expect(frames, hasLength(1));
    h.queue
      ..request('big', 0)
      ..request('tail', 1);
    await pumpEventQueue();
    frames.removeAt(0)();
    expect(h.starts.sublist(3), ['big']); // first start of a frame, over quota
    frames.removeAt(0)();
    expect(h.starts.sublist(4), ['tail', 'n3']);
    await pumpEventQueue();
    expect(frames, isEmpty);
  });

  test('a job that throws reaches onJobError and releases its ticket', () async {
    final ledger = InflightBytesBudget(maxBytes: _frame);
    final errors = <String>[];
    final queue = PhotoQueue(
      name: 'throws',
      width: 1,
      ledger: ledger,
      estimatedBytes: _frame,
      onJobError: (id, error, stack) => errors.add(id),
      job: (ticket) async => throw StateError('boom'),
    );
    queue.request('A', 0);
    await pumpEventQueue();
    expect(errors, ['A']);
    expect(ledger.inFlightBytes, 0);
    expect(queue.runningCount, 0);
  });
}

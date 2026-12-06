import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import 'inflight_bytes_budget.dart';

/// How a paced queue asks to be woken once per frame. Injected so every test
/// is deterministic and no assertion depends on wall-clock timing.
typedef FrameHook = void Function(VoidCallback callback);

/// The work one queue entry does. It owns [QueueTicket] for its whole run; the
/// queue closes the ticket when the returned future settles.
typedef QueueJob = Future<void> Function(QueueTicket ticket);

/// Per-frame start cap and byte quota for a queue whose starts land in
/// Flutter's frame pipeline (queue 3). Without it, a navigation pass that makes
/// several photos startable at once lets their decode and upload work arrive
/// as one clump behind a single frame.
class QueuePacing {
  const QueuePacing({
    this.frameHook,
    required this.startsPerFrame,
    required this.bytesPerFrame,
    required this.costOf,
    required this.exempt,
  });

  /// Null → a post-frame callback on [SchedulerBinding], plus a frame request
  /// so an idle app still drains.
  final FrameHook? frameHook;

  /// At most this many non-exempt starts per frame (values below 1 act as 1).
  final int startsPerFrame;

  /// Byte quota per frame. The first start of a frame is always allowed, so a
  /// single entry larger than the quota still makes progress.
  final int bytesPerFrame;

  final int Function(String id) costOf;

  /// Exempt ids (the main photo) start without waiting for a frame and do not
  /// consume the frame budget.
  final bool Function(String id) exempt;
}

/// One generic queue: at most one entry per id, either waiting or running.
///
/// A start takes the width slot and the ledger bytes TOGETHER through
/// [InflightBytesBudget.tryAcquire], or takes nothing. Both are owned by the
/// [QueueTicket] handed to the job, and the ticket is the only release path:
/// nothing is ever released by looking an id up, so a second request for a
/// running id can neither overwrite nor double-release a reservation.
class PhotoQueue {
  PhotoQueue({
    required this.name,
    required int width,
    required this._job,
    required this._onJobError,
    this._ledger,
    int estimatedBytes = 0,
    this._mayStart,
    this._pacing,
    this._track,
    this._onSettled,
  })  : _width = width < 1 ? 1 : width,
        _estimatedBytes = estimatedBytes < 0 ? 0 : estimatedBytes;

  /// For logs and error messages only.
  final String name;

  final QueueJob _job;
  final void Function(String id, Object error, StackTrace stack) _onJobError;
  final InflightBytesBudget? _ledger;
  final int _estimatedBytes;
  final bool Function()? _mayStart;
  final QueuePacing? _pacing;
  final void Function(Future<void> job)? _track;
  final VoidCallback? _onSettled;

  final Map<String, _Entry> _entries = <String, _Entry>{};
  int _width;
  int _running = 0;
  int _seq = 0;
  bool _pumpScheduled = false;

  // Pacing state: the frame budget exists only while a frame callback
  // dispatches, so a start can never borrow from a frame that already passed.
  bool _frameArmed = false;
  int _frameStartsLeft = 0;
  int _frameBytesUsed = 0;

  int get width => _width;

  /// Widening re-pumps. Narrowing never pre-empts a running job: surplus
  /// slots are simply not refilled when their jobs end.
  set width(int value) {
    _width = value < 1 ? 1 : value;
    pump();
  }

  /// Absent → waiting; waiting → rank replaced and request order refreshed;
  /// running → no-op.
  void request(String id, int rank) {
    final entry = _entries[id];
    if (entry == null) {
      _entries[id] = _Entry(rank, ++_seq);
    } else if (entry.ticket == null) {
      entry
        ..rank = rank
        ..seq = ++_seq;
    } else {
      return;
    }
    pump();
  }

  /// Drops a WAITING entry only; a running entry is untouched.
  void unrequest(String id) {
    if (_entries[id]?.ticket == null) _entries.remove(id);
  }

  /// Drops a waiting entry, or detaches a running one: its ticket reports
  /// [QueueTicket.detached] and still releases its slot and bytes once, when
  /// the job ends.
  void remove(String id) {
    final entry = _entries.remove(id);
    final ticket = entry?.ticket;
    if (ticket != null) ticket._detached = true;
  }

  void clear() {
    for (final id in _entries.keys.toList()) {
      remove(id);
    }
  }

  /// Idempotent: schedules one dispatch on a microtask, so a synchronous burst
  /// of requests is fully ranked before the first start.
  void pump() {
    if (_pumpScheduled) return;
    _pumpScheduled = true;
    scheduleMicrotask(() {
      _pumpScheduled = false;
      _dispatch();
    });
  }

  bool isWaiting(String id) {
    final entry = _entries[id];
    return entry != null && entry.ticket == null;
  }

  bool isRunning(String id) => _entries[id]?.ticket != null;

  /// Waiting rank, else null.
  int? rankOf(String id) {
    final entry = _entries[id];
    return entry != null && entry.ticket == null ? entry.rank : null;
  }

  /// Slots held, detached jobs included (they still run).
  int get runningCount => _running;

  int get waitingCount =>
      _entries.values.where((e) => e.ticket == null).length;

  @visibleForTesting
  List<String> get debugWaitingIds {
    final waiting = _entries.entries.where((e) => e.value.ticket == null).toList()
      ..sort((a, b) => _before(a.value, b.value) ? -1 : 1);
    return [for (final e in waiting) e.key];
  }

  static bool _before(_Entry a, _Entry b) =>
      a.rank < b.rank || (a.rank == b.rank && a.seq < b.seq);

  void _dispatch() {
    while (_running < _width && (_mayStart?.call() ?? true)) {
      final next = _next();
      if (next == null) return;
      final ledger = _ledger;
      var epoch = InflightBytesBudget.invalidEpoch;
      if (ledger != null) {
        final granted = ledger.tryAcquire(_estimatedBytes);
        // Refused: the entry stays waiting holding nothing; a ticket close
        // re-pumps.
        if (granted == null) return;
        epoch = granted;
      }
      final (id, entry) = next;
      final pacing = _pacing;
      if (pacing != null && !pacing.exempt(id)) {
        _frameStartsLeft--;
        _frameBytesUsed += pacing.costOf(id);
      }
      final ticket = QueueTicket._(
        this,
        id,
        ledger == null ? 0 : _estimatedBytes,
        epoch,
      );
      entry.ticket = ticket;
      _running++;
      final run = _run(ticket);
      final track = _track;
      if (track != null) {
        track(run);
      } else {
        unawaited(run);
      }
    }
  }

  /// Best waiting entry allowed to start now, or null. Arms the frame hook
  /// when a paced entry is held for the next frame.
  (String, _Entry)? _next() {
    final pacing = _pacing;
    String? bestId;
    _Entry? best;
    String? bestPacedId;
    _Entry? bestPaced;
    _entries.forEach((id, entry) {
      if (entry.ticket != null) return;
      if (pacing != null && !pacing.exempt(id)) {
        if (bestPaced == null || _before(entry, bestPaced!)) {
          bestPacedId = id;
          bestPaced = entry;
        }
      } else if (best == null || _before(entry, best!)) {
        bestId = id;
        best = entry;
      }
    });
    if (bestPaced != null) {
      final cost = pacing!.costOf(bestPacedId!);
      final fits = _frameStartsLeft > 0 &&
          (_frameBytesUsed == 0 ||
              _frameBytesUsed + cost <= pacing.bytesPerFrame);
      if (fits && (best == null || _before(bestPaced!, best!))) {
        return (bestPacedId!, bestPaced!);
      }
      if (!fits) _armFrame(pacing);
    }
    return best == null ? null : (bestId!, best!);
  }

  void _armFrame(QueuePacing pacing) {
    if (_frameArmed) return;
    _frameArmed = true;
    final hook = pacing.frameHook;
    if (hook != null) {
      hook(_onFrame);
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) => _onFrame());
    SchedulerBinding.instance.scheduleFrame();
  }

  void _onFrame() {
    _frameArmed = false;
    final pacing = _pacing!;
    _frameStartsLeft = pacing.startsPerFrame < 1 ? 1 : pacing.startsPerFrame;
    _frameBytesUsed = 0;
    // An entry the budget runs out for re-arms inside `_next`; an entry held
    // by width or bytes arms on the pump that follows its slot's release.
    _dispatch();
    _frameStartsLeft = 0;
  }

  Future<void> _run(QueueTicket ticket) async {
    try {
      await _job(ticket);
    } catch (error, stack) {
      _onJobError(ticket.id, error, stack);
    } finally {
      ticket.close();
      _onSettled?.call();
      pump();
    }
  }

  void _closed(QueueTicket ticket) {
    _running--;
    final entry = _entries[ticket.id];
    if (entry != null && identical(entry.ticket, ticket)) {
      _entries.remove(ticket.id);
    }
    pump();
  }
}

/// The reservation one running job holds: its queue slot and its ledger bytes.
final class QueueTicket {
  QueueTicket._(this._queue, this.id, this._bytes, this._epoch);

  final PhotoQueue _queue;
  final String id;
  final int _epoch;
  int _bytes;
  bool _detached = false;
  bool _closed = false;

  /// Removed or cleared while running: the job must drop its result.
  bool get detached => _detached;

  /// Current reservation; 0 without a ledger or after [close].
  int get bytes => _closed ? 0 : _bytes;

  /// Corrects the reservation from the estimate to the real size. No-op after
  /// [close] or on a stale ledger epoch.
  void adjust(int to) {
    final ledger = _queue._ledger;
    if (_closed || ledger == null || _epoch != ledger.epoch) return;
    final next = to < 0 ? 0 : to;
    ledger.adjust(_bytes, next, epoch: _epoch);
    final shrank = next < _bytes;
    _bytes = next;
    if (shrank) _queue.pump();
  }

  /// Releases slot and bytes exactly once. Idempotent; the byte release is a
  /// no-op on a stale ledger epoch (after [InflightBytesBudget.clear]).
  void close() {
    if (_closed) return;
    _closed = true;
    _queue._ledger?.release(_bytes, epoch: _epoch);
    _queue._closed(this);
  }
}

class _Entry {
  _Entry(this.rank, this.seq);
  int rank;
  int seq;
  QueueTicket? ticket;
}

import 'package:flutter/foundation.dart';

import 'lane_priority.dart';
import 'photo_queue.dart';
import 'photo_states.dart';
import 'prefetch_scheduler.dart';

/// What the user is looking at: the inputs every routing decision reads.
@immutable
class Demand {
  const Demand({
    this.mainId,
    this.navDistance = const {},
    this.sidebarRank = const {},
    this.sidebarOnScreen = const {},
    this.sidebarStill = false,
  });

  final String? mainId;

  /// Retention window id → signed distance from the main photo (main = 0).
  final Map<String, int> navDistance;

  /// Sidebar window (visible ±20) id → `sidebarPriorityFor`.
  final Map<String, int> sidebarRank;

  /// Sidebar rows on screen (queue-4 targets); a subset of [sidebarRank].
  final Set<String> sidebarOnScreen;

  /// The sidebar has been still for 100 ms (INV-37): only then a
  /// sidebar-only row may ask queue 2 to decode its original.
  final bool sidebarStill;
}

sealed class TriggerEvent {
  const TriggerEvent();
}

/// Main image change, sidebar range change, or the 100 ms sidebar still.
final class DemandChanged extends TriggerEvent {
  const DemandChanged(this.next);
  final Demand next;
}

/// 250 ms of navigation quiet: re-route the band.
final class BandSettled extends TriggerEvent {
  const BandSettled();
}

final class PayloadEvicted extends TriggerEvent {
  const PayloadEvicted(this.id, {required this.full});
  final String id;
  final bool full;
}

final class FolderSwitched extends TriggerEvent {
  const FolderSwitched();
}

/// File delete / move / rename.
final class FilesRemoved extends TriggerEvent {
  const FilesRemoved(this.ids);
  final Set<String> ids;
}

/// Rename / rename-undo: every old and new id leaves the queues (a running
/// job drops its result) and each photo's state markers move to its new id.
final class FilesRenamed extends TriggerEvent {
  const FilesRenamed(this.oldToNew);
  final Map<String, String> oldToNew;
}

/// The only code that adds or removes queue entries.
///
/// Rule (user ruling 2026-12-06): a photo with a full-size payload uses it
/// (queues 3/5, never the original); the main photo without one goes to
/// queue 1; any other demanded photo without one goes to queue 2. Queues 1
/// and 2 together hold at most one entry per photo; queues 3, 4 and 5 are
/// deduplicated only within themselves.
class QueueRouter {
  QueueRouter({
    required this._states,
    required PhotoQueue mainOriginal,
    required PhotoQueue otherOriginal,
    required PhotoQueue fullDisplay,
    required PhotoQueue thumbDisplay,
    required PhotoQueue thumbRecovery,
    required this._dropFullPayload,
    required this._fullImageReady,
    required this._rowImageReady,
    required this._retainFullImages,
  }) : _q1 = mainOriginal,
       _q2 = otherOriginal,
       _q3 = fullDisplay,
       _q4 = thumbDisplay,
       _q5 = thumbRecovery;

  final PhotoStates _states;
  final PhotoQueue _q1;
  final PhotoQueue _q2;
  final PhotoQueue _q3;
  final PhotoQueue _q4;
  final PhotoQueue _q5;
  final void Function(String id) _dropFullPayload;
  final bool Function(String id) _fullImageReady;
  final bool Function(String id) _rowImageReady;
  final void Function(Set<String> band) _retainFullImages;

  Demand _demand = const Demand();

  /// Ids whose queue-1/2 routing was skipped because their original decode
  /// was running; [originalSettled] routes them once the run has ended.
  final Set<String> _awaitingOriginal = {};

  Demand get demand => _demand;

  List<PhotoQueue> get _all => [_q1, _q2, _q3, _q4, _q5];

  void handle(TriggerEvent event) {
    switch (event) {
      case DemandChanged(:final next):
        _apply(next);
      case BandSettled():
        _touch(_band(_demand));
      case PayloadEvicted(:final id):
        _touch([id]);
      case FolderSwitched():
        for (final q in _all) {
          q.clear();
        }
        _states.clear();
        _awaitingOriginal.clear();
        _demand = const Demand();
      case FilesRemoved(:final ids):
        _drop(ids);
        _states.remove(ids);
      case FilesRenamed(:final oldToNew):
        _drop({...oldToNew.keys, ...oldToNew.values});
        _states.remap(oldToNew);
    }
  }

  void _drop(Set<String> ids) {
    for (final q in _all) {
      for (final id in ids) {
        q.remove(id);
      }
    }
    _awaitingOriginal.removeAll(ids);
    _demand = _without(_demand, ids);
  }

  /// Re-routes [ids] against the current demand and states.
  void route(Iterable<String> ids) {
    for (final id in ids) {
      _routeOne(id);
    }
  }

  /// Queue 3 or 5 could not decode the stored payload JPEG (ruling round 3):
  /// drop it and remake it once from the original, then mark unreadable.
  void reportBrokenPayload(String id) {
    _dropFullPayload(id);
    if (!_states.markBrokenPayload(id)) _states.markUnreadable(id);
    route([id]);
  }

  /// Called from the `onSettled` of queues 1 and 2: routes the photos whose
  /// routing waited for their original decode to end (e.g. a queue-1 job
  /// that skipped its memory step because the photo stopped being main).
  void originalSettled() {
    final ended = _awaitingOriginal
        .where((id) => !_q1.isRunning(id) && !_q2.isRunning(id))
        .toList();
    _awaitingOriginal.removeAll(ended);
    route(ended);
  }

  void _touch(Iterable<String> ids) {
    final affected = ids.toSet();
    _states.forgetTransient(affected);
    route(affected);
  }

  void _apply(Demand next) {
    final missing = next.sidebarOnScreen.difference(
      next.sidebarRank.keys.toSet(),
    );
    if (missing.isNotEmpty) {
      throw ArgumentError.value(
        missing,
        'next.sidebarOnScreen',
        'expected every on-screen row to have a sidebarRank; rows without one',
      );
    }
    final prev = _demand;
    final affected = <String>{
      if (prev.mainId != next.mainId) ...{?prev.mainId, ?next.mainId},
      ..._changedKeys(prev.navDistance, next.navDistance),
      ..._changedKeys(prev.sidebarRank, next.sidebarRank),
      ...prev.sidebarOnScreen.difference(next.sidebarOnScreen),
      ...next.sidebarOnScreen.difference(prev.sidebarOnScreen),
    };
    if (next.sidebarStill && !prev.sidebarStill) {
      affected.addAll(
        next.sidebarRank.keys.where(
          (id) => id != next.mainId && !next.navDistance.containsKey(id),
        ),
      );
    }
    _demand = next;
    if (prev.mainId != next.mainId ||
        !mapEquals(prev.navDistance, next.navDistance)) {
      // Evict before admit.
      _retainFullImages(_band(next));
    }
    _touch(affected);
  }

  void _routeOne(String id) {
    final d = _demand;
    final isMain = id == d.mainId;
    final nav = isMain ? 0 : d.navDistance[id];
    final sidebarRank = d.sidebarRank[id];
    final full = _states.full(id);
    final thumb = _states.thumb(id);
    // A failed-transient axis waits for the next trigger event: `handle`
    // turns it into `none` first. A job landing that calls `route` therefore
    // never re-requests its own failure (INV-37: no retry without a trigger).
    final thumbMissing = thumb == PayloadAxis.none;

    // Queue 4: independent of the full-size axis (rule 2a).
    _set(
      _q4,
      id,
      thumb == PayloadAxis.present &&
              d.sidebarOnScreen.contains(id) &&
              !_rowImageReady(id)
          ? sidebarRank
          : null,
    );

    final hasPayload = full == PayloadAxis.present;
    // Queue 3: payload present, in band, image not resident yet.
    _set(
      _q3,
      id,
      hasPayload && nav != null && _inBand(nav) && !_fullImageReady(id)
          ? laneRankForDistance(nav)
          : null,
    );
    // Queue 5: payload present, thumbnail missing, row in the sidebar
    // window. Never held by the sidebar still (INV-37); never while the
    // thumbnail is producing.
    _set(_q5, id, hasPayload && thumbMissing ? sidebarRank : null);

    // Queues 1 and 2.
    if (full == PayloadAxis.producing ||
        _q1.isRunning(id) ||
        _q2.isRunning(id)) {
      _awaitingOriginal.add(id);
      return;
    }
    // Routed now: a later [originalSettled] must not route it a second time.
    _awaitingOriginal.remove(id);
    int? q1Rank;
    int? q2Rank;
    if (full == PayloadAxis.none) {
      if (isMain) {
        q1Rank = 0;
      } else {
        final sidebarOnly = nav == null;
        final sidebarDemand =
            sidebarRank != null &&
                thumbMissing &&
                (!sidebarOnly || d.sidebarStill)
            ? sidebarRank
            : null;
        final navRank = nav == null ? null : navigationPriorityFor(nav);
        q2Rank = _min(navRank, sidebarDemand);
      }
    }
    // Unrequest before request, so the pair never holds the id twice.
    if (q1Rank == null) _q1.unrequest(id);
    if (q2Rank == null) _q2.unrequest(id);
    if (q1Rank != null) _q1.request(id, q1Rank);
    if (q2Rank != null) _q2.request(id, q2Rank);
  }

  static void _set(PhotoQueue q, String id, int? rank) =>
      rank == null ? q.unrequest(id) : q.request(id, rank);

  static int? _min(int? a, int? b) =>
      a == null ? b : (b == null ? a : (a < b ? a : b));

  static bool _inBand(int distance) =>
      distance >= -kFullResolutionBandBefore &&
      distance <= kFullResolutionBandAfter;

  static Set<String> _band(Demand d) => {
    ?d.mainId,
    for (final e in d.navDistance.entries)
      if (_inBand(e.value)) e.key,
  };

  static Iterable<String> _changedKeys(
    Map<String, int> a,
    Map<String, int> b,
  ) => {...a.keys, ...b.keys}.where((k) => a[k] != b[k]);

  static Demand _without(Demand d, Set<String> ids) => Demand(
    mainId: ids.contains(d.mainId) ? null : d.mainId,
    navDistance: {
      for (final e in d.navDistance.entries)
        if (!ids.contains(e.key)) e.key: e.value,
    },
    sidebarRank: {
      for (final e in d.sidebarRank.entries)
        if (!ids.contains(e.key)) e.key: e.value,
    },
    sidebarOnScreen: d.sidebarOnScreen.difference(ids),
    sidebarStill: d.sidebarStill,
  );
}

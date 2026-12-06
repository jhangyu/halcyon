import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../models/photo_item.dart';
import '../../perf/perf_log.dart';
import 'decode_lane.dart';
import 'lane_priority.dart';
import 'photo_payload.dart';
import 'pipeline_progress.dart';
import 'thumbnail_derivation.dart';

/// Rows of sidebar thumbnails fetched (and kept) beyond each edge of the
/// visible range.
const int thumbnailPrefetchMargin = 20;

/// Upper bound on the bytes the sidebar keeps for tiles outside the window.
const int kSidebarThumbnailRetentionAreaByteBudget = 64 * 1024 * 1024;

/// A shrink that has not settled after this long is a transient failure
/// (user ruling 2026-12-06 section 六.1, INV-37). Its in-flight entry is removed
/// so the next [SidebarThumbnailController.reconcile] starts a new shrink; a
/// success arriving later still writes its tile.
const Duration kThumbnailShrinkFailFast = Duration(seconds: 2);

/// How long the sidebar must be still before payload PRODUCTION is requested
/// for rows without a payload (user ruling 2026-12-06 section 六.2, INV-37).
/// Shrinking an already-resident payload never waits for it.
const Duration kSidebarProductionStill = Duration(milliseconds: 100);

/// A [ChangeNotifier] the controller may fire ([notifyListeners] is protected).
class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// Per-folder state. [SidebarThumbnailController.reset] replaces the whole
/// holder, so a shrink that finishes after a folder switch writes into a holder
/// nobody reads -- no generation number is needed.
class _FolderState {
  /// S1: finished 200 px JPEG tiles.
  final Map<String, EncodedPayload> tiles = {};

  /// S2: shrinks in flight. Only prevents a DUPLICATE shrink of one photo; the
  /// shrink it points at always writes its own tile.
  final Map<String, Future<void>> deriving = {};

  /// S3: the last reported visible range and its items snapshot.
  ({List<PhotoItem> items, int start, int end})? view;
}

/// The sidebar thumbnail strip: one map of finished tiles per folder and one
/// idempotent [reconcile] that recomputes, from current facts, what each row in
/// the window (visible range +/- [thumbnailPrefetchMargin]) needs -- nothing (it
/// has a tile), a shrink (its payload is resident), or a payload request.
///
/// Nothing here can throw a finished tile away and nothing can block another
/// pass, so a lost, late or superseded event cannot leave a row empty: the next
/// [reconcile] (range change, navigation, payload landing) computes the same
/// need again. Design: `docs/logs/2026-12-06/thumb-rewrite/design-thumb-arch-b.md`.
class SidebarThumbnailController {
  SidebarThumbnailController({
    required this._peekPayload,
    required this._isUnreadable,
    required this._currentId,
    required this._decodeLane,
    required this._ensurePayload,
    required this._onDemandChanged,
    required this._track,
    required this._createTimer,
    this._shrink = deriveThumbnail,
  });

  final SourcePayload? Function(String id) _peekPayload;
  final bool Function(String id) _isUnreadable;
  final String? Function() _currentId;
  final DecodeLane _decodeLane;
  final Future<void> Function(PhotoItem item) _ensurePayload;
  final VoidCallback _onDemandChanged;
  final void Function(Future<void>) _track;
  final TimerFactory _createTimer;
  final Future<EncodedPayload> Function(SourcePayload) _shrink;

  _FolderState _folder = _FolderState();

  /// S4: armed by every range change; while armed, [reconcile] requests no
  /// payload production. Firing runs [reconcile].
  Timer? _requestTimer;

  /// S5: the strip's one repaint signal.
  final _Signal _tilesChanged = _Signal();

  Listenable get tilesChanged => _tilesChanged;

  EncodedPayload? thumbnailPayloadFor(String id) => _folder.tiles[id];

  /// Window rows as (index, item), ordered by [sidebarPriorityFor] (INV-38).
  /// Index breaks ties so the order is total even if two priorities are equal.
  List<(int, PhotoItem)> _windowOrder() {
    final view = _folder.view;
    if (view == null) return const [];
    final first = (view.start - thumbnailPrefetchMargin).clamp(0, view.items.length - 1);
    final last = (view.end + thumbnailPrefetchMargin).clamp(0, view.items.length - 1);
    final rows = <(int, int, PhotoItem)>[
      for (var i = first; i <= last; i++)
        (sidebarPriorityFor(index: i, safeStart: view.start, safeEnd: view.end), i, view.items[i]),
    ]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
    return [for (final row in rows) (row.$2, row.$3)];
  }

  Set<String> _windowIds() => {for (final (_, item) in _windowOrder()) item.id};

  /// Window ids with no tile and not known unreadable, in INV-38 order: the
  /// sidebar half of the payload retention union and of the eviction priority.
  List<String> get payloadDemandOrder => [
    for (final (_, item) in _windowOrder())
      if (!_folder.tiles.containsKey(item.id) && !_isUnreadable(item.id)) item.id,
  ];

  Set<String> get payloadDemand => payloadDemandOrder.toSet();

  /// Sum of `byteCost` over the tiles outside the window (TC-374).
  int get retentionAreaByteCost {
    final window = _windowIds();
    var bytes = 0;
    for (final MapEntry(:key, :value) in _folder.tiles.entries) {
      if (!window.contains(key)) bytes += value.byteCost;
    }
    return bytes;
  }

  /// Stores the visible range [start]..[end] of [items] and re-arms the
  /// production timer. The caller runs [reconcile] afterwards.
  void setRange(List<PhotoItem> items, int start, int end) {
    if (items.isEmpty) {
      _folder.view = null;
      return;
    }
    final safeStart = start.clamp(0, items.length - 1);
    final safeEnd = end.clamp(safeStart, items.length - 1);
    final previousWindow = _windowIds();
    _folder.view = (items: items, start: safeStart, end: safeEnd);
    _requestTimer?.cancel();
    _requestTimer = _createTimer(kSidebarProductionStill, () {
      _requestTimer = null;
      reconcile();
    });

    final evictionTimer = PerfLog.enabled ? (Stopwatch()..start()) : null;
    final tilesBefore = _folder.tiles.length;
    final retainedBytes = _evictRetention();
    if (evictionTimer != null) {
      evictionTimer.stop();
      final window = _windowIds();
      final servedFromRetention = window
          .where((id) => _folder.tiles.containsKey(id) && !previousWindow.contains(id))
          .length;
      final retainedEntries = _folder.tiles.keys.where((id) => !window.contains(id)).length;
      PerfLog.log(
        'sidebar.retention|window=${window.length}'
        '|retainedEntries=$retainedEntries'
        '|retainedBytes=$retainedBytes'
        '|evicted=${tilesBefore - _folder.tiles.length}'
        '|servedFromRetention=$servedFromRetention'
        '|microseconds=${evictionTimer.elapsedMicroseconds}',
      );
    }
  }

  /// Recomputes every window row's need and acts on it. Idempotent: safe to
  /// run on every range change, navigation and payload landing.
  void reconcile() {
    final view = _folder.view;
    if (view == null) return;
    for (final (index, item) in _windowOrder()) {
      final id = item.id;
      // A shrink in flight will write this row (or remove its entry on
      // failure/timeout, so a later pass asks again): nothing to do now.
      if (_folder.tiles.containsKey(id) || _folder.deriving.containsKey(id)) continue;
      final payload = _peekPayload(id);
      if (payload != null) {
        _startShrink(_folder, id, payload);
        continue;
      }
      if (_isUnreadable(id) || _requestTimer != null) continue;
      _request(item, sidebarPriorityFor(index: index, safeStart: view.start, safeEnd: view.end));
    }
    // ponytail: republished on every pass instead of diffing a stored copy --
    // the owner's republish + prune is idempotent; diff here if it shows in a profile.
    _onDemandChanged();
  }

  /// Called right after every payload cache put. A window row without a tile
  /// starts its shrink in this call with [payload] itself, so a later eviction
  /// of the cached payload cannot cancel it.
  void onPayloadLanded(String id, SourcePayload payload) {
    if (!_folder.tiles.containsKey(id) && _windowIds().contains(id)) {
      _startShrink(_folder, id, payload);
    }
    reconcile();
  }

  /// Never re-ranks a key pending at a navigation priority (G-027).
  void _request(PhotoItem item, int priority) {
    final key = (LaneTaskKind.payload, item.id);
    final pending = _decodeLane.pendingPriorityOf(key);
    if (pending != null && !isSidebarPriority(pending)) return;
    _decodeLane.enqueue(
      key,
      priority: priority,
      body: () async {
        try {
          await _ensurePayload(item);
        } catch (e) {
          // Transient by ruling (INV-37): nothing is recorded, the next
          // reconcile asks again. Only the pipeline latches unreadable files.
          _logFailure(item.id, 'produce', e);
        }
      },
    );
  }

  void _startShrink(_FolderState holder, String id, SourcePayload payload) {
    if (holder.deriving.containsKey(id)) return;
    final settled = Completer<void>();
    holder.deriving[id] = settled.future;
    void release() {
      if (identical(holder.deriving[id], settled.future)) holder.deriving.remove(id);
      if (!settled.isCompleted) settled.complete();
    }

    final failFast = _createTimer(kThumbnailShrinkFailFast, () {
      _logFailure(id, 'shrink', TimeoutException('shrink not settled', kThumbnailShrinkFailFast));
      release();
    });
    Future.sync(() => _shrink(payload)).then(
      (tile) {
        failFast.cancel();
        holder.tiles.putIfAbsent(id, () => tile);
        release();
        if (!identical(holder, _folder)) return;
        _evictRetention();
        _onDemandChanged();
        _tilesChanged.fire();
      },
      onError: (Object e) {
        failFast.cancel();
        _logFailure(id, 'shrink', e);
        release();
      },
    );
    _track(settled.future);
  }

  /// Drops the non-window tile farthest from the current photo until the
  /// retention area fits [kSidebarThumbnailRetentionAreaByteBudget] (INV-25).
  /// Returns the retained bytes.
  int _evictRetention() {
    final view = _folder.view;
    if (view == null) return 0;
    final window = _windowIds();
    final outside = [
      for (final id in _folder.tiles.keys)
        if (!window.contains(id)) id,
    ];
    var bytes = 0;
    for (final id in outside) {
      bytes += _folder.tiles[id]!.byteCost;
    }
    if (bytes <= kSidebarThumbnailRetentionAreaByteBudget) return bytes;

    final indexOf = {for (var i = 0; i < view.items.length; i++) view.items[i].id: i};
    // With no current photo in this list, distance is taken from the visible centre.
    final reference = indexOf[_currentId()] ?? (view.start + view.end) ~/ 2;
    // A tile whose id left the item list is infinitely far: evicted first.
    int distance(String id) {
      final index = indexOf[id];
      return index == null ? 1 << 62 : (index - reference).abs();
    }

    outside.sort((a, b) => distance(b).compareTo(distance(a)));
    for (final id in outside) {
      if (bytes <= kSidebarThumbnailRetentionAreaByteBudget) break;
      bytes -= _folder.tiles.remove(id)!.byteCost;
    }
    return bytes;
  }

  /// One console line per sidebar failure; not user-facing UI.
  void _logFailure(String id, String stage, Object error) {
    final message = error.toString();
    debugPrint(
      'sidebar.thumb|id=$id|stage=$stage|err=${error.runtimeType}|'
      'msg=${message.substring(0, message.length.clamp(0, 200))}',
    );
  }

  /// Whether the production timer is armed, i.e. a [reconcile] that may issue
  /// payload requests is still due. The pipeline's idle check reads this.
  bool get isRequestTimerArmed => _requestTimer != null;

  /// Disarms the production timer (quiesce).
  void cancelRequestTimer() {
    _requestTimer?.cancel();
    _requestTimer = null;
  }

  /// Folder switch: a fresh holder; late shrinks write the old one.
  void reset() {
    cancelRequestTimer();
    _folder = _FolderState();
    _tilesChanged.fire();
  }

  void dispose() {
    cancelRequestTimer();
    // A late shrink sees a non-current holder and never touches the notifier.
    _folder = _FolderState();
    _tilesChanged.dispose();
  }
}

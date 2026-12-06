import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../models/photo_item.dart';
import '../../perf/perf_log.dart';
import 'lane_priority.dart';
import 'photo_payload.dart';
import 'pipeline_progress.dart';
import 'thumbnail_derivation.dart';

/// Rows of sidebar thumbnails kept (and made) beyond each edge of the visible
/// range: the sidebar window.
const int thumbnailPrefetchMargin = 20;

/// Upper bound on the bytes the sidebar keeps for tiles outside the window
/// (INV-25).
const int kSidebarThumbnailRetentionAreaByteBudget = 64 * 1024 * 1024;

/// A thumbnail not settled this long after its start is a transient failure
/// (INV-37); a success arriving later still writes its tile.
const Duration kThumbnailShrinkFailFast = Duration(seconds: 2);

/// How long the sidebar must be still before payload production is requested
/// for its rows (INV-37). Making a thumbnail from a resident payload never waits.
const Duration kSidebarProductionStill = Duration(milliseconds: 100);

/// A [ChangeNotifier] the store may fire ([notifyListeners] is protected).
class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// Per-folder state. [SidebarThumbnails.reset] replaces the whole holder, so
/// work that finishes after a folder switch sees a holder nobody reads and
/// drops its result.
class _FolderState {
  /// Finished 200 px JPEG tiles (thumbnail payloads).
  final Map<String, EncodedPayload> tiles = {};

  /// Decoded tiles for rows on screen (queue-4 output). One handle each, owned
  /// here; widgets paint clones.
  final Map<String, ui.Image> rowImages = {};

  /// Times [SidebarThumbnails.forget] dropped each id: a thumbnail started
  /// before a forget writes nothing.
  final Map<String, int> forgets = {};

  /// The last reported visible range and its items snapshot.
  ({List<PhotoItem> items, int start, int end})? view;
}

/// Sidebar thumbnails: the tile store with its 64 MiB retention area (INV-25),
/// the sidebar range facts the router ranks by (INV-38), the 100 ms still timer
/// (INV-37), and the job bodies of queue 4 (tile -> row image) and queue 5
/// (resident full-size payload -> tile). Has no file access: a thumbnail is
/// only ever made from a full-size payload.
class SidebarThumbnails {
  SidebarThumbnails({
    required this._currentId,
    required this._peekPayload,
    required this._onRangeChanged,
    required this._onStill,
    required this._onTileEvicted,
    required this._onThumbProducing,
    required this._onThumbSettled,
    required this._onThumbTransient,
    required this._onBrokenPayload,
    required this._track,
    required this._createTimer,
    this._shrink = deriveThumbnail,
  });

  final String? Function() _currentId;
  final SourcePayload? Function(String id) _peekPayload;
  final VoidCallback _onRangeChanged;
  final VoidCallback _onStill;
  final void Function(String id) _onTileEvicted;
  final void Function(String id) _onThumbProducing;
  final void Function(String id) _onThumbSettled;
  final void Function(String id) _onThumbTransient;
  final void Function(String id, EncodedPayload payload) _onBrokenPayload;
  final void Function(Future<void>) _track;
  final TimerFactory _createTimer;
  final Future<EncodedPayload> Function(EncodedPayload) _shrink;

  _FolderState _folder = _FolderState();

  /// Armed by every range change; fires [_onStill] once the sidebar is still.
  Timer? _stillTimer;

  final _Signal _tilesChanged = _Signal();

  /// Fires when a tile or a row image is stored.
  Listenable get tilesChanged => _tilesChanged;

  bool hasTile(String id) => _folder.tiles.containsKey(id);

  EncodedPayload? thumbnailPayloadFor(String id) => _folder.tiles[id];

  bool rowImageReady(String id) => _folder.rowImages.containsKey(id);

  /// The store's own handle: a widget paints a `clone()` and disposes it.
  ui.Image? rowImageFor(String id) => _folder.rowImages[id];

  /// Window rows (visible range +/- [thumbnailPrefetchMargin]) -> their
  /// [sidebarPriorityFor] rank (INV-38).
  Map<String, int> get windowRanks {
    final view = _folder.view;
    if (view == null) return const {};
    final first = (view.start - thumbnailPrefetchMargin).clamp(0, view.items.length - 1);
    final last = (view.end + thumbnailPrefetchMargin).clamp(0, view.items.length - 1);
    return {
      for (var i = first; i <= last; i++)
        view.items[i].id: sidebarPriorityFor(index: i, safeStart: view.start, safeEnd: view.end),
    };
  }

  /// Visible rows only: the rows queue 4 decodes for.
  Set<String> get onScreenIds {
    final view = _folder.view;
    if (view == null) return const {};
    return {for (var i = view.start; i <= view.end; i++) view.items[i].id};
  }

  /// Sum of `byteCost` over the tiles outside the window (TC-374).
  int get retentionAreaByteCost {
    final window = windowRanks;
    var bytes = 0;
    for (final MapEntry(:key, :value) in _folder.tiles.entries) {
      if (!window.containsKey(key)) bytes += value.byteCost;
    }
    return bytes;
  }

  /// Stores the visible range [start]..[end] of [items], evicts the retention
  /// area to budget, disposes row images of rows that left the screen, reports
  /// the change and re-arms the still timer.
  void setRange(List<PhotoItem> items, int start, int end) {
    _stillTimer?.cancel();
    _stillTimer = null;
    if (items.isEmpty) {
      _folder.view = null;
    } else {
      final safeStart = start.clamp(0, items.length - 1);
      final safeEnd = end.clamp(safeStart, items.length - 1);
      final previousWindow = windowRanks.keys.toSet();
      _folder.view = (items: items, start: safeStart, end: safeEnd);
      _evictRetentionLogged(previousWindow);
    }
    final onScreen = onScreenIds;
    _folder.rowImages.removeWhere((id, image) {
      if (onScreen.contains(id)) return false;
      image.dispose();
      return true;
    });
    _onRangeChanged();
    if (_folder.view != null) {
      _stillTimer = _createTimer(kSidebarProductionStill, () {
        _stillTimer = null;
        _onStill();
      });
    }
  }

  void _evictRetentionLogged(Set<String> previousWindow) {
    final evictionTimer = PerfLog.enabled ? (Stopwatch()..start()) : null;
    final tilesBefore = _folder.tiles.length;
    final retainedBytes = _evictRetention();
    if (evictionTimer == null) return;
    evictionTimer.stop();
    final window = windowRanks.keys.toSet();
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

  /// Makes and stores the tile of [id] from its full-size payload [full]
  /// (queue-1/2 step 3 and queue 5). Holds its own reference to [full], so an
  /// eviction of the cached payload does not stop it. Completes when the tile
  /// is stored, on failure, or [kThumbnailShrinkFailFast] after the start (then
  /// reported transient; a later success still stores and reports settled).
  Future<void> makeThumbnail(String id, EncodedPayload full) {
    final holder = _folder;
    final forgetMark = holder.forgets[id] ?? 0;
    bool current() => identical(holder, _folder) && (holder.forgets[id] ?? 0) == forgetMark;

    final done = Completer<void>();
    var timedOut = false;
    _onThumbProducing(id);
    final failFast = _createTimer(kThumbnailShrinkFailFast, () {
      timedOut = true;
      _logFailure(id, TimeoutException('thumbnail not settled', kThumbnailShrinkFailFast));
      if (current()) _onThumbTransient(id);
      if (!done.isCompleted) done.complete();
    });
    Future.sync(() => _shrink(full)).then(
      (tile) {
        failFast.cancel();
        if (current()) {
          holder.tiles.putIfAbsent(id, () => tile);
          _evictRetention();
          _onThumbSettled(id);
          _tilesChanged.fire();
        }
        if (!done.isCompleted) done.complete();
      },
      onError: (Object e) {
        failFast.cancel();
        _logFailure(id, e);
        if (current()) {
          if (e is PayloadDecodeError) {
            _onBrokenPayload(id, full);
          } else if (!timedOut) {
            _onThumbTransient(id);
          }
        }
        if (!done.isCompleted) done.complete();
      },
    );
    _track(done.future);
    return done.future;
  }

  /// Queue-5 job: remakes a missing tile from the resident full-size payload.
  /// Never reads the original file; with no resident payload it does nothing.
  Future<void> recoverThumbnail(String id, {required bool Function() detached}) async {
    if (detached() || hasTile(id)) return;
    final full = _peekPayload(id);
    if (full is! EncodedPayload) return;
    await makeThumbnail(id, full);
  }

  /// Queue-4 job: decodes the tile of an on-screen row into the row image this
  /// store owns. The decode never touches the global ImageCache (TC-1486). A
  /// result that is no longer wanted (detached, row off screen, tile replaced,
  /// folder switched) is disposed on arrival.
  Future<void> decodeRowImage(String id, {required bool Function() detached}) async {
    final holder = _folder;
    final tile = holder.tiles[id];
    if (detached() || tile == null || rowImageReady(id) || !onScreenIds.contains(id)) return;
    final ui.Image image;
    try {
      final codec = await ui.instantiateImageCodec(tile.bytes);
      try {
        image = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } catch (e) {
      // The row stays a placeholder; the thumbnail state is unchanged.
      _logFailure(id, e);
      return;
    }
    final wanted = !detached() &&
        identical(holder, _folder) &&
        identical(holder.tiles[id], tile) &&
        !holder.rowImages.containsKey(id) &&
        onScreenIds.contains(id);
    if (!wanted) {
      image.dispose();
      return;
    }
    holder.rowImages[id] = image;
    _tilesChanged.fire();
  }

  /// The 100 ms still timer is armed: payload requests are about to follow.
  bool get stillArmed => _stillTimer?.isActive ?? false;

  /// Cancels the still timer (file reads are paused); the next range change
  /// re-arms it.
  void cancelStill() {
    _stillTimer?.cancel();
    _stillTimer = null;
  }

  /// Rename: each old id's tile and row image move to its new id (read all,
  /// then write, so a swap is safe). A thumbnail still being made for any
  /// involved id stores nothing.
  void remap(Map<String, String> oldToNew) {
    final tiles = {for (final old in oldToNew.keys) old: ?_folder.tiles[old]};
    final images = {
      for (final old in oldToNew.keys) old: ?_folder.rowImages.remove(old),
    };
    for (final id in {...oldToNew.keys, ...oldToNew.values}) {
      _folder.forgets[id] = (_folder.forgets[id] ?? 0) + 1;
      _folder.tiles.remove(id);
      _folder.rowImages.remove(id)?.dispose();
    }
    for (final MapEntry(key: old, value: next) in oldToNew.entries) {
      final tile = tiles[old];
      if (tile != null) _folder.tiles[next] = tile;
      final image = images[old];
      if (image != null) _folder.rowImages[next] = image;
    }
    _tilesChanged.fire();
  }

  /// Photos deleted, moved or renamed: drops their tiles and row images.
  /// Thumbnails still being made for them store nothing.
  void forget(Iterable<String> ids) {
    for (final id in ids) {
      _folder.forgets[id] = (_folder.forgets[id] ?? 0) + 1;
      _folder.tiles.remove(id);
      _folder.rowImages.remove(id)?.dispose();
    }
    _tilesChanged.fire();
  }

  /// Drops the non-window tile farthest from the current photo until the
  /// retention area fits [kSidebarThumbnailRetentionAreaByteBudget] (INV-25), reporting
  /// each evicted id. Returns the retained bytes.
  int _evictRetention() {
    final view = _folder.view;
    if (view == null) return 0;
    final window = windowRanks;
    final outside = [
      for (final id in _folder.tiles.keys)
        if (!window.containsKey(id)) id,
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
    final evicted = <String>[];
    for (final id in outside) {
      if (bytes <= kSidebarThumbnailRetentionAreaByteBudget) break;
      bytes -= _folder.tiles.remove(id)!.byteCost;
      _folder.rowImages.remove(id)?.dispose();
      evicted.add(id);
    }
    evicted.forEach(_onTileEvicted);
    return bytes;
  }

  /// One console line per sidebar failure; not user-facing UI.
  void _logFailure(String id, Object error) {
    final message = error.toString();
    debugPrint(
      'sidebar.thumb|id=$id|err=${error.runtimeType}|'
      'msg=${message.substring(0, message.length.clamp(0, 200))}',
    );
  }

  void _disposeRowImages() {
    for (final image in _folder.rowImages.values) {
      image.dispose();
    }
    _folder.rowImages.clear();
  }

  /// Folder switch: row images disposed, a fresh holder; late work writes
  /// nothing.
  void reset() {
    _stillTimer?.cancel();
    _stillTimer = null;
    _disposeRowImages();
    _folder = _FolderState();
    _tilesChanged.fire();
  }

  void dispose() {
    _stillTimer?.cancel();
    _stillTimer = null;
    _disposeRowImages();
    _folder = _FolderState();
    _tilesChanged.dispose();
  }
}

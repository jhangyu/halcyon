import 'dart:async';

import 'package:ceyx/ceyx.dart';
import 'package:flutter/foundation.dart';

import '../../models/photo_item.dart';
import '../../models/supported_photo_formats.dart';
import 'photo_source.dart' show SourceCost;
import 'lane_priority.dart' show laneRankForDistance;
import 'prefetch_scheduler.dart'
    show kFullResolutionBandAfter, kFullResolutionBandBefore;
import 'still_decode_service.dart' show isStillRoutePath;

/// THE ONE PREDICATE that decides which files the full-resolution viewer
/// shows through the native GPU display surface. Every caller --
/// [DisplaySurfaceBand] and, through it, the tier-2 scheduler's skip -- asks
/// this function.
///
/// Design (Halcyon README, "RAW format support and decode routing"): a file
/// with a usable embedded full-size preview, a JPEG, or any everyday format
/// shows through the tier-2 payload path. Only a file the RAW engine decodes
/// AND whose bytes request ends in `NativeImageNeedsRawDecode` (no embedded
/// preview reaches the viewport long edge) goes to the surface. That verdict
/// is [SourceCost.expensive], the same measurement the loader's preview floor
/// mirrors; [measureCost] supplies it (memoised by the caller).
Future<bool> viewsThroughDisplaySurface(
  String path, {
  required Future<SourceCost?> Function() measureCost,
}) async =>
    !isStillRoutePath(path) &&
    !SupportedPhotoFormats.isBitmapDecodePath(path) &&
    SupportedPhotoFormats.isDecodablePath(path) &&
    await measureCost() == SourceCost.expensive;

/// Answers [viewsThroughDisplaySurface] for [item].
typedef DisplaySurfaceVerdict = Future<bool> Function(PhotoItem item);

/// Allocates a display surface registered as a Flutter texture. Production
/// passes `() => CeyxDisplaySurface.create(1, 1)`; `decodeFile` resizes it to
/// the decoded extent (keeping its engine handle when the frame fits).
typedef DisplaySurfaceFactory = Future<CeyxDisplaySurface> Function();

/// The EXIF orientation (1..8) the decode kernel applies for [item].
typedef DisplayOrientationFor = Future<int> Function(PhotoItem item);

enum _EntryState { pending, decoding, ready, failed }

class _Entry {
  _Entry(this.item);

  final PhotoItem item;
  _EntryState state = _EntryState.pending;
  CeyxDisplaySurface? surface;

  /// Set when the entry left the band while its decode was in flight; the
  /// surface goes back to the spare set when that decode settles.
  bool evicted = false;
}

/// The full-resolution band (-1..+2, INVARIANTS INV-4) for files the viewer
/// shows through the native display surface: one surface per band slot,
/// decoded straight from the file on the GPU (no host pixels).
///
/// Decodes run one at a time, nearest to the selection first (the same
/// near-to-far order as [laneRankForDistance]). A slot that leaves the band
/// hands its surface to the spare set at once, or when its in-flight decode
/// settles; the next slot to decode takes a spare surface and redraws it in
/// place, and only creates one when no spare is left. The engine opens a GPU
/// image per registered surface handle and does not give all of it back on
/// unregister, so surfaces are registered once and reused: at most one per
/// band slot is ever created. A folder switch ([reset]) disposes every
/// surface, spares included.
class DisplaySurfaceBand extends ChangeNotifier {
  DisplaySurfaceBand({
    required this._createSurface,
    required this._orientationFor,
    required this._viewsThroughSurface,
    required this._onSettled,
  });

  final DisplaySurfaceFactory _createSurface;
  final DisplayOrientationFor _orientationFor;
  final DisplaySurfaceVerdict _viewsThroughSurface;

  /// Called whenever a verdict sweep or a decode settles, so a waiter on
  /// [isIdle] re-reads it.
  final VoidCallback _onSettled;

  /// Verdict sweeps started by [update] that have not settled yet.
  int _sweepsInFlight = 0;

  /// Whether no verdict sweep and no surface decode is running.
  bool get isIdle => _sweepsInFlight == 0 && !_pumping;

  /// Bumped by every [update]; a verdict sweep that finds a newer value when
  /// its measurements land is superseded and drops its result.
  int _updateSerial = 0;

  /// Band members in decode order (nearest first).
  final Map<String, _Entry> _entries = {};

  /// Surfaces no band slot holds, for the next slot that decodes.
  final List<CeyxDisplaySurface> _spare = [];
  bool _pumping = false;
  bool _disposed = false;

  /// Bumped by [reset]/[dispose]; a decode that settles under an older
  /// generation releases its surface instead of publishing it.
  int _generation = 0;

  /// The surface showing [id]'s decode, or null while it is not decoded yet,
  /// failed, or [id] is not a surface item in the band.
  CeyxDisplaySurface? readySurfaceFor(String id) {
    final entry = _entries[id];
    return entry != null && entry.state == _EntryState.ready
        ? entry.surface
        : null;
  }

  /// Whether [id] is a band member shown through a display surface (its
  /// full-resolution view never comes from the tier-2 path).
  bool covers(String id) => _entries.containsKey(id);

  /// Moves the band to [currentIndex] in [items]. Membership needs the
  /// per-file verdict (a content probe, memoised by the caller), so the band
  /// settles asynchronously.
  void update(List<PhotoItem> items, int currentIndex) {
    if (_disposed || items.isEmpty || currentIndex < 0) return;
    final start = (currentIndex - kFullResolutionBandBefore).clamp(
      0,
      items.length - 1,
    );
    final end = (currentIndex + kFullResolutionBandAfter).clamp(
      0,
      items.length - 1,
    );
    final serial = ++_updateSerial;
    _sweepsInFlight++;
    unawaited(
      _settle(serial, items, start, end, currentIndex).whenComplete(() {
        _sweepsInFlight--;
        _onSettled();
      }),
    );
  }

  Future<void> _settle(
    int serial,
    List<PhotoItem> items,
    int start,
    int end,
    int currentIndex,
  ) async {
    final verdicts = await Future.wait([
      for (var i = start; i <= end; i++)
        items[i].bestFileToLoad == null
            ? Future.value(false)
            : _viewsThroughSurface(items[i]),
    ]);
    if (serial != _updateSerial || _disposed) return;
    final members = <(int, PhotoItem)>[
      for (var i = start; i <= end; i++)
        if (verdicts[i - start])
          (laneRankForDistance(i - currentIndex), items[i]),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    final memberIds = {for (final m in members) m.$2.id};

    var changed = false;
    for (final id in _entries.keys.toList()) {
      if (memberIds.contains(id)) continue;
      changed |= _evict(_entries.remove(id)!);
    }
    // Rebuilt in rank order so the pump picks the nearest pending slot.
    final kept = Map<String, _Entry>.of(_entries);
    _entries.clear();
    for (final (_, item) in members) {
      _entries[item.id] = kept[item.id] ?? _Entry(item);
    }
    if (changed) notifyListeners();
    _pump();
  }

  /// Disposes every surface (folder switch); a surface still decoding is
  /// disposed when that decode settles.
  void reset() {
    _generation++;
    _updateSerial++;
    final hadReady = _entries.values.any((e) => e.state == _EntryState.ready);
    for (final entry in _entries.values) {
      _evict(entry);
    }
    _entries.clear();
    for (final surface in _spare) {
      unawaited(surface.dispose());
    }
    _spare.clear();
    if (hadReady) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    reset();
    super.dispose();
  }

  /// Returns true when a shown surface went away.
  bool _evict(_Entry entry) {
    final wasReady = entry.state == _EntryState.ready;
    if (entry.state == _EntryState.decoding) {
      entry.evicted = true;
    } else {
      // Not decoding: kept as a spare; [reset] disposes the spares right
      // after its evictions.
      _release(entry, _generation);
    }
    return wasReady;
  }

  /// Hands [entry]'s surface to the spare set, or disposes it once [reset]
  /// or [dispose] has run since the decode that holds it ([generation]).
  void _release(_Entry entry, int generation) {
    final surface = entry.surface;
    entry.surface = null;
    if (surface == null) return;
    if (generation == _generation && !_disposed) {
      _spare.add(surface);
    } else {
      unawaited(surface.dispose());
    }
  }

  void _pump() {
    if (_pumping || _disposed) return;
    final next = _entries.values
        .where((e) => e.state == _EntryState.pending)
        .firstOrNull;
    if (next == null) return;
    _pumping = true;
    unawaited(_decode(next, _generation));
  }

  Future<void> _decode(_Entry entry, int generation) async {
    entry.state = _EntryState.decoding;
    final path = entry.item.bestFileToLoad!.path;
    try {
      final surface = entry.surface ??= _spare.isNotEmpty
          ? _spare.removeLast()
          : await _createSurface();
      final exifOrientation = await _orientationFor(entry.item);
      // The slot left the band while the surface was being made: no decode
      // (it would grow the texture only for a photo no longer shown), and the
      // stale check below releases the surface.
      if (entry.evicted || generation != _generation || _disposed) {
        entry.state = _EntryState.failed;
      } else {
        await surface.decodeFile(path, exifOrientation: exifOrientation);
        entry.state = _EntryState.ready;
      }
    } catch (error) {
      // The viewer keeps the interim (thumbnail) display for this file, the
      // same outcome as a failed tier-2 upgrade; the failure is reported, and
      // not retried until the slot re-enters the band. App shutdown lands
      // here too (CeyxShutdownException), and the stale check below then
      // releases the surface.
      entry.state = _EntryState.failed;
      debugPrint('display surface decode failed for $path: $error');
    } finally {
      _pumping = false;
    }
    final stale = entry.evicted || generation != _generation || _disposed;
    if (stale || entry.state != _EntryState.ready) {
      _release(entry, generation);
    } else {
      notifyListeners();
    }
    _pump();
    _onSettled();
  }
}

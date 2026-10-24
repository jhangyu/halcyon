import 'dart:async';

import 'package:ceyx/ceyx.dart';
import 'package:flutter/foundation.dart';

import '../../models/photo_item.dart';
import '../../models/supported_photo_formats.dart';
import 'lane_priority.dart' show laneRankForDistance;
import 'prefetch_scheduler.dart'
    show kFullResolutionBandAfter, kFullResolutionBandBefore;
import 'still_decode_service.dart' show isStillRoutePath;

/// THE ONE PREDICATE that decides which files the full-resolution viewer shows
/// through the native GPU display surface (user ruling 2026-10-23 D9). Every
/// caller -- [DisplaySurfaceBand] and the tier-2 scheduler's skip -- asks this
/// function, so changing which files go to the surface is a one-line change.
///
/// Current choice: every file the RAW engine decodes, the same set
/// `full_decoder_dispatch.dart` routes to its RAW arm (not the still route,
/// not the bitmap route). Embedded JPEG previews of those files are therefore
/// not the full-size view any more; they still feed thumbnails and export.
bool viewsThroughDisplaySurface(String path) =>
    !isStillRoutePath(path) &&
    !SupportedPhotoFormats.isBitmapDecodePath(path) &&
    SupportedPhotoFormats.isDecodablePath(path);

/// Allocates a display surface registered as a Flutter texture. Production
/// passes `() => CeyxDisplaySurface.create(1, 1)`; `decodeFile` resizes it to
/// the decoded extent.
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
  /// surface is released when that decode settles.
  bool evicted = false;
}

/// The full-resolution band (-1..+2, INVARIANTS INV-4) for files the viewer
/// shows through the native display surface: one surface per band slot,
/// decoded straight from the file on the GPU (no host pixels).
///
/// Decodes run one at a time, nearest to the selection first (the same
/// near-to-far order as [laneRankForDistance]). A slot that leaves the band
/// releases its surface at once, or when its in-flight decode settles. A
/// folder switch ([reset]) releases every surface.
class DisplaySurfaceBand extends ChangeNotifier {
  DisplaySurfaceBand({
    required DisplaySurfaceFactory createSurface,
    required DisplayOrientationFor orientationFor,
  }) : _createSurface = createSurface,
       _orientationFor = orientationFor;

  final DisplaySurfaceFactory _createSurface;
  final DisplayOrientationFor _orientationFor;

  /// Band members in decode order (nearest first).
  final Map<String, _Entry> _entries = {};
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

  /// Moves the band to [currentIndex] in [items].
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
    final members = <(int, PhotoItem)>[
      for (var i = start; i <= end; i++)
        if (items[i].bestFileToLoad case final file?
            when viewsThroughDisplaySurface(file.path))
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

  /// Releases every surface (folder switch).
  void reset() {
    _generation++;
    final hadReady = _entries.values.any((e) => e.state == _EntryState.ready);
    for (final entry in _entries.values) {
      _evict(entry);
    }
    _entries.clear();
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
      _release(entry);
    }
    return wasReady;
  }

  void _release(_Entry entry) {
    final surface = entry.surface;
    entry.surface = null;
    if (surface != null) unawaited(surface.dispose());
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
      final surface = entry.surface ??= await _createSurface();
      await surface.decodeFile(
        path,
        exifOrientation: await _orientationFor(entry.item),
      );
      entry.state = _EntryState.ready;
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
      _release(entry);
    } else {
      notifyListeners();
    }
    _pump();
  }
}

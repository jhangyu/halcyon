import 'dart:async';

import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';

import '../../perf/perf_log.dart';
import 'photo_payload.dart';

/// Queue 3's output store: which id holds a full-size ImageCache entry, which
/// payload OBJECT that entry was decoded for, and whether its decode finished.
///
/// The maps are id-keyed, but the ImageCache entry they describe is keyed by
/// PAYLOAD OBJECT IDENTITY (`MemoryImage` is its own key). A payload that is
/// replaced or evicted and produced again is a new object, so readiness is
/// re-derived at read time against the CURRENT payload ([isReady]).
class TierTwoRegistry {
  TierTwoRegistry({
    required this._currentPayloadFor,
    this._onStateChanged,
  });

  /// The controller's current payload for an id (`PhotoPayloadCache.peek`).
  final SourcePayload? Function(String id) _currentPayloadFor;

  /// Fired for an id whenever [isReady] may have changed: a decode landing,
  /// and every [evict] that removed an entry (a failure evicts too). The
  /// consumer must not call back into this class's mutating API.
  final void Function(String id)? _onStateChanged;

  /// id -> the ImageCache key, which IS the provider.
  final Map<String, Object> _keys = {};

  /// id -> the payload object the entry under [_keys] was decoded for.
  final Map<String, SourcePayload> _sources = {};

  /// ids whose decode listener has fired for their registered payload.
  final Set<String> _readyIds = {};

  /// id -> the payload a publish was submitted for whose `obtainKey`
  /// registration has not landed yet. Compared with [identical].
  final Map<String, SourcePayload> _pendingEncoded = {};

  ImageCache get _imageCache => PaintingBinding.instance.imageCache;

  /// Residency: the ImageCache still holds [key] as pending, keepalive or
  /// live. `containsKey` alone misses LIVE entries (painted, LRU-dropped),
  /// which would buy a second texture for a displayed image.
  bool _isTracked(Object key) => _imageCache.statusForKey(key).tracked;

  int _displayedRedecodeCount = 0;

  /// Publishes that went ahead while the id's previous entry, for the SAME
  /// payload object, was still LIVE (being painted): each one is a second
  /// texture for a displayed image. Probe field `displayed_redecodes`.
  int get displayedRedecodeCount => _displayedRedecodeCount;

  void _countIfDisplayedRedecode(String id, SourcePayload payload) {
    final previous = _keys[id];
    if (previous != null &&
        identical(_sources[id], payload) &&
        _imageCache.statusForKey(previous).live) {
      _displayedRedecodeCount++;
    }
  }

  /// The decode for [id] COMPLETED and its entry is still resident for the
  /// item's CURRENT payload. Both terms are required: `containsKey` is true
  /// for a PENDING entry the instant a decode starts, and a finished entry may
  /// belong to a payload since replaced.
  bool isReady(String id) {
    if (!_readyIds.contains(id)) return false;
    final key = _keys[id];
    if (key == null) return false;
    final decodedFor = _sources[id];
    final current = _currentPayloadFor(id);
    if (decodedFor == null || !identical(decodedFor, current)) return false;
    return _isTracked(key);
  }

  /// The registered provider for [id] when [isReady]; resolving it is a plain
  /// cache hit because the provider IS the registered key.
  ImageProvider? fullResProviderFor(String id) {
    if (!isReady(id)) return null;
    final key = _keys[id];
    return key is ImageProvider<Object> ? key : null;
  }

  /// The raw ImageCache key registered for [id], or null.
  Object? keyFor(String id) => _keys[id];

  /// The ids that currently hold a full-size ImageCache entry. A copy.
  Set<String> get keyIds => _keys.keys.toSet();

  /// Resolves [provider] for [payload] and registers it as [id]'s entry.
  ///
  /// ORDER IS BEHAVIOUR: resolve + addListener first, the key recorded when
  /// `obtainKey` completes, so [isReady] never flips before the decode lands.
  void _publish(
    String id,
    SourcePayload payload,
    ImageProvider provider, {
    required void Function() onLoaded,
    required void Function() onFailed,
  }) {
    _countIfDisplayedRedecode(id, payload);
    _pendingEncoded[id] = payload;
    PerfLog.log('publish|id=$id|path=queue3');
    // Still this publish's entry: an [evict], [retainOnly] or [remap] that
    // ran while the decode was in flight makes a late landing mark nothing.
    bool current() =>
        identical(_pendingEncoded[id], payload) ||
        identical(_sources[id], payload);
    var failed = false;
    final stream = provider.resolve(const ImageConfiguration());
    late ImageStreamListener listener;
    listener = ImageStreamListener(
      (image, synchronousCall) {
        stream.removeListener(listener);
        // The SDK hands each listener its OWN clone; the listener owns it.
        image.dispose();
        if (current()) {
          _readyIds.add(id);
          _onStateChanged?.call(id);
        }
        onLoaded();
      },
      onError: (error, stackTrace) {
        stream.removeListener(listener);
        failed = true;
        final mine = current();
        // ImageCache never drops an errored PENDING entry by itself.
        if (mine) evict(id);
        onFailed();
      },
    );
    stream.addListener(listener);
    provider.obtainKey(const ImageConfiguration()).then((key) {
      // Failed, or evicted while this obtainKey was pending: registering now
      // would orphan an entry nothing evicts.
      if (failed || !identical(_pendingEncoded[id], payload)) {
        if (identical(_pendingEncoded[id], payload)) _pendingEncoded.remove(id);
        _imageCache.evict(key);
        return;
      }
      // A previous entry for [id] belongs to a replaced key: evict it before
      // the overwrite, or it becomes unreachable.
      final previousKey = _keys[id];
      if (previousKey != null && previousKey != key) {
        _imageCache.evict(previousKey);
      }
      _keys[id] = key;
      _sources[id] = payload;
      _pendingEncoded.remove(id);
    });
  }

  /// Queue-3 job body: resolves [providerFor] of [id]'s current payload into
  /// the ImageCache and registers it. Completes when the image stream
  /// delivers a frame or an error. Returns at once for no payload, a payload
  /// that is not encoded, a detached job, or a payload already registered or
  /// in flight. A stream error evicts the entry and calls [onBrokenPayload]
  /// with the payload that failed; the receiver drops that payload, so the
  /// same broken object is never displayed again.
  Future<void> display(
    String id, {
    required bool Function() detached,
    required ImageProvider Function(EncodedPayload p) providerFor,
    required void Function(String id, EncodedPayload payload) onBrokenPayload,
  }) {
    final payload = _currentPayloadFor(id);
    if (detached() || payload is! EncodedPayload) return Future.value();
    final registeredKey = _keys[id];
    final landedOrInFlight = identical(_pendingEncoded[id], payload) ||
        (identical(_sources[id], payload) &&
            registeredKey != null &&
            _isTracked(registeredKey));
    if (landedOrInFlight) return Future.value();
    final done = Completer<void>();
    _publish(
      id,
      payload,
      providerFor(payload),
      onLoaded: () {
        if (!done.isCompleted) done.complete();
      },
      onFailed: () {
        onBrokenPayload(id, payload);
        if (!done.isCompleted) done.complete();
      },
    );
    return done.future;
  }

  /// Evicts every registered or in-flight id outside [band], then schedules a
  /// frame so a painted leaver's live reference can drop.
  void retainOnly(Set<String> band) {
    final leavers = [
      for (final id in {..._keys.keys, ..._pendingEncoded.keys})
        if (!band.contains(id)) id,
    ];
    if (leavers.isEmpty) return;
    leavers.forEach(evict);
    final binding = SchedulerBinding.instance;
    if (!binding.hasScheduledFrame) binding.scheduleFrame();
  }

  /// Rename: each old id's LANDED entry moves to its new id with no decode
  /// (read all, then write, so a swap is safe). An entry still decoding is
  /// evicted instead: its listener belongs to the old id.
  void remap(Map<String, String> oldToNew) {
    final moving = <String, (Object, SourcePayload)>{
      for (final old in oldToNew.keys)
        if (_readyIds.contains(old) &&
            _keys[old] != null &&
            _sources[old] != null)
          old: (_keys[old]!, _sources[old]!),
    };
    final involved = {...oldToNew.keys, ...oldToNew.values};
    for (final id in involved) {
      if (moving.containsKey(id)) {
        _keys.remove(id);
        _sources.remove(id);
        _readyIds.remove(id);
        _pendingEncoded.remove(id);
      } else {
        evict(id);
      }
    }
    for (final MapEntry(key: old, value: next) in oldToNew.entries) {
      final entry = moving[old];
      if (entry == null) continue;
      _keys[next] = entry.$1;
      _sources[next] = entry.$2;
      _readyIds.add(next);
    }
    for (final id in involved) {
      _onStateChanged?.call(id);
    }
  }

  /// Removes [id]'s bookkeeping and evicts its ImageCache entry, then reports
  /// the change. Never touches the payload cache.
  void evict(String id) {
    final key = _keys.remove(id);
    _sources.remove(id);
    final wasReady = _readyIds.remove(id);
    _pendingEncoded.remove(id);
    if (key != null) _imageCache.evict(key);
    if (key != null || wasReady) _onStateChanged?.call(id);
  }

  /// Folder switch and dispose: evicts every entry and drops all bookkeeping.
  void clear() {
    for (final key in _keys.values) {
      _imageCache.evict(key);
    }
    _keys.clear();
    _sources.clear();
    _readyIds.clear();
    _pendingEncoded.clear();
  }
}

import 'package:flutter/foundation.dart';

/// One payload axis of one photo (full-size or thumbnail).
///
/// `present` is never stored: [PhotoStates] derives it from the container
/// that holds the payload, so an eviction turns the axis back to `none`
/// without a write here.
enum PayloadAxis { none, producing, present, failedTransient, failedPermanent }

/// What a view observes for one photo.
@immutable
class PhotoState {
  const PhotoState(this.full, this.thumb, this.displayReady);

  final PayloadAxis full;
  final PayloadAxis thumb;

  /// The queue-3 full-size image is resident for this photo.
  final bool displayReady;

  @override
  bool operator ==(Object other) =>
      other is PhotoState &&
      other.full == full &&
      other.thumb == thumb &&
      other.displayReady == displayReady;

  @override
  int get hashCode => Object.hash(full, thumb, displayReady);

  @override
  String toString() =>
      'PhotoState(full: ${full.name}, thumb: ${thumb.name}, '
      'displayReady: $displayReady)';
}

/// Per-photo payload state of the current folder: two independent axes
/// (full-size, thumbnail) plus the broken-payload remake rule.
///
/// Only the markers that no container can answer are stored here
/// (producing, failed). Retry happens only through [forgetTransient], which
/// only the queue router calls on a trigger event: no timer, no counter.
class PhotoStates {
  PhotoStates({
    required this._fullPresent,
    required this._thumbPresent,
    required this._displayReady,
  });

  final bool Function(String id) _fullPresent;
  final bool Function(String id) _thumbPresent;
  final bool Function(String id) _displayReady;

  final Map<String, PayloadAxis> _full = {};
  final Map<String, PayloadAxis> _thumb = {};

  /// Ids whose stored payload JPEG was reported undecodable once.
  final Set<String> _brokenReported = {};

  /// Ids whose next queue-1/2 job must skip the loader and use the full
  /// decoder (the remake after a broken payload).
  final Set<String> _remake = {};

  final Map<String, ValueNotifier<PhotoState>> _listenables = {};

  PayloadAxis full(String id) =>
      _fullPresent(id) ? PayloadAxis.present : (_full[id] ?? PayloadAxis.none);

  PayloadAxis thumb(String id) => _thumbPresent(id)
      ? PayloadAxis.present
      : (_thumb[id] ?? PayloadAxis.none);

  void markProducing(String id, {bool full = false, bool thumb = false}) =>
      _set(id, PayloadAxis.producing, full: full, thumb: thumb);

  /// Clears the producing marker after the payload is stored (or the step
  /// ended without a result). A failed marker is left alone.
  void markSettled(String id, {bool full = false, bool thumb = false}) {
    if (full && _full[id] == PayloadAxis.producing) _full.remove(id);
    if (thumb && _thumb[id] == PayloadAxis.producing) _thumb.remove(id);
    if (full) _remake.remove(id);
    _notify(id);
  }

  void markTransient(String id, {bool full = false, bool thumb = false}) =>
      _set(id, PayloadAxis.failedTransient, full: full, thumb: thumb);

  /// The file itself is unreadable: both axes, terminal until [clear].
  void markUnreadable(String id) {
    _remake.remove(id);
    _set(id, PayloadAxis.failedPermanent, full: true, thumb: true);
  }

  /// A stored payload JPEG could not be decoded. Returns true on the first
  /// report (the caller remakes it once from the original with the full
  /// decoder), false when it was already remade.
  bool markBrokenPayload(String id) {
    if (!_brokenReported.add(id)) return false;
    _remake.add(id);
    return true;
  }

  bool remakeWithFullDecoder(String id) => _remake.contains(id);

  /// failedTransient → none on both axes. Called only by the queue router
  /// when a trigger event touches [ids].
  void forgetTransient(Iterable<String> ids) {
    for (final id in ids) {
      final hadFull = _full[id] == PayloadAxis.failedTransient;
      final hadThumb = _thumb[id] == PayloadAxis.failedTransient;
      if (hadFull) _full.remove(id);
      if (hadThumb) _thumb.remove(id);
      if (hadFull || hadThumb) _notify(id);
    }
  }

  /// File delete / move / rename: forgets every marker of [ids].
  void remove(Iterable<String> ids) {
    for (final id in ids) {
      _full.remove(id);
      _thumb.remove(id);
      _brokenReported.remove(id);
      _remake.remove(id);
      _notify(id);
      // ponytail: a listener held by a widget of a removed photo keeps its
      // last value and gets no more updates; the widget is rebuilt for the
      // new list anyway.
      _listenables.remove(id);
    }
  }

  /// Rename: each old id's failure markers and remake rule move to its new
  /// id (read all, then write, so a swap is safe); ids only on the old side
  /// end empty. A producing marker is dropped: its job was detached.
  void remap(Map<String, String> oldToNew) {
    final full = {for (final old in oldToNew.keys) old: _full[old]};
    final thumb = {for (final old in oldToNew.keys) old: _thumb[old]};
    final broken = oldToNew.keys.where(_brokenReported.contains).toSet();
    final remake = oldToNew.keys.where(_remake.contains).toSet();
    remove({...oldToNew.keys, ...oldToNew.values});
    for (final MapEntry(key: old, value: next) in oldToNew.entries) {
      final f = full[old];
      final t = thumb[old];
      if (f != null && f != PayloadAxis.producing) _full[next] = f;
      if (t != null && t != PayloadAxis.producing) _thumb[next] = t;
      if (broken.contains(old)) _brokenReported.add(next);
      if (remake.contains(old)) _remake.add(next);
    }
  }

  /// Folder switch: forgets everything.
  void clear() => remove({
    ..._listenables.keys,
    ..._full.keys,
    ..._thumb.keys,
    ..._brokenReported,
  });

  ValueListenable<PhotoState> listenable(String id) =>
      _listenables.putIfAbsent(id, () => ValueNotifier(_stateOf(id)));

  /// The payload cache, tile store or full-size registry changed for [id].
  void changed(String id) => _notify(id);

  PhotoState _stateOf(String id) =>
      PhotoState(full(id), thumb(id), _displayReady(id));

  void _set(
    String id,
    PayloadAxis value, {
    required bool full,
    required bool thumb,
  }) {
    if (full) _full[id] = value;
    if (thumb) _thumb[id] = value;
    _notify(id);
  }

  void _notify(String id) {
    final listenable = _listenables[id];
    if (listenable != null) listenable.value = _stateOf(id);
  }
}

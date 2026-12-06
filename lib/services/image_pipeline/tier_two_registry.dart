import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';

import '../../perf/perf_log.dart'; // PERF-INSTRUMENTATION (D1 round-2 additions)
import 'photo_payload.dart';
import 'raw_full_res_image.dart';

/// Owns the TIER-2 (full size) ImageCache bookkeeping that used to live inline
/// in [ImagePreloadController]: which id currently holds a tier-2 entry, which
/// payload OBJECT that entry was decoded for, whether its decode has actually
/// finished, and whether a full-resolution upgrade already failed for that same
/// payload object.
///
/// It owns state and nothing else. Scheduling -- the +/-2 window, the 250ms
/// navigation debounce, the sequential decode queue -- stays in the controller,
/// because those need the payload cache, the scheduler and the photo source,
/// while everything here is answerable from four containers and one lookup.
///
/// These maps are id-keyed, but the ImageCache entry they describe is keyed by
/// PAYLOAD OBJECT IDENTITY. When an item leaves the retention window and later
/// returns, it gets a NEW payload, so a stale id-keyed "ready" flag would point
/// at an ImageCache entry for a payload that is no longer current -- readiness
/// must be re-derived at read time against the CURRENT payload (round-2 review
/// BLOCKER 1). That re-derivation is [isReady], and after this extraction it is
/// the ONLY place the four terms of the conjunction exist.
class TierTwoRegistry {
  TierTwoRegistry({
    required this._currentPayloadFor,
    this._onStateChanged,
  });

  /// The controller's CURRENT payload for an id -- bound to
  /// `PhotoPayloadCache.peek`. Injected rather than holding the cache itself,
  /// so retention stays single-owned and a unit test can drive the BLOCKER-1
  /// stale-payload scenario by swapping one closure.
  final SourcePayload? Function(String id) _currentPayloadFor;

  /// Fired for [id] whenever [isReady] may have changed for it: a decode
  /// listener LANDING (both publish paths, after `notifyLoaded`), and every
  /// [evict] that removed a registered entry -- which is also how both
  /// FAILURE exits (decode error, cache refusal) report, since each evicts.
  ///
  /// THE per-item readiness exit (2026-10-04, memory.md AD-072). The view
  /// repaints only when the selected item's notifier ticks, and before this
  /// exit a landing reached the notifier only if its publish happened to carry
  /// a wrapped window-wide callback -- a landing from the payload-completion
  /// path carried a no-op, so the viewer stayed on its interim display forever
  /// (the double-skip defect). The controller answers by RE-DERIVING the item's
  /// state from the containers, so this carries no stage of its own and cannot
  /// disagree with [isReady].
  ///
  /// Synchronous and side-effect-free towards this class: the consumer must
  /// not call back into the registry's mutating API.
  final void Function(String id)? _onStateChanged;

  /// id -> the ImageCache key, which for every tier-2 kind IS the provider
  /// itself (`MemoryImage` is its own key; `RawFullResImage.obtainKey` returns
  /// `this`).
  final Map<String, Object> _keys = {};

  /// id -> the payload object the entry under [_keys] was decoded for.
  final Map<String, SourcePayload> _sources = {};

  /// ids whose decode listener has actually fired.
  final Set<String> _readyIds = {};

  /// Full-resolution upgrade failures, remembered PER PAYLOAD OBJECT (design
  /// §2.5). A RAW whose full-res decode failed keeps its interim display and is
  /// NOT a permanent miss -- that set means "no payload could be produced at
  /// all", and writing to it here would turn a failed upgrade into an
  /// "unreadable" error screen for an item that is on screen and fine.
  ///
  /// Keyed by the PAYLOAD OBJECT (value: the id it failed for), so the memo
  /// dies naturally when the payload is replaced and the upgrade may be tried
  /// once more. Without it, every 250ms settle would re-run a 61-406ms FFI
  /// decode that just failed.
  ///
  /// An [Expando], not a map holding the payload: a failed payload is several
  /// MB, and a strong reference here would keep it alive after the payload
  /// cache evicted it, until the next folder switch (INVARIANTS.md INV-1/2).
  /// Same pattern as `DeferredFullSizeEncoder._attempted`. Not final: [clear]
  /// replaces it, since an [Expando] cannot be emptied.
  Expando<String> _fullResFailures = Expando<String>('fullResFailure');

  /// [publishEncoded] decode failures (a corrupt embedded JPEG), per payload
  /// object like [_fullResFailures] and dying with the payload the same way.
  /// SEPARATE from it on purpose: an encoded failure does not end the item's
  /// full-resolution chances -- the scheduler routes it to the file-decode
  /// fallback, whose own failure then lands in [_fullResFailures]. One shared
  /// memo would make that fallback look already-failed and never run.
  Expando<String> _encodedFailures = Expando<String>('encodedFailure');

  /// id -> the payload a [publishEncoded] call has been SUBMITTED for but
  /// whose async `obtainKey().then(...)` registration has not landed yet.
  /// Content-version dedupe (batch-A #3): [_sources] alone cannot catch a
  /// second `publishEncoded` call for the SAME (id, payload-object) pair
  /// that arrives WHILE the first one's registration is still in flight,
  /// because [_sources] is only written inside that `.then`. This map closes
  /// that window. Compared with [identical], never a hash of the payload
  /// bytes -- content-version here is payload OBJECT IDENTITY, matching how
  /// every other per-payload memo in this class already works ([_sources],
  /// [_fullResFailures]); hashing multi-MB buffers on the UI isolate would be
  /// its own perf regression.
  final Map<String, SourcePayload> _pendingEncoded = {};

  ImageCache get _imageCache => PaintingBinding.instance.imageCache;

  /// Residency, the one definition every predicate below uses: the ImageCache
  /// still holds [key] as PENDING, KEEPALIVE or LIVE.
  ///
  /// `ImageCache.containsKey` sees only the first two. An entry the cache's
  /// LRU dropped while a widget still paints it stays LIVE: it is in memory,
  /// and resolving its provider is a cache hit through the live branch. A
  /// containsKey-only answer called that image absent, so the sweep decoded
  /// it again into a SECOND texture (memory-reclamation campaign M2.1,
  /// tmp/memprofile/i3/findings.md). Registry-initiated evictions use
  /// `ImageCache.evict` with its default `includeLive: true`, so they still
  /// make a key untracked at once.
  bool _isTracked(Object key) => _imageCache.statusForKey(key).tracked;

  /// Whether a full-size decode this registry started has neither landed nor
  /// failed yet: a submitted encoded publish whose key is not registered, or a
  /// registered entry whose decode listener has not fired. Both exits (landing
  /// and every failure, which evicts) end it.
  bool get hasPendingDecode =>
      _pendingEncoded.isNotEmpty ||
      _keys.keys.any((id) => !_readyIds.contains(id));

  int _displayedRedecodeCount = 0;

  /// Publishes that went ahead while the id's previous entry, for the SAME
  /// payload object, was still LIVE (being painted): each one is a second
  /// texture for a displayed image. D5 probe field `displayed_redecodes`.
  int get displayedRedecodeCount => _displayedRedecodeCount;

  void _countIfDisplayedRedecode(String id, SourcePayload payload) {
    final previous = _keys[id];
    if (previous != null &&
        identical(_sources[id], payload) &&
        _imageCache.statusForKey(previous).live) {
      _displayedRedecodeCount++;
    }
  }

  /// Whether the full-size (tier-2) decode for [id] has COMPLETED and the
  /// resulting ImageCache entry is still resident **for the item's current
  /// payload**. A conjunction of two independent facts, both required
  /// (round-2 review BLOCKER 1 and BLOCKER 3 each came from having only one):
  ///   1. `_readyIds.contains(id)` -- the decode listener's onImage callback
  ///      fired, i.e. the decode actually finished. Without this,
  ///      `ImageCache.containsKey` returns true for a PENDING entry too
  ///      (SDK image_cache.dart: `_pendingImages[key] != null ||
  ///      _cache[key] != null`), and `MemoryImage.obtainKey` resolves
  ///      synchronously right after `resolve()` inserts the pending entry --
  ///      so a containsKey-only check flips true the instant a ~124ms
  ///      full-frame decode STARTS, not when it lands (BLOCKER 3).
  ///   2. `identical(decodedFor, current)` + residency (`_isTracked`) -- the finished
  ///      entry is still the one for the CURRENT payload and is still resident,
  ///      not stale bookkeeping for a payload since replaced (BLOCKER 1).
  ///      `_isTracked` is `containsKey` plus LIVE entries (M2.1).
  ///
  /// Both kinds of payload go through this same conjunction. The pixel kind
  /// used to get its own early return, which meant loosening exactly the terms
  /// that keep those two blockers dead (design §4, invariant I3).
  bool isReady(String id) {
    if (!_readyIds.contains(id)) return false;
    final key = _keys[id];
    if (key == null) return false;
    final decodedFor = _sources[id];
    final current = _currentPayloadFor(id);
    if (decodedFor == null || !identical(decodedFor, current)) return false;
    return _isTracked(key);
  }

  /// The full-resolution tier-2 provider for [id], for EITHER tier-2 family
  /// (pixel-backed [RawFullResImage] or encoded-payload `MemoryImage`), or
  /// null when there is no resident full-resolution entry for the item's
  /// current payload.
  ///
  /// This must NOT be rebuilt at the display site: every tier-2 key IS its own
  /// provider (`RawFullResImage.obtainKey` returns `this`; `MemoryImage` is its
  /// own key), so the object handed out here is the very object registered as
  /// the ImageCache key. Resolving it while [isReady] is true is a plain cache
  /// hit -- `loadImage` is never reached, so [RawFullResImage]'s one-shot
  /// nature is never exercised on the display path (design §2.3).
  ///
  /// Root cause note (2026-08-30): this used to filter with
  /// `key is RawFullResImage`, which silently dropped the entire encoded
  /// payload family -- see docs/logs/2026-08-30/tier2-rootcause.md.
  ImageProvider? fullResProviderFor(String id) {
    if (!isReady(id)) return null;
    return providerFor(id);
  }

  /// The tier-2 provider currently registered for [id] -- a [RawFullResImage]
  /// for a pixel-backed item, the encoded path's own provider otherwise -- or
  /// null when the item has no tier-2 entry.
  ///
  /// Every tier-2 key here IS its own provider, so this is a read of the
  /// existing bookkeeping and not a second registry.
  ImageProvider<Object>? providerFor(String id) {
    final key = _keys[id];
    return key is ImageProvider<Object> ? key : null;
  }

  /// The raw ImageCache KEY registered for [id], or null when there is none.
  ///
  /// Unlike [providerFor] this does not require the key to be an
  /// [ImageProvider]; its caller only asks whether an entry is registered.
  Object? keyFor(String id) => _keys[id];

  /// The ids that currently hold a tier-2 ImageCache entry, both payload kinds.
  /// The dual-window property under test is exactly "this set == the +/-2 band"
  /// (AC-M5-2). Returns a copy: no internal container leaves this class.
  Set<String> get keyIds => _keys.keys.toSet();

  /// True when [id] already has a tier-2 entry registered for exactly this
  /// payload object. Deliberately not [isReady]: this is checked to decide
  /// whether to spend an FFI decode, and the entry may still be a few
  /// microseconds away from its listener firing (the ready flag is set by the
  /// stream listener; the registration in [publishFullRes] is synchronous).
  /// Asking the ready flag here would buy a second decode for an upgrade
  /// already in hand, which is exactly what AC-M5-4's "exactly ONE decoder
  /// call" forbids.
  ///
  /// Deliberately NOT filtered by `_keys[id] is RawFullResImage` (F6,
  /// docs/logs/2026-09-02/arch-review-defect-family.md): every caller only
  /// ever asks this for a payload that, once landed, is registered through
  /// [publishFullRes] -- so an id/payload match already implies the entry is
  /// the full-res one. The provider-type filter added nothing but a
  /// G-024-shaped trap: a future caller passing a payload whose _sources
  /// entry is identical but whose _keys entry is momentarily an encoded
  /// provider (a publishEncoded/publishFullRes race, see [publishEncoded])
  /// would get a false negative here and pay for a redundant decode instead
  /// of recognizing the entry already in hand.
  ///
  /// RESIDENCY (2026-09-11, docs/logs/2026-09-11/wp5-registry-stuck-diagnosis.txt):
  /// identity alone is not enough, for exactly the reason [publishEncoded]'s
  /// `stillResident` already documents on the encoded path (:190-209, TC-923).
  /// The ImageCache can evict this entry under LRU pressure WITHOUT telling
  /// the registry: `_sources[id]` still holds the same payload object while
  /// the entry itself is gone. With an identity-only answer here,
  /// [publishFullRes]'s first-writer-wins guard swallowed every recovery
  /// publish for that payload FOREVER (nothing clears `_sources` but an
  /// [evict] or a payload replacement), stranding the item on its blurry
  /// interim display until it left the retention window and came back with a
  /// NEW payload object -- user-visible as "stays blurry until I navigate
  /// away and back", and confirmed by the user's own recovery signature.
  ///
  /// `_isTracked`, not [isReady]: a publish whose decode listener has not
  /// fired yet is still genuinely in hand (it is true for a pending entry
  /// too), and answering false there would buy exactly the second
  /// decode AC-M5-4 forbids. `_isTracked` is `containsKey` plus LIVE entries
  /// (M2.1).
  bool hasFullResEntryFor(String id, SourcePayload payload) {
    if (!identical(_sources[id], payload)) return false;
    final key = _keys[id];
    return key != null && _isTracked(key);
  }

  /// True when a full-resolution upgrade already failed for THIS payload
  /// object. Compared with [identical], so the memo dies with the payload.
  bool hasFullResFailure(String id, SourcePayload payload) =>
      _fullResFailures[payload] == id;

  /// True when decoding THIS encoded payload's bytes already failed.
  bool hasEncodedFailure(String id, SourcePayload payload) =>
      _encodedFailures[payload] == id;

  /// Registers [provider] (already built by the controller's
  /// `_fullSizeProviderForPayload`, so the payload -> provider mapping stays
  /// in one place) as [id]'s tier-2 entry.
  ///
  /// ORDERING IS BEHAVIOUR: resolve + addListener happen FIRST, and the key and
  /// source are recorded only when `obtainKey` completes. Making the
  /// registration synchronous would let [isReady] flip earlier than it does
  /// today -- the exact direction BLOCKER 3 guards.
  void publishEncoded(
    String id,
    SourcePayload payload,
    ImageProvider provider,
    VoidCallback notifyLoaded, {
    VoidCallback? onFailed,
  }) {
    // PUBLISH DEDUPE (batch-A #3, docs/logs/2026-09-04/remediation-round-
    // contract.md AC4): a repeat publish for the SAME id and the SAME
    // payload object -- i.e. no new content-version -- is a redundant
    // re-publish IF the earlier one is still in flight ([_pendingEncoded])
    // or still RESIDENT ([_sources] match AND the ImageCache key is still
    // present). Dropped silently (one log line only). A NEW payload object
    // for the same id (a re-encode landing) is
    // a different identity and always proceeds.
    //
    // round-2 review BLOCKER-1: an earlier version dropped whenever
    // `identical(_sources[id], payload)`, with no residency check at all.
    // ImageCache can evict this entry (LRU pressure) WITHOUT telling the
    // registry -- `_sources[id]` still holds the same payload object, but
    // the entry is gone. The window sweep's recovery path re-submits that
    // SAME object to re-populate the cache, and an identity-only guard
    // dropped that recovery publish PERMANENTLY (nothing ever clears
    // `_sources`), stranding the item on its interim display forever.
    //
    // round-2 review re-review (S1): residency is checked with
    // `_isTracked`, NOT [isReady]. [isReady] additionally
    // requires the decode LISTENER to have fired, so it is false for the
    // whole window between "registration landed" and "decode completed" --
    // during which the entry is still genuinely resident (containsKey is
    // true for a pending entry, same fact BLOCKER 3 documents on [isReady]
    // itself). Using [isReady] here would have let a same-payload resubmit
    // through mid-decode, buying a second redundant pending registration for
    // an upgrade already in flight. `_isTracked` closes that window while
    // still going false -- and so still allowing recovery -- once the entry
    // is actually evicted. `_isTracked` is `containsKey` plus LIVE entries
    // (M2.1).
    final registeredKey = _keys[id];
    final stillResident = identical(_sources[id], payload) &&
        registeredKey != null &&
        _isTracked(registeredKey);
    if (identical(_pendingEncoded[id], payload) ||
        stillResident ||
        hasEncodedFailure(id, payload)) {
      PerfLog.log('publish|id=$id|path=publishEncoded|dup_dropped=1');
      return;
    }
    _countIfDisplayedRedecode(id, payload);
    _pendingEncoded[id] = payload;
    // PERF-INSTRUMENTATION (D1 AC3 marker, H2): pacing for this path is now
    // decided by the caller (TierTwoScheduler._publishEncodedOrDiscard),
    // which already emits its own submit|...|paced= line before reaching
    // here -- this line only marks that the publish was NOT deduped.
    PerfLog.log('publish|id=$id|path=publishEncoded');
    final stream = provider.resolve(const ImageConfiguration());
    late ImageStreamListener listener;
    listener = ImageStreamListener((image, synchronousCall) {
      stream.removeListener(listener);
      // R7 (l1l2): the SDK hands each listener its OWN clone; the listener owns it.
      image.dispose();
      _readyIds.add(id);
      notifyLoaded();
      _onStateChanged?.call(id);
    }, onError: (error, stackTrace) {
      // The memo dies with the payload, so the next settle does not re-buy a
      // decode that just failed ([_encodedFailures]).
      stream.removeListener(listener);
      _encodedFailures[payload] = id;
      // ImageCache never drops an errored PENDING entry by itself, and a
      // still-tracked key reads as "entry in hand" ([hasFullResEntryFor]) --
      // which would block the file fallback and make [publishFullRes]
      // discard its result. Evict it, same as [publishFullRes]'s onError.
      if (identical(_sources[id], payload)) evict(id);
      onFailed?.call();
    });
    stream.addListener(listener);
    provider.obtainKey(const ImageConfiguration()).then((key) {
      // The decode already failed before an async obtainKey landed: drop the
      // dead entry instead of registering it.
      if (hasEncodedFailure(id, payload)) {
        if (identical(_pendingEncoded[id], payload)) _pendingEncoded.remove(id);
        _imageCache.evict(key);
        return;
      }
      // [evict] ran while this obtainKey was pending (the id left the band):
      // registering now would orphan an entry nothing evicts.
      if (!identical(_pendingEncoded[id], payload)) {
        _imageCache.evict(key);
        return;
      }
      // Same orphan-leak fix as [publishFullRes]'s pre-overwrite evict (F6):
      // whatever entry is currently registered for [id] belongs to a
      // DIFFERENT, since-replaced key (this obtainKey future is the only
      // writer that reaches this line for this id/payload pair), so it must
      // be evicted from the ImageCache before `_keys[id]` is overwritten --
      // otherwise the old entry becomes unreachable and un-evictable.
      final previousKey = _keys[id];
      if (previousKey != null && previousKey != key) {
        _imageCache.evict(previousKey);
      }
      _keys[id] = key;
      _sources[id] = payload;
      if (identical(_pendingEncoded[id], payload)) {
        _pendingEncoded.remove(id);
      }
    });
  }

  /// Hands ownership of [image] to the ImageCache and keeps NO reference to it
  /// (invariant I5 stays dissolved -- nothing here owns a ~50MB handle).
  /// Registration is synchronous and happens BEFORE the resolve, so a
  /// concurrent decision to upgrade sees the entry immediately. This is the
  /// OPPOSITE ordering to [publishEncoded], and both are deliberate.
  void publishFullRes(
    String id,
    SourcePayload payload,
    ui.Image image,
    VoidCallback notifyLoaded, {
    // PERF-INSTRUMENTATION (D1 round-2, H2): which caller produced this
    // publish -- 'upgrade' (catch-up FFI decode) or 'piggyback' (rides the
    // payload decode that just ran). Optional with a default so every
    // existing call site (including tests) keeps compiling unchanged; the
    // two real production callers in tier_two_scheduler.dart pass it
    // explicitly.
    String source = 'publishFullRes',
  }) {
    // FIRST WRITER WINS (verdict 2026-08-30 fix B). Every caller checks
    // `hasFullResEntryFor` BEFORE its decode await, and the post-await
    // re-checks validate window membership and payload identity but not entry
    // EXISTENCE -- so a piggyback publish landing during an upgrade decode is
    // invisible to that upgrade. The loser used to overwrite `_keys[id]`,
    // orphaning a full-resolution ui.Image that nothing could evict or
    // dispose. This guard is synchronous and sits in the single funnel every
    // publisher passes through, so it also covers callers that do not exist
    // yet.
    if (hasFullResEntryFor(id, payload)) {
      image.dispose();
      // No notifyLoaded: the winning entry's own listener owns that.
      return;
    }
    // PERF-INSTRUMENTATION (D1 AC3 marker): only the WINNING writer reaches
    // here, so this is the actual publish, not merely an attempt.
    _countIfDisplayedRedecode(id, payload);
    PerfLog.log('publish|id=$id|path=$source');
    // Any entry still here is for a DIFFERENT (replaced) payload. Evicting it
    // before the overwrite closes the same orphan leak on the stale-payload
    // path.
    evict(id);
    final provider = RawFullResImage(
      payloadIdentity: payload,
      width: image.width,
      height: image.height,
      image: image,
    );
    // The provider IS its own key (obtainKey returns `this`), which is what
    // lets the existing tier-2 bookkeeping evict it and the view resolve the
    // very same object as a cache hit. No second eviction mechanism (§2.4).
    _keys[id] = provider;
    _sources[id] = payload;
    final stream = provider.resolve(const ImageConfiguration());
    late ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, synchronousCall) {
        stream.removeListener(listener);
        // R7 (l1l2): the SDK hands each listener its OWN clone; the listener owns it.
        info.dispose();
        _readyIds.add(id);
        notifyLoaded();
        _onStateChanged?.call(id);
      },
      onError: (error, stackTrace) {
        stream.removeListener(listener);
        _fullResFailures[payload] = id;
        evict(id);
      },
    );
    stream.addListener(listener);
    // OVERSIZE CONTAINMENT (2026-09-11, defensive -- NOT observed in the
    // field). `resolve` above is synchronous for this provider (obtainKey
    // returns a SynchronousFuture and the completer is a OneFrame over a
    // SynchronousFuture), so by this line the ImageCache has already decided
    // whether to keep the frame. It REFUSES -- and disposes -- any image
    // larger than its own `maximumSizeBytes` (SDK image_cache.dart `_touch`),
    // silently, with no error delivered to [listener].
    //
    // Without this branch that refusal is indistinguishable from an eviction,
    // and [hasFullResEntryFor]'s new residency term would answer "no entry"
    // on every subsequent sweep -- an unbounded re-decode loop for a frame
    // this cache can never hold. Recording it as a per-payload failure is the
    // existing, correct vocabulary for "this upgrade cannot be had for this
    // payload": the item keeps its interim display (never an error screen, see
    // [_fullResFailures]) and the memo dies with the payload.
    if (!_imageCache.containsKey(provider)) {
      PerfLog.log('publish|id=$id|path=$source|cache_refused=1');
      _fullResFailures[payload] = id;
      evict(id);
    }
  }

  /// Records that a full-resolution upgrade failed for THIS payload object, so
  /// the next 250ms settle does not re-buy a 61-406ms decode that just failed.
  void markFullResFailure(String id, SourcePayload payload) {
    _fullResFailures[payload] = id;
  }

  /// Queue-3 job body: resolves [providerFor] of [id]'s current payload into
  /// the ImageCache and registers it. Completes when the image stream
  /// delivers a frame or an error. Returns at once for no payload, a payload
  /// that is not encoded, a detached job, or a payload already registered,
  /// in flight or failed. A stream error evicts the entry and calls
  /// [onBrokenPayload] once per payload object (the failure memo blocks any
  /// second publish of the same object).
  Future<void> display(
    String id, {
    required bool Function() detached,
    required ImageProvider Function(EncodedPayload p) providerFor,
    required void Function(String id) onBrokenPayload,
  }) {
    final payload = _currentPayloadFor(id);
    if (detached() || payload is! EncodedPayload) return Future.value();
    final registeredKey = _keys[id];
    final landedOrInFlight = identical(_pendingEncoded[id], payload) ||
        (identical(_sources[id], payload) &&
            registeredKey != null &&
            _isTracked(registeredKey));
    if (landedOrInFlight || hasEncodedFailure(id, payload)) {
      return Future.value();
    }
    final done = Completer<void>();
    publishEncoded(
      id,
      payload,
      providerFor(payload),
      () {
        if (!done.isCompleted) done.complete();
      },
      onFailed: () {
        onBrokenPayload(id);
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

  /// Removes [id]'s tier-2 bookkeeping and evicts its ImageCache entry (if
  /// any), then reports the change through [_onStateChanged]. Never touches
  /// the payload cache -- retention has its own, separate lifecycle.
  ///
  /// Note what is NOT here: no dispose, no in-flight marker to clear, no
  /// evict-before-dispose ordering. Evicting an ImageCache entry can no longer
  /// destroy anything the pipeline still needs, because what the pipeline keeps
  /// is the payload, and the payload is bytes.
  ///
  /// The failure memo is deliberately NOT cleared here: its lifetime is the
  /// payload's, not the entry's.
  void evict(String id) {
    final key = _keys.remove(id);
    _sources.remove(id);
    final wasReady = _readyIds.remove(id);
    _pendingEncoded.remove(id);
    if (key != null) {
      _imageCache.evict(key);
    }
    if (key != null || wasReady) _onStateChanged?.call(id);
  }

  /// The tier-2 slice of both `reset()` and `dispose()`: evict every registered
  /// entry, then drop all four containers.
  void clear() {
    for (final key in _keys.values) {
      _imageCache.evict(key);
    }
    _keys.clear();
    _sources.clear();
    _readyIds.clear();
    _fullResFailures = Expando<String>('fullResFailure');
    _encodedFailures = Expando<String>('encodedFailure');
    _pendingEncoded.clear();
  }
}

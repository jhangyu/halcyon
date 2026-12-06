import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../models/photo_item.dart';
import 'dart_image_loader.dart' show resetFileProbeMemo;
import 'dng_decode_contract.dart';
import 'dng_decode_service.dart'
    show bumpHalcyonDecodePoolGeneration, setHalcyonDecodePoolWidth;
import 'frame_bytes.dart';
import 'idle_publish_scheduler.dart';
import 'image_source_types.dart';
import 'inflight_bytes_budget.dart';
import 'jpeg_encoder.dart' show JpegEncoderUnavailable, jpegEncoderPoolWidth;
import 'memory_ledger_snapshot.dart';
import 'native_jpeg_encode.dart';
import 'original_decode_jobs.dart';
import 'payload_reencoder.dart';
import 'photo_payload.dart';
import 'photo_payload_cache.dart';
import 'photo_queue.dart';
import 'photo_source.dart';
import 'photo_states.dart';
import 'pipeline_progress.dart';
import 'prefetch_scheduler.dart';
import 'queue_router.dart';
import 'retention_policy.dart';
import 'sidebar_thumbnails.dart';
import 'thumbnail_derivation.dart';
import 'tier_two_registry.dart';

/// Shared full-size provider factory. Queue 3 and the main view MUST call this
/// with the same [bytes] object to land on the same ImageCache key.
ImageProvider fullSizeProviderFor(Uint8List bytes) => MemoryImage(bytes);

/// Navigation must be quiet this long before the band is re-routed
/// ([BandSettled]), so continuous arrow-key navigation never retries a band's
/// transient failures on every step.
const Duration tierTwoNavigationDebounce = Duration(milliseconds: 250);

/// Fail-fast ceiling for [ImagePreloadController.quiesce]. Not a wait: the
/// wait ends on the pipeline's own idle signal.
const Duration kQuiesceFailFastCap = Duration(seconds: 30);

/// Long edge asked of [PhotoSource] before the view has reported its real
/// viewport size. Matches the native preview cap.
const int kDefaultPreviewLongEdge = 2800;

/// Concurrent tile decodes of queue 4 (~10-20 KB tiles; not measured).
const int kThumbnailDisplayDecodeWidth = 4;

/// A [ChangeNotifier] this class may fire ([notifyListeners] is protected).
class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// Builds and wires the five queues of the image pipeline (user rulings
/// 2026-12-06):
///
///   1  main photo without payload: screen decode, then memory decode
///   2  other photo without payload: memory decode
///   3  full-size payload -> ImageCache image for the band -1..+2
///   4  thumbnail payload -> row image for a sidebar row on screen
///   5  full-size payload -> thumbnail (recovery)
///
/// [QueueRouter] is the only code that adds or removes queue entries; this
/// class turns navigation, sidebar ranges, evictions, folder switches and file
/// removals into its trigger events.
class ImagePreloadController {
  ImagePreloadController({
    required NativeImageLoad imageLoader,
    DngFullDecoder? dngDecoder,
    DngOrientingFullDecoder? orientingDngDecoder,
    PayloadEncoder payloadEncoder = encodeJpegFromHeapRgba,
    PointerPayloadEncoder? pointerPayloadEncoder = encodeJpegFromNativeRgba,
    PointerYuv420PayloadEncoder? pointerYuv420PayloadEncoder =
        encodeJpegFromNativeYuv420,
    this._retention = const RetentionPolicy.floor(),
    int decodeLaneWidth = 1,
    FrameHook? scheduleFrameCallback,
    int publicationsPerFrame = 1,
    int? inflightByteBudget,
    // Total physical memory: the safety ceiling of the decode byte budget
    // only. Null = no ceiling.
    int? physicalMemoryBytes,
    CompositeGate compositeGate = immediateCompositeGate,
    this._navigationDebounce = tierTwoNavigationDebounce,
    this._createTimer = Timer.new,
    // Test seam: the tile maker (default [deriveThumbnail]).
    this._thumbnailShrink = deriveThumbnail,
    required DisplaySurfaceFactory createDisplaySurface,
  }) : _explicitInflightByteBudget = inflightByteBudget,
       _physicalMemoryBytes = physicalMemoryBytes,
       _inflight = InflightBytesBudget(
         maxBytes:
             inflightByteBudget ??
             decodeInflightByteBudget(
               decodeLaneWidth: decodeLaneWidth,
               physicalMemoryBytes: physicalMemoryBytes,
             ),
       ),
       _source = PhotoSource(
         loader: imageLoader,
         dngDecoder: dngDecoder,
         orientingDngDecoder: orientingDngDecoder,
         payloadEncoder: payloadEncoder,
         pointerPayloadEncoder: pointerPayloadEncoder,
         pointerYuv420PayloadEncoder: pointerYuv420PayloadEncoder,
         compositeGate: compositeGate,
       ) {
    _cache = PhotoPayloadCache(
      byteBudget: _retention.payloadByteBudget,
      onEvicted: (id) {
        _states.changed(id);
        _router.handle(PayloadEvicted(id, full: true));
      },
    );
    _tierTwo = TierTwoRegistry(
      currentPayloadFor: _cache.peek,
      onStateChanged: (id) {
        _states.changed(id);
        _progress.markSettled();
      },
    );
    _sidebar = SidebarThumbnails(
      currentId: () => _mainId,
      peekPayload: _cache.peek,
      onRangeChanged: () {
        _sidebarStill = false;
        _sendDemand();
      },
      onStill: () {
        _sidebarStill = true;
        _sendDemand();
      },
      onTileEvicted: (id) {
        _states.changed(id);
        _router.handle(PayloadEvicted(id, full: false));
      },
      onThumbProducing: (id) => _states.markProducing(id, thumb: true),
      onThumbSettled: (id) {
        _states.markSettled(id, thumb: true);
        _router.route([id]);
      },
      onThumbTransient: (id) => _states.markTransient(id, thumb: true),
      onBrokenPayload: _reportBrokenPayload,
      track: _progress.track,
      createTimer: _signallingTimer,
      shrink: _shrinkReportingEncoder,
    );
    _states = PhotoStates(
      fullPresent: _cache.contains,
      thumbPresent: _sidebar.hasTile,
      displayReady: _tierTwo.isReady,
    );
    _jobs = OriginalDecodeJobs(
      source: _source,
      states: _states,
      storeFullPayload: _cache.put,
      makeThumbnail: _sidebar.makeThumbnail,
      createSurface: createDisplaySurface,
      pathFor: (id) => _paths[id],
      orientationFor: (id) => _exifOrientations[id],
      costFor: _costFor,
      observe: _observe,
      isMain: (id) => id == _mainId,
      longEdge: () => _longEdge,
      route: (id) => _router.route([id]),
      folderGeneration: () => _folderGeneration,
      onScreenOutput: _setScreenOutput,
      currentScreenOutput: () => _screenOutput,
    );
    _q1 = PhotoQueue(
      name: 'queue 1 (main photo, original)',
      width: 1,
      job: _jobs.mainJob,
      onJobError: _logJobError('queue 1'),
      ledger: _inflight,
      estimatedBytes: kNominalFullFrameBytes,
      track: _progress.track,
      onSettled: _originalSettled,
    );
    _q2 = PhotoQueue(
      name: 'queue 2 (other photo, original)',
      width: decodeLaneWidth,
      job: _jobs.otherJob,
      onJobError: _logJobError('queue 2'),
      ledger: _inflight,
      estimatedBytes: kNominalFullFrameBytes,
      // Queue 1 goes first: the main photo never waits behind a neighbour for
      // the ledger's frames.
      mayStart: () => _q1.waitingCount == 0,
      track: _progress.track,
      onSettled: _originalSettled,
    );
    _q3 = PhotoQueue(
      name: 'queue 3 (full-size display)',
      width: kFullResolutionBandBefore + kFullResolutionBandAfter + 1,
      job: (t) => _tierTwo.display(
        t.id,
        detached: () => t.detached,
        providerFor: (p) => fullSizeProviderFor(p.bytes),
        onBrokenPayload: _reportBrokenPayload,
      ),
      onJobError: _logJobError('queue 3'),
      // Every start is a full-frame upload at 4 B/px: at most two per frame
      // by bytes, [publicationsPerFrame] by count; the main photo is exempt.
      pacing: QueuePacing(
        frameHook: scheduleFrameCallback,
        startsPerFrame: publicationsPerFrame,
        bytesPerFrame: 2 * kNominalFullFrameDisplayBytes,
        costOf: (_) => kNominalFullFrameDisplayBytes,
        exempt: (id) => id == _mainId,
      ),
      track: _progress.track,
    );
    _q4 = PhotoQueue(
      name: 'queue 4 (thumbnail display)',
      width: kThumbnailDisplayDecodeWidth,
      job: (t) => _sidebar.decodeRowImage(t.id, detached: () => t.detached),
      onJobError: _logJobError('queue 4'),
      track: _progress.track,
    );
    _q5 = PhotoQueue(
      name: 'queue 5 (thumbnail recovery)',
      width: jpegEncoderPoolWidth,
      job: (t) => _sidebar.recoverThumbnail(t.id, detached: () => t.detached),
      onJobError: _logJobError('queue 5'),
      track: _progress.track,
    );
    _router = QueueRouter(
      states: _states,
      mainOriginal: _q1,
      otherOriginal: _q2,
      fullDisplay: _q3,
      thumbDisplay: _q4,
      thumbRecovery: _q5,
      dropFullPayload: (id) {
        _tierTwo.evict(id);
        _dropPayloads({id});
      },
      fullImageReady: _tierTwo.isReady,
      rowImageReady: _sidebar.rowImageReady,
      retainFullImages: _tierTwo.retainOnly,
    );
    // Push the width the queue was BUILT with to the native pool too, so the
    // two never disagree before the stored preference hydrates.
    setDecodeLaneWidth(decodeLaneWidth);
  }

  final PhotoSource _source;

  /// The one decode ledger of queues 1 and 2: a slot and its full-frame bytes
  /// are taken together at start and released once by the job's ticket.
  final InflightBytesBudget _inflight;

  /// Non-null pins the decode budget for the controller's lifetime.
  final int? _explicitInflightByteBudget;
  final int? _physicalMemoryBytes;

  final Duration _navigationDebounce;
  final TimerFactory _createTimer;
  final Future<EncodedPayload> Function(EncodedPayload full) _thumbnailShrink;

  late final PhotoPayloadCache _cache;
  late final TierTwoRegistry _tierTwo;
  late final SidebarThumbnails _sidebar;
  late final PhotoStates _states;
  late final OriginalDecodeJobs _jobs;
  late final PhotoQueue _q1;
  late final PhotoQueue _q2;
  late final PhotoQueue _q3;
  late final PhotoQueue _q4;
  late final PhotoQueue _q5;
  late final QueueRouter _router;

  List<PhotoQueue> get _queues => [_q1, _q2, _q3, _q4, _q5];

  final PrefetchScheduler _scheduler = PrefetchScheduler();
  final PipelineProgress _progress = PipelineProgress();

  /// id -> file path, for every photo a pass has shown this controller.
  final Map<String, String> _paths = {};

  /// id -> EXIF orientation from the content probe or the loader; lives for
  /// the folder (invariant I6: an orientation is bought once).
  final Map<String, int> _exifOrientations = {};

  /// The navigation half of the demand.
  String? _mainId;
  Map<String, int> _navDistance = const {};

  /// Navigation ids in eviction order (nearest kept longest).
  List<String> _navPriorityIds = const [];

  /// The sidebar has been still for 100 ms since its last range change.
  bool _sidebarStill = false;

  /// The 250 ms navigation-quiet timer that sends [BandSettled].
  Timer? _bandTimer;

  ScreenOutput? _screenOutput;
  final _Signal _screenOutputChanged = _Signal();
  final ValueNotifier<bool> _encoderUnavailable = ValueNotifier(false);

  /// Bumped by [reset] and [dispose]: a job of the folder being left drops
  /// its result.
  int _folderGeneration = 0;

  int? _viewportWidth;
  int? _viewportHeight;

  RetentionPolicy _retention;
  RetentionPolicy get retention => _retention;

  /// Every unit of pipeline work that settles notifies here.
  Listenable get progress => _progress;

  /// Notifies when the main photo's screen output appears or goes away.
  Listenable get screenOutputChanged => _screenOutputChanged;

  /// True once a thumbnail could not be made because no encoder worker could
  /// start ([JpegEncoderUnavailable]); false again after [reset].
  ValueListenable<bool> get encoderUnavailable => _encoderUnavailable;

  /// Fires when a sidebar tile or row image is stored or dropped.
  Listenable get thumbnailsChanged => _sidebar.tilesChanged;

  /// The debounce clock as the sidebar and the band timer receive it: each
  /// fired timer also reports to [progress].
  Timer _signallingTimer(Duration duration, void Function() callback) =>
      _createTimer(duration, () {
        callback();
        _progress.markSettled();
      });

  /// No pass scheduled, no tracked future, every queue empty, and no armed
  /// sidebar still timer (it is about to request decodes). The 250 ms band
  /// timer is not covered: whoever owns the clock decides when it fires.
  bool get isIdle =>
      !_intentPassScheduled &&
      _pendingIntent == null &&
      _progress.inFlight == 0 &&
      _queues.every((q) => q.runningCount == 0 && q.waitingCount == 0) &&
      !_sidebar.stillArmed;

  /// Resolves once no file is open and none will be opened on its own: every
  /// queued or running job has settled and both timers that could start a
  /// decode (band, sidebar still) are cancelled. Callers that move or rename
  /// photo files await this first (Windows sharing violations).
  ///
  /// Throws [StateError] if the pipeline is still busy after [failFastCap].
  Future<void> quiesce({Duration failFastCap = kQuiesceFailFastCap}) async {
    // Let an already scheduled intent pass run first.
    await Future<void>.microtask(() {});
    final idle = Completer<void>();
    void check() {
      _bandTimer?.cancel();
      _bandTimer = null;
      _sidebar.cancelStill();
      if (isIdle && !idle.isCompleted) idle.complete();
    }

    _progress.addListener(check);
    try {
      check();
      await idle.future.timeout(
        failFastCap,
        onTimeout: () => throw StateError(
          'image pipeline still busy after ${failFastCap.inSeconds} s '
          '(expected idle before moving photo files; '
          'inFlight=${_progress.inFlight}, '
          'queues=${[for (final q in _queues) '${q.name}: running ${q.runningCount}, waiting ${q.waitingCount}']})',
        ),
      );
    } finally {
      _progress.removeListener(check);
    }
  }

  /// Re-tunes retention (the user's memory-tier setting). Shrinking the
  /// payload budget sweeps at once.
  void setRetention(RetentionPolicy policy) {
    if (policy == _retention) return;
    _retention = policy;
    _cache.setByteBudget(policy.payloadByteBudget);
  }

  /// Queue 2's width, the user's decode-width setting.
  int get decodeLaneWidth => _q2.width;

  /// Live setting change. Values below 1 act as 1 ([PhotoQueue.width]). The
  /// native pool gets the value read back off the queue; the decode budget
  /// follows unless the constructor pinned it.
  void setDecodeLaneWidth(int width) {
    _q2.width = width;
    decodePoolWidthSink(_q2.width);
    if (_explicitInflightByteBudget == null) {
      _inflight.maxBytes = decodeInflightByteBudget(
        decodeLaneWidth: _q2.width,
        physicalMemoryBytes: _physicalMemoryBytes,
      );
    }
  }

  /// Seam for the process-wide pool-width push.
  @visibleForTesting
  static void Function(int width) decodePoolWidthSink =
      setHalcyonDecodePoolWidth;

  /// Seam for the folder-switch generation bump (soft cancellation).
  @visibleForTesting
  static void Function() decodePoolGenerationSink =
      bumpHalcyonDecodePoolGeneration;

  @visibleForTesting
  int get debugInflightBytes => _inflight.inFlightBytes;

  @visibleForTesting
  MemoryLedgerSnapshot get debugMemoryLedgerSnapshot => MemoryLedgerSnapshot(
    decodeInflightBytes: _inflight.inFlightBytes,
    retainedPayloadBytes: _cache.totalByteCost,
    retainedPayloadByteBudget: _cache.byteBudget,
    decodeInflightByteBudget: _inflight.maxBytes,
  );

  /// Ids whose payloads the cache may keep: the navigation window plus the
  /// sidebar window.
  Set<String> get _retentionIds => {
    ..._navDistance.keys,
    ..._sidebar.windowRanks.keys,
  };

  @visibleForTesting
  Set<String> get debugRetentionIds => _retentionIds;

  /// Ids holding a full-size ImageCache entry (queue-3 output).
  @visibleForTesting
  Set<String> get debugTierTwoKeyIds => _tierTwo.keyIds;

  @visibleForTesting
  SourcePayload? debugPayloadFor(String id) => _cache.peek(id);

  @visibleForTesting
  SourcePayload? payloadFor(String? id) => _cache.peek(id);

  int get debugDisplayedRedecodeCount => _tierTwo.displayedRedecodeCount;

  int get _longEdge {
    final width = _viewportWidth;
    final height = _viewportHeight;
    if (width == null || height == null || width <= 0 || height <= 0) {
      return kDefaultPreviewLongEdge;
    }
    return math.max(width, height);
  }

  /// Encoded bytes of [id]'s full-size payload, or null.
  Uint8List? imageBytesFor(String? id) {
    final payload = _cache.peek(id);
    return payload is EncodedPayload ? payload.bytes : null;
  }

  /// The queue-1 output for [id]: at most one exists, for the main photo.
  ScreenOutput? screenOutputFor(String? id) {
    final output = _screenOutput;
    return output != null && output.id == id ? output : null;
  }

  /// The queue-3 provider for [id], or null when its image is not resident
  /// for the current payload.
  ImageProvider? fullResProviderFor(String? id) =>
      id == null ? null : _tierTwo.fullResProviderFor(id);

  bool isFullSizeReady(String id) => _tierTwo.isReady(id);

  /// The queue-4 row image of [id] (the store's own handle: paint a clone).
  ui.Image? thumbnailImageFor(String id) => _sidebar.rowImageFor(id);

  /// [id]'s payload axes and display readiness, for a view to listen to.
  ValueListenable<PhotoState> stateFor(String id) => _states.listenable(id);

  /// True when [id]'s file is unreadable for this folder session.
  bool hasFailed(String? id) =>
      id != null && _states.full(id) == PayloadAxis.failedPermanent;

  /// Folder switch: every queue, state, payload, tile, image and memo of the
  /// folder being left goes; a running job drops its result.
  void reset() {
    _pendingIntent = null;
    _bandTimer?.cancel();
    _bandTimer = null;
    _folderGeneration++;
    _router.handle(const FolderSwitched());
    _cache.clear();
    _sidebar.reset();
    _tierTwo.clear();
    _setScreenOutput(null);
    // Moves the ledger epoch: a running job's late release is a no-op.
    _inflight.clear();
    _scheduler.reset();
    resetFileProbeMemo();
    _paths.clear();
    _exifOrientations.clear();
    _mainId = null;
    _navDistance = const {};
    _navPriorityIds = const [];
    _sidebarStill = false;
    _encoderUnavailable.value = false;
    decodePoolGenerationSink();
  }

  /// Called by the view whenever the viewport's decode target size is known.
  void updateTargetSize(int width, int height) {
    _viewportWidth = width;
    _viewportHeight = height;
  }

  /// The signals are not disposed: a job still in flight may settle after
  /// this, and notifying a disposed notifier throws.
  void dispose() {
    _folderGeneration++;
    _pendingIntent = null;
    _bandTimer?.cancel();
    _bandTimer = null;
    _router.handle(const FolderSwitched());
    _sidebar.dispose();
    _tierTwo.clear();
    _setScreenOutput(null);
    _inflight.clear();
    _cache.clear();
    unawaited(_jobs.dispose());
  }

  /// File delete / move: only [ids] leave the queues, states and stores.
  void removePhotos(Set<String> ids) {
    if (ids.isEmpty) return;
    _router.handle(FilesRemoved(ids));
    _forgetContainers(ids);
    _sidebar.forget(ids);
  }

  /// Rename / rename-undo (user ruling 2026-12-06, round 4): each photo's
  /// payload, thumbnail, row image, full-size image, screen output and state
  /// move from the old id to the new id, with no decode. A job running for
  /// any involved id drops its result. Call before the reload that lists the
  /// new names.
  void remapIds(Map<String, String> oldToNew) {
    final moves = {
      for (final e in oldToNew.entries)
        if (e.key != e.value) e.key: e.value,
    };
    if (moves.isEmpty) return;
    final involved = {...moves.keys, ...moves.values};
    final payloads = {
      for (final old in moves.keys) old: ?_cache.peek(old),
    };
    final orientations = {
      for (final old in moves.keys) old: ?_exifOrientations[old],
    };
    final screen = _screenOutput;
    _router.handle(FilesRenamed(moves));
    _tierTwo.remap(moves);
    _sidebar.remap(moves);
    _dropPayloads(involved);
    _forgetMemos(involved);
    for (final MapEntry(key: old, value: next) in moves.entries) {
      final payload = payloads[old];
      if (payload != null) _cache.put(next, payload);
      final orientation = orientations[old];
      if (orientation != null) _exifOrientations[next] = orientation;
    }
    final next = screen == null ? null : moves[screen.id];
    if (screen != null && next != null) {
      _screenOutput = switch (screen) {
        SurfaceOutput(:final surface) => SurfaceOutput(next, surface),
        BytesOutput(:final bytes) => BytesOutput(next, bytes),
        ImageOutput(:final image) => ImageOutput(next, image),
      };
      _screenOutputChanged.fire();
    } else if (screen != null && involved.contains(screen.id)) {
      _setScreenOutput(null);
    }
  }

  /// Drops [ids] from every store this class owns except the sidebar, and
  /// from the navigation half of the demand.
  void _forgetContainers(Set<String> ids) {
    _dropPayloads(ids);
    for (final id in ids) {
      _tierTwo.evict(id);
    }
    if (ids.contains(_screenOutput?.id)) _setScreenOutput(null);
    _forgetMemos(ids);
  }

  void _forgetMemos(Set<String> ids) {
    if (ids.contains(_mainId)) _mainId = null;
    _navDistance = {
      for (final e in _navDistance.entries)
        if (!ids.contains(e.key)) e.key: e.value,
    };
    _navPriorityIds = [
      for (final id in _navPriorityIds)
        if (!ids.contains(id)) id,
    ];
    for (final id in ids) {
      _paths.remove(id);
      _exifOrientations.remove(id);
    }
    _scheduler.forget(ids);
  }

  /// Removes [ids]' full-size payloads without an eviction event.
  void _dropPayloads(Set<String> ids) {
    final dropped = _cache.retainOnly({
      for (final id in _cache.ids)
        if (!ids.contains(id)) id,
    });
    dropped.forEach(_states.changed);
  }

  void _setScreenOutput(ScreenOutput? next) {
    final previous = _screenOutput;
    if (identical(previous, next)) return;
    _screenOutput = next;
    if (previous is ImageOutput) previous.image.dispose();
    _screenOutputChanged.fire();
  }

  void Function(String id, Object error, StackTrace stack) _logJobError(
    String queue,
  ) => (id, error, stack) => debugPrint(
    'halcyon.queue.failed|queue=$queue|id=$id|err=${error.runtimeType}|$error',
  );

  /// Queues 1 and 2 share one ledger and one start order: each one's settle
  /// pumps the other, then routes the photos that waited for an original
  /// decode to end.
  void _originalSettled() {
    _q1.pump();
    _q2.pump();
    _router.originalSettled();
  }

  Future<SourceCost?> _costFor(String id) async {
    final path = _paths[id];
    if (path == null) return null;
    final probed = await _scheduler.classify(id, path, longEdge: _longEdge);
    final orientation = probed.exifOrientation;
    if (orientation != null) {
      _exifOrientations.putIfAbsent(id, () => orientation);
    }
    return probed.cost;
  }

  void _observe(String id, SourceOutcome outcome, int longEdge) {
    _scheduler.observe(id, outcome.observedCost, longEdge: longEdge);
    final orientation = outcome.exifOrientation;
    if (orientation != null) {
      _exifOrientations.putIfAbsent(id, () => orientation);
    }
  }

  /// Queue 3 or the thumbnail maker could not decode [payload]. Forwarded
  /// only while it is still [id]'s stored payload: the same broken object is
  /// reported by both, and a late report on a payload already dropped or
  /// remade must not count as a second failure.
  void _reportBrokenPayload(String id, EncodedPayload payload) {
    if (identical(_cache.peek(id), payload)) _router.reportBrokenPayload(id);
  }

  Future<EncodedPayload> _shrinkReportingEncoder(EncodedPayload full) async {
    try {
      return await _thumbnailShrink(full);
    } on JpegEncoderUnavailable {
      _encoderUnavailable.value = true;
      rethrow;
    }
  }

  void _sendDemand() {
    final ranks = _sidebar.windowRanks;
    _router.handle(
      DemandChanged(
        Demand(
          mainId: _mainId,
          navDistance: _navDistance,
          sidebarRank: ranks,
          sidebarOnScreen: _sidebar.onScreenIds,
          sidebarStill: _sidebarStill,
        ),
      ),
    );
    // Navigation ids near-to-far first, then sidebar-only ids nearest first
    // (INV-38): the cache evicts from the far end.
    final sidebarOrder = ranks.keys.toList()
      ..sort((a, b) => ranks[a]!.compareTo(ranks[b]!));
    _cache.setEvictionPriority({..._navPriorityIds, ...sidebarOrder}.toList());
  }

  // ---------------------------------------------------------------------------
  // Intent coalescing: a burst of navigation and range calls in one turn of
  // the event loop produces ONE pass, for the last values, on a microtask.
  // ---------------------------------------------------------------------------

  _PendingIntent? _pendingIntent;
  bool _intentPassScheduled = false;
  int _intentPassCount = 0;

  @visibleForTesting
  int get debugSchedulingPassCount => _intentPassCount;

  void _scheduleIntentPass() {
    if (_intentPassScheduled) return;
    _intentPassScheduled = true;
    scheduleMicrotask(_runIntentPass);
  }

  void _runIntentPass() {
    _intentPassScheduled = false;
    final intent = _pendingIntent;
    _pendingIntent = null;
    if (intent == null) return; // reset()/dispose() dropped it.
    _intentPassCount++;
    final navItems = intent.navItems;
    final selectedItemId = intent.selectedItemId;
    if (navItems != null && selectedItemId != null) {
      _issueNavigationPass(List<PhotoItem>.of(navItems), selectedItemId);
    }
    final thumbItems = intent.thumbItems;
    final startIdx = intent.thumbStartIdx;
    final endIdx = intent.thumbEndIdx;
    if (thumbItems != null && startIdx != null && endIdx != null) {
      final items = List<PhotoItem>.of(thumbItems);
      if (items.isNotEmpty) {
        final first = (startIdx - thumbnailPrefetchMargin).clamp(0, items.length - 1);
        final last = (endIdx + thumbnailPrefetchMargin).clamp(0, items.length - 1);
        for (var i = first; i <= last; i++) {
          _rememberPath(items[i]);
        }
      }
      _sidebar.setRange(items, startIdx, endIdx);
    }
  }

  /// Records the navigation intent; returns once the pass is issued.
  Future<void> preloadImages({
    required List<PhotoItem> items,
    required String selectedItemId,
  }) async {
    if (items.isEmpty) return;
    final intent = _pendingIntent ??= _PendingIntent();
    intent.navItems = items;
    intent.selectedItemId = selectedItemId;
    _scheduleIntentPass();
  }

  /// Records the sidebar's VISIBLE range [startIdx]..[endIdx]; the sidebar
  /// adds its own prefetch margin.
  Future<void> preloadThumbnails({
    required List<PhotoItem> items,
    required int startIdx,
    required int endIdx,
  }) async {
    final intent = _pendingIntent ??= _PendingIntent();
    intent.thumbItems = items;
    intent.thumbStartIdx = startIdx;
    intent.thumbEndIdx = endIdx;
    _scheduleIntentPass();
  }

  void _rememberPath(PhotoItem item) {
    final path = item.bestFileToLoad?.path;
    if (path != null) _paths[item.id] = path;
  }

  void _issueNavigationPass(List<PhotoItem> items, String selectedItemId) {
    final currentIndex = items.indexWhere((item) => item.id == selectedItemId);
    if (currentIndex == -1) return;
    final startIdx = (currentIndex - _retention.before).clamp(
      0,
      items.length - 1,
    );
    final endIdx = (currentIndex + _retention.after).clamp(0, items.length - 1);
    final navDistance = <String, int>{};
    for (var i = startIdx; i <= endIdx; i++) {
      navDistance[items[i].id] = i - currentIndex;
      _rememberPath(items[i]);
    }
    if (_screenOutput != null && _screenOutput!.id != selectedItemId) {
      _setScreenOutput(null);
    }
    _mainId = selectedItemId;
    _navDistance = navDistance;
    _navPriorityIds = [
      for (final i in _evictionOrderIndices(
        currentIndex,
        _nearToFarIndices(currentIndex, startIdx, endIdx).toList(),
      ))
        items[i].id,
    ];
    _sendDemand();
    // After the demand moved: a dropped payload is outside every demand, so
    // it needs no eviction event.
    for (final id in _cache.retainOnly(_retentionIds)) {
      _tierTwo.evict(id);
      _states.changed(id);
    }
    _bandTimer?.cancel();
    _bandTimer = _signallingTimer(_navigationDebounce, () {
      _bandTimer = null;
      _router.handle(const BandSettled());
    });
  }

  /// [startIdx]..[endIdx] walked outwards from [currentIndex]: 0, +1, -1, +2,
  /// -2, ... skipping whatever the clamp cut off.
  static Iterable<int> _nearToFarIndices(
    int currentIndex,
    int startIdx,
    int endIdx,
  ) sync* {
    if (currentIndex >= startIdx && currentIndex <= endIdx) yield currentIndex;
    final maxDistance = math.max(
      currentIndex - startIdx,
      endIdx - currentIndex,
    );
    for (var d = 1; d <= maxDistance; d++) {
      if (currentIndex + d <= endIdx) yield currentIndex + d;
      if (currentIndex - d >= startIdx) yield currentIndex - d;
    }
  }

  /// [nearToFarOrder] re-ranked for EVICTION (user ruling 2026-09-03): ids
  /// beyond the eviction band (-[kEvictionBandBefore]..+[kEvictionBandAfter])
  /// sort last, farthest beyond the band first; in-band ids keep the
  /// near-to-far order. At equal beyond-band distance the behind (-) side
  /// sorts after the ahead (+) side, so it is evicted first.
  static List<int> _evictionOrderIndices(
    int currentIndex,
    List<int> nearToFarOrder,
  ) {
    int outsideBand(int i) {
      final d = i - currentIndex;
      if (d > kEvictionBandAfter) return d - kEvictionBandAfter;
      if (d < -kEvictionBandBefore) return -kEvictionBandBefore - d;
      return 0;
    }

    return nearToFarOrder.toList()..sort((a, b) {
      final oa = outsideBand(a);
      final ob = outsideBand(b);
      if (oa != ob) return oa - ob;
      final da = a - currentIndex;
      final db = b - currentIndex;
      if (oa == 0 && da.abs() != db.abs()) return da.abs() - db.abs();
      return (da < 0 ? 1 : 0) - (db < 0 ? 1 : 0);
    });
  }
}

/// The ONE mutable intent: the two entrances write different halves, and the
/// last writer of each half wins before the pass reads them.
class _PendingIntent {
  List<PhotoItem>? navItems;
  String? selectedItemId;

  List<PhotoItem>? thumbItems;
  int? thumbStartIdx;
  int? thumbEndIdx;
}

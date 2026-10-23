import 'dart:typed_data';

import '../../models/photo_item.dart';
import 'decode_lane.dart';
import 'decoded_rgba_image_provider.dart';
import 'dng_decode_contract.dart';
import 'frame_bytes.dart';
import 'lane_priority.dart';
import 'payload_reencoder.dart';
import 'photo_payload.dart';

/// Produces the full-size JPEG for a slot that is holding a TEMPORARY
/// [PixelPayload], at the lowest lane priority, and hands it to [onEncoded].
///
/// Spec v2 §3.2. Every slot in the retention window must end up resident as a
/// full-size JPEG; the two arms that cannot produce one at re-encode time (no
/// full-size pixels on hand, or an encoder that failed) keep their pixels only
/// until this job lands. "Temporarily" is bounded by this job's completion or
/// abandonment -- never by navigation.
///
/// It owns NO concurrency mechanism of its own: it runs on the SAME
/// [DecodeLane] every other expensive decode queues on, in an appended, lowest
/// band ([LaneGroup.deferredResidency]).
///
/// SR-8: it DOES declare its buffer cost. The enqueue in [schedule] charges
/// `kNominalFullFrameBytes` to the lane's shared in-flight byte ledger,
/// because the full-resolution decode at `_run` step (4) is real and is held
/// for the whole body. An earlier revision charged nothing here; see the
/// comment at that enqueue for why that was wrong and what it changes.
class DeferredFullSizeEncoder {
  DeferredFullSizeEncoder({
    required DecodeLane lane,
    required DngFullDecoder? Function() dngDecoder,
    required PayloadEncoder encoder,
    PointerPayloadEncoder? pointerEncoder,
    required int? Function(String id) exifOrientationFor,
    required SourcePayload? Function(String id) currentPayloadFor,
    required bool Function(String id) isRetained,
    required void Function(
      String id,
      SourcePayload previous,
      EncodedPayload replacement,
    )
    onEncoded,
    required Future<void> Function() awaitIdleSlot,
  }) : _lane = lane,
       _dngDecoder = dngDecoder,
       _encoder = encoder,
       _pointerEncoder = pointerEncoder,
       _exifOrientationFor = exifOrientationFor,
       _currentPayloadFor = currentPayloadFor,
       _isRetained = isRetained,
       _onEncoded = onEncoded,
       _awaitIdleSlot = awaitIdleSlot;

  final DecodeLane _lane;
  final DngFullDecoder? Function() _dngDecoder;
  final PayloadEncoder _encoder;
  final PointerPayloadEncoder? _pointerEncoder;
  final int? Function(String id) _exifOrientationFor;
  final SourcePayload? Function(String id) _currentPayloadFor;
  final bool Function(String id) _isRetained;
  final void Function(
    String id,
    SourcePayload previous,
    EncodedPayload replacement,
  )
  _onEncoded;
  final Future<void> Function() _awaitIdleSlot;

  /// Payload objects a job has already been scheduled for.
  ///
  /// An [Expando], not a [Set]: a set would keep every attempted payload --
  /// including a ~21MB pixel buffer -- alive for the life of this object,
  /// which is the opposite of what this class exists to achieve. The mark
  /// therefore DIES WITH THE PAYLOAD, exactly like
  /// `TierTwoRegistry._fullResFailures`, and that is precisely the wanted
  /// lifetime: a NEW payload object for the same id may schedule a new job,
  /// while the object that already failed never gets a retry loop.
  final Expando<bool> _attempted = Expando<bool>('deferredFullSizeEncode');

  int _scheduled = 0;
  int _completed = 0;
  int _abandoned = 0;
  int _chargedBytes = 0;

  /// SR-8. Bytes this class has charged to the shared in-flight ledger at its
  /// enqueue site, accumulated and never reset.
  ///
  /// DELIBERATELY NOT AGGREGATED with `TierTwoScheduler.debugChargedBytes`:
  /// the spec's mechanical check is that each off-ledger path is separately
  /// attributable, and a single combined figure cannot distinguish "both paths
  /// charge" from "one path charges twice".
  int get debugChargedBytes => _chargedBytes;

  // These three are deliberately NOT `@visibleForTesting`: they are forwarded
  // through `ImagePreloadController.debugDeferredCompletedCount` /
  // `debugDeferredAbandonedCount`, which carry the annotation for the call
  // sites that matter. This class is an internal collaborator of the
  // controller, not a public API surface of its own -- the same convention
  // `TierTwoScheduler.debugCatchUpEnqueueCount` records
  // (`tier_two_scheduler.dart:145-149`).
  int get debugScheduledCount => _scheduled;

  int get debugCompletedCount => _completed;

  int get debugAbandonedCount => _abandoned;

  /// Schedules one job for [item]. A second call for the same
  /// `(id, previous)` pair -- while one is queued or running, or after one has
  /// already finished -- is a no-op.
  void schedule(
    PhotoItem item, {
    required SourcePayload previous,
    required int distance,
  }) {
    if (_attempted[previous] == true) return;
    _attempted[previous] = true;
    _scheduled++;
    // SR-8. This job DOES put a full frame in flight -- it decodes the
    // ORIGINAL file at full resolution at `_run` step (4) and orients it at
    // step (5) -- on the SAME lane and against the SAME budget as every other
    // expensive decode. It was previously enqueued with no estimate, under
    // the reasoning "S1 ledger-only ... an estimate charged here would make
    // the byte gate refuse work it does not bound". That reasoning was wrong
    // about its own path: the gate DOES bound this work, because the bytes
    // are real and they are held for the whole body.
    //
    // CONSEQUENCE, stated rather than discovered later: this job runs at
    // `LaneGroup.deferredResidency` (idle priority), so it can now be REFUSED
    // ADMISSION while the user's own decodes hold the budget. That is
    // intended for background work, and it is a scheduling change rather than
    // a purely accounting one. `DecodeLane` takes the slot and the bytes
    // all-or-nothing at dispatch, so this waits for budget instead of holding
    // a lane slot while it waits.
    //
    // The charge stays NOMINAL: unlike the ordinary decode
    // (`image_preload_controller.dart:2761`), this path never reconciles the
    // estimate to the real frame size via `InflightBytesBudget.adjust`. Known
    // limitation, deliberately not fixed here -- the nominal is within ~1% of
    // a 24 MP frame.
    const estimate = kNominalFullFrameBytes;
    _chargedBytes += estimate;
    _lane.enqueue(
      (LaneTaskKind.deferredEncode, item.id),
      priority: deferredResidencyPriorityFor(distance),
      estimatedBytes: estimate,
      body: () => _run(item, previous),
    );
  }

  /// Drops all in-flight bookkeeping (folder switch / dispose).
  ///
  /// The QUEUED entries are dropped by the lane's own `clearPending()`, which
  /// the controller's reset/dispose already call -- this class does not
  /// reach into a lane it shares. A job already RUNNING completes and then
  /// finds its guards false, because the payload cache it re-checks against
  /// has been cleared by the same teardown.
  void reset() {}

  bool _guardsHold(String id, SourcePayload previous) =>
      _isRetained(id) && identical(_currentPayloadFor(id), previous);

  Future<void> _run(PhotoItem item, SourcePayload previous) async {
    final id = item.id;

    void abandon() {
      _abandoned++;
    }

    // (1) Guards, before anything is bought.
    if (!_guardsHold(id, previous)) return abandon();
    final decoder = _dngDecoder();
    if (decoder == null) return abandon();
    final file = item.bestFileToLoad;
    if (file == null) return abandon();
    final orientation = _exifOrientationFor(id);
    if (orientation == null) return abandon();

    // (2) Idle priority. The user's own navigation never waits behind this.
    await _awaitIdleSlot();
    // (3) Re-check after the await: every post-await re-check in this pipeline
    // is load-bearing (G-023).
    if (!_guardsHold(id, previous)) return abandon();

    // (4) Decode the ORIGINAL file at full resolution.
    final DecodedRgba decoded;
    try {
      decoded = await decoder(file.path);
    } catch (_) {
      return abandon();
    }

    // (5) Orient, still at full resolution. The window-resolution downscale
    // (`decodedRgbaToPixelPayload`'s longEdge path) is not reachable from
    // here at all -- that is the never-below-full-size guarantee (AC-5),
    // expressed structurally rather than as a check.
    final OrientedFullRes fullRes;
    try {
      fullRes = await decodedRgbaToOrientedFullRes(
        decoded,
        exifOrientation: orientation,
      );
    } catch (_) {
      decoded.releaseNative?.call();
      return abandon();
    }

    try {
      // The same buffer-length guard `reencodePayload` applies: the native
      // encoder trusts width*height to bound its scanline reads, and a short
      // buffer is a heap OOB read in release.
      if (fullRes.rgba.lengthInBytes != fullRes.width * fullRes.height * 4) {
        return abandon();
      }
      // (6) Encode at the EXISTING quality symbol. No literal, no constant of
      // this file's own (spec §4).
      final Uint8List jpeg;
      try {
        // Pixels a Ceyx decode left in a pool slot are encoded in place by
        // address. Only a record with no native address (the rotated
        // readback, produced by Halcyon in the Dart heap) takes the byte arm.
        final pointerEncoder = _pointerEncoder;
        final usePointer = pointerEncoder != null &&
            fullRes.image == null &&
            fullRes.nativeAddress != 0 &&
            fullRes.nativeBytes == fullRes.width * fullRes.height * 4;
        jpeg = usePointer
            ? await pointerEncoder(
                nativeAddress: fullRes.nativeAddress,
                width: fullRes.width,
                height: fullRes.height,
                quality: kReencodeJpegQuality,
                keepAlive: fullRes.nativeKeepAlive,
              )
            : await _encoder(
                fullRes.rgba,
                width: fullRes.width,
                height: fullRes.height,
                quality: kReencodeJpegQuality,
              );
      } catch (_) {
        return abandon();
      }
      if (jpeg.isEmpty) return abandon();
      // (7) Third guard re-check: the decode and the encode are both awaits.
      if (!_guardsHold(id, previous)) return abandon();

      // (8) Hand it over. The replacement records the FULL-RESOLUTION frame's
      // dimensions, so a payload whose recorded size is smaller than the
      // decoded frame is never constructed on this path.
      deferredFullSizeEncodes++;
      _completed++;
      _onEncoded(
        id,
        previous,
        EncodedPayload(jpeg, width: fullRes.width, height: fullRes.height),
      );
    } finally {
      // This path never publishes a `ui.Image`: the tier-2 entry comes from
      // the replaced payload through the ordinary encoded route. So the
      // oriented handle, when one had to be rendered, is ours to dispose --
      // at 4080x3056 RGBA8 that is ~50MB, a leak rather than a nit.
      fullRes.image?.dispose();
      fullRes.releaseNative?.call();
    }
  }
}

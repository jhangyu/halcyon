// `dart:typed_data`'s elements all come through `foundation.dart`, which WP1
// needs anyway for `@visibleForTesting` on the fallback counters.
import 'package:ceyx/ceyx.dart' show DngDecodeException, DngErrorCode;
import 'package:flutter/foundation.dart';

import '../../perf/perf_log.dart';
import 'decoded_rgba_image_provider.dart';
import 'dng_decode_contract.dart';
import 'dng_embedded_jpeg_extractor.dart';
import 'idle_publish_scheduler.dart';
import 'image_source_types.dart';
import 'payload_normalizer.dart';
import 'payload_reencoder.dart';
import 'photo_payload.dart';

/// How expensive it is to produce this file's payload, MEASURED from content.
///
/// The scheduler is the only thing that reads it (design §3.3). It is declared
/// here rather than in `prefetch_scheduler.dart` because [PhotoSource.probe]
/// is what produces it and the scheduler imports this file -- the other
/// direction would be an import cycle. The scheduler re-exports it, so
/// `SourceCost` is still spelled the way the design doc spells it.
enum SourceCost {
  /// An encoded bitstream is already sitting in the file: the JPEG itself, or
  /// an embedded preview big enough for the window. Cheap enough to prefetch
  /// across the whole retention window with no debounce.
  cheap,

  /// No usable embedded JPEG -- producing pixels means a real RAW decode
  /// (measured 61-406ms, and it saturates cores). Eligible across the whole
  /// retention window exactly like a cheap item, but produced ONE AT A TIME on
  /// the shared serial decode lane (user ruling 2026-08-26).
  expensive,
}

/// What one attempt to produce a payload actually observed.
///
/// [deferred] separates the two ways a payload can come back null, which the
/// caller MUST NOT confuse: `deferred: true` means "the bridge says this needs
/// a real RAW decode and this call was not allowed to run one -- re-enqueue it
/// on the serial decode lane" (a bounded spinner, and a LANE HANDOFF, never a
/// radius), while `deferred: false` with a null payload means every source
/// including the legacy fallback failed and the item is a PERMANENT MISS. Fold
/// those together and a decoder failure becomes a spinner that never resolves
/// -- the single stranding risk design §3.4 names.
///
/// [fullRes] is full-resolution, orientation-ALREADY-applied RGBA8 pixels
/// from the SAME FFI decode that produced [payload]. Since the q70 decouple it
/// is NOT a display source: tier-2 is published by decoding the q70 payload
/// (`TierTwoScheduler.publishFromPayload`). It is NULL on the planar-encode
/// success arm, on the cheap/encoded paths and on the step-3b legacy fallback,
/// and non-null only on the arms that still materialise RGBA (the rotated/GPU
/// pass, the encode-failure degrade arm, non-yuv420 formats, Dart-heap
/// frames). Transient handoff -- [PhotoSource] keeps no reference once it
/// returns it; the caller owns disposal and the native release from here.
typedef SourceOutcome = ({
  SourcePayload? payload,
  SourceCost? observedCost,
  bool deferred,
  int? exifOrientation,
  // [fullRes] is full-resolution, orientation-ALREADY-applied RGBA8 pixels
  // from the SAME FFI decode that produced [payload], plus -- when the
  // orientation required a GPU pass -- the oriented `ui.Image` that pass
  // produced. Since the q70 decouple that image is NOT published: tier-2 is
  // served by decoding the q70 payload. NULL on the planar-encode success arm
  // and on every cheap/encoded path.
  //
  // OWNERSHIP: `fullRes.image`, when non-null, belongs to the CALLER from the
  // moment this record is returned, and the controller's publish site is now
  // its only consumer -- it always disposes it. `PhotoSource` disposes it on
  // every path that does NOT return it.
  OrientedFullRes? fullRes,
  // D3 (docs/logs/2026-08-26/raw-support-contract.md): a failure CODE, not a
  // rendered message -- whoever displays it owns the wording. NULLABLE and
  // null at every existing call site: null means "no failure reason to
  // report" (the success and deferred paths, and every miss that predates
  // this field), so no existing meaning changes. Currently only ever set to
  // [kNoNativeDecoderCode], decided BEFORE the decoder is invoked (the
  // `dngDecoder == null` branches below), never inferred from a caught
  // exception -- a missing native library is a static platform property, not
  // a decode failure to detect after the fact.
  String? failureCode,
});

/// [SourceDecode.failureCode] / [SourceOutcome.failureCode] for a native RAW
/// decode that threw something other than a verdict on the file itself
/// (pool discarded the job, worker crash, buffer-pool StateError, allocation
/// failure, encode failure...). The file may be fine: the pipeline must not
/// latch it into `_permanentMisses`, and the next pass that needs it asks again.
const String kTransientDecodeFailureCode = 'TRANSIENT_DECODE_FAILURE';

/// The ONE classification of a throw from the native RAW decode, shared by
/// both RAW arms. Permanent (a verdict on the file): `UnsupportedError` and a
/// [DngDecodeException] with [DngErrorCode.parseFailed] -> the permanent-miss
/// code ('DNG_PARSE_FAILED' when the loader also found every declared preview
/// unreadable, else null = the uniform miss). Everything else is transient.
String? failureCodeForDecodeThrow(
  Object error, {
  bool declaredPreviewsUnreadable = false,
}) {
  final permanent =
      error is UnsupportedError ||
      (error is DngDecodeException && error.errorCode == DngErrorCode.parseFailed);
  if (!permanent) return kTransientDecodeFailureCode;
  return declaredPreviewsUnreadable ? 'DNG_PARSE_FAILED' : null;
}

/// Builds the window-resolution fallback for one decode.
///
/// Called AT MOST ONCE per decode, and only when the re-encode failed; never
/// called on the success path. Invoking it is what allocates the ~21MB
/// window-resolution buffer, so every call site that is not a re-encode
/// failure exit is a regression, not an optimisation opportunity.
typedef PixelFallbackBuilder = Future<PixelPayload> Function();

/// How many times the lazy window-resolution fallback was actually built.
///
/// MUST stay 0 across a run whose encodes all succeed -- that is the whole
/// point of WP1. Observability, not policy, and deliberately NOT merged with
/// `payload_reencoder.dart`'s [reencodeFallbacks]: that counter counts
/// re-encode degradations, this one counts materializations performed. They
/// coincide today on the RAW path and would diverge the moment a degradation
/// stops needing a fresh buffer.
@visibleForTesting
int pixelFallbackBuilds = 0;

/// How many fallback thunks are still held by an unfinished [SourceDecode].
///
/// Incremented where the thunk is created, zeroed by [PhotoSource.encodePhase]
/// once it has produced its final payload -- past that point the closure is
/// unreachable (a `SourceOutcome` carries no fallback field), so a non-zero
/// reading after a completed load means something is retaining the decode
/// record and, through it, the decoded frame.
@visibleForTesting
int debugPixelFallbackRetained = 0;

@visibleForTesting
void resetPixelFallbackCounters() {
  pixelFallbackBuilds = 0;
  debugPixelFallbackRetained = 0;
}

/// Everything ONE decode produced, BEFORE the re-encode.
///
/// This exists so the JPEG re-encode (~89ms median, native libjpeg-turbo) can
/// run OUTSIDE the `DecodeLane` slot: the lane body ends at [PhotoSource
/// .decodePhase] and the controller runs [PhotoSource.encodePhase] on its own
/// bounded stage. Lane occupancy then approximates decode time, which is what
/// the width setting was always implicitly assumed to mean.
///
/// Exactly one of [encodedPayload] and [pixelFallback] is non-null on a
/// success: [encodedPayload] means "already final, nothing to encode" (the
/// cheap and fallback routes), [pixelFallback] means "a RAW decode ran, the
/// full-resolution encode is still owed, and the window-resolution fallback
/// CAN be built if that encode fails". Both are null on every failure and on
/// the deferred hand-off.
///
/// WP1 (gc-remediation, 2026-09-06): this field used to be an already-built
/// `PixelPayload`, materialized on EVERY expensive decode and then thrown away
/// unread whenever the encode succeeded -- which is the overwhelmingly common
/// case. It is now a thunk, so the window-resolution buffer is allocated only
/// on the failure path. [rawDecodeRan] records what `pixels != null` used to
/// mean for callers that only asked "did a RAW decode happen here".
///
/// AD-040 (single-buffer rule) is untouched: nothing here reaches the payload
/// cache. The cache is written only once the encode has produced the FINAL
/// payload object, so payload object identity is never swapped.
typedef SourceDecode = ({
  SourcePayload? encodedPayload,
  PixelFallbackBuilder? pixelFallback,
  bool rawDecodeRan,
  OrientedFullRes? fullRes,
  SourceCost? observedCost,
  bool deferred,
  int? exifOrientation,
  String? failureCode,
  // R2b (gc-remediation, 2026-09-06): carries `DecodedRgba.nativeAddress`/
  // `.nativeKeepAlive` forward from decode to [encodePhase]. NOT on
  // [OrientedFullRes] (E-WP4-1 froze that record's field set for R2) --
  // this typedef is the seam that is allowed to grow. 0/null on every path
  // that is not a real RAW decode, and on the RAW decode path it is only
  // MEANINGFUL when [fullRes]'s `image` is null: a rotated decode's
  // `fullRes.rgba` is a fresh `toByteData` GPU readback with no native
  // address of its own, so [encodePhase] must re-check `fullRes.image` and
  // not just trust these being non-zero.
  int nativeAddress,
  Object? nativeKeepAlive,

  /// OPTION D (2026-09-20 direct-yuv420-encode contract). Non-null means the
  /// planar encode has NOT run yet for this decode: [fullRes] is null, and
  /// [PhotoSource.encodePhase] owes this frame a q70 payload encode, after
  /// which the planar slot is released and NO RGBA is produced on the success
  /// arm (q70-decouple R1).
  ///
  /// WHY THE FRAME TRAVELS UNCONVERTED: the direct encoder reads the planar
  /// bytes, and `materialiseRgba` releases the planar source slot as soon as
  /// it has converted it. Converting first would destroy the encoder's input
  /// -- the 2026-09-20 all-RAW crash
  /// (`docs/logs/2026-09-20/h2-root-cause.md`). Only the encode-failure degrade
  /// arm still materialises RGBA, after the encode attempt.
  ///
  /// Deferral is taken ONLY for a frame that will take the identity
  /// short-circuit (`fullResNeedsGpuPass` false), so the rotated path's
  /// ordering is byte-for-byte unchanged.
  ///
  /// OWNERSHIP: whoever does not run [PhotoSource.encodePhase] on this record
  /// MUST call [releasePendingPlanarEncode] -- otherwise the planar slot is
  /// never returned to the pool, because the seam that would have released it
  /// never runs.
  ({DecodedRgba frame, int exifOrientation, int longEdge})? pendingPlanarEncode,
});

/// Returns the planar slot of a decode whose planar encode will never
/// run (cancellation, or a throw before [PhotoSource.encodePhase]).
///
/// A no-op for every non-deferred decode, so call sites need no branch.
void releasePendingPlanarEncode(SourceDecode? decode) =>
    decode?.pendingPlanarEncode?.frame.releaseNative?.call();

/// What ONE bounded content probe learned about a file.
///
/// The two fields are deliberately produced by a SINGLE IFD walk (user
/// ruling): [cost] decides the rung, and [orientation] is what the expensive
/// rung will need after the debounce elapses. A separate orientation probe
/// would re-open the file and re-walk the header and IFD0 for a value the cost
/// walk already had in its hand, and -- worse -- tempts the debounced pass into
/// a second native-loader round trip just to get it (invariant I6).
///
/// [cost] is null for "could not measure" (missing/unreadable/not a TIFF or
/// JPEG at all), which is deliberately distinct from [SourceCost.expensive]:
/// the caller resolves the undetermined case from the first bridge answer
/// rather than guessing a rung (frozen contract A-§2 rung 2).
///
/// [exifOrientation] is null whenever the probe could not establish one -- an
/// unmeasurable file, or a JPEG (whose orientation rides inside the bitstream
/// the decoder already reads, and which must not cost the hot path a walk).
typedef ProbeResult = ({SourceCost? cost, int? exifOrientation});

// `NativeImageLoad` is declared in `image_source_types.dart`; it used to be
// re-declared here structurally to avoid importing the preload controller.
// That workaround is gone -- the canonical typedef now lives in a file with
// no dependencies of its own, so there is no cycle to dodge.

/// The ONE place in the Dart pipeline that knows about file types.
///
/// Everything above it -- the scheduler, the payload cache, the two tier
/// providers -- is type-blind by construction (user decision D3/D4). Design
/// authority: `docs/logs/2026-08-23/image-pipeline-redesign-handover.md` §3.1.
class PhotoSource {
  const PhotoSource({
    required this.loader,
    this.dngDecoder,
    this.orientingDngDecoder,
    required this.payloadEncoder,
    this.pointerPayloadEncoder,
    this.pointerYuv420PayloadEncoder,
    this.compositeGate = immediateCompositeGate,
  });

  final NativeImageLoad loader;

  /// Pacing seam for the UI-isolate compositing/upload steps this class
  /// triggers (contract deliverable 2). Defaults to no pacing, so every
  /// existing construction behaves exactly as before.
  final CompositeGate compositeGate;

  /// Null when no RAW decoder is available. Every use is guarded by step 3b:
  /// no decoder (or a throwing one) is a genuine permanent miss (M6 U-12
  /// ruling) -- there is no legacy channel left to degrade to, so the caller
  /// records `payload: null, deferred: false` exactly as any other
  /// unrecoverable file.
  final DngFullDecoder? dngDecoder;

  /// Task 8 (native-rotation-spec): the orienting sibling of [dngDecoder].
  /// When non-null, [decodePhase]/[decodePhaseExpensive] call this instead of
  /// [dngDecoder], passing the declared EXIF orientation so a RAW frame can
  /// come back already oriented. Null (every existing construction site) is
  /// the byte-identical legacy path -- [dngDecoder] is used exactly as today.
  final DngOrientingFullDecoder? orientingDngDecoder;

  /// Phase 13: turns the decoded RAW's FULL-RESOLUTION pixels into the single
  /// JPEG bitstream the item retains, so a no-preview RAW becomes the same
  /// cache citizen as a JPG at both tiers.
  ///
  /// REQUIRED since compressed-residency v2 Task 2 (spec §3.6): the previous
  /// nullable form let a binding retain uncompressed pixels as the long-lived
  /// payload purely by configuration, which spec §3.1 forbids. A test whose
  /// intent is the old decode-only path binds an encoder that THROWS
  /// (`throwingPayloadEncoder` in `test/support/preload_fixtures.dart`) --
  /// `reencodePayload`'s catch exit yields the same fallback payload, so the
  /// behaviour is reachable per test but never by omission.
  final PayloadEncoder payloadEncoder;

  /// R2b (gc-remediation, WP3 production wiring): the pointer-based sibling
  /// used ONLY when [SourceDecode.nativeAddress] is non-zero AND
  /// [SourceDecode.fullRes]'s `image` is null (the identity path -- see
  /// [encodePhase]'s dartdoc). Null means "no pointer path available",
  /// which is every existing test binding and every rotated decode: both
  /// keep using [payloadEncoder] on the copied bytes, byte-for-byte as
  /// before this field existed.
  final PointerPayloadEncoder? pointerPayloadEncoder;

  /// 2026-09-20 direct-yuv420-encode contract (Option D): encodes the
  /// decoder's PLANAR output straight to JPEG, before the upconvert seam runs.
  ///
  /// Null means "no direct-yuv420 path available" -- every existing test
  /// binding.
  /// A null here (or a throw from it) keeps the pre-existing behaviour
  /// exactly: materialise, then the rgba8 pointer or byte arm.
  final PointerYuv420PayloadEncoder? pointerYuv420PayloadEncoder;

  /// Every ENCODED bitstream this class emits goes through here, so a JPG's
  /// bytes, an embedded preview and a decoded RAW all become the same q70
  /// payload (USER RULING 2026-08-30, contract D5: "ALL items").
  ///
  /// There is no longer a wrap-only arm: [normalizeEncodedPayload] has its own
  /// small-input passthrough and its own "not actually smaller" refusal, so a
  /// small or already-tight bitstream still comes back as its original bytes
  /// -- this is not a new re-encode for those inputs.
  Future<SourcePayload> _normalizedEncoded(Uint8List bytes) async =>
      normalizeEncodedPayload(encoded: bytes, encoder: payloadEncoder);

  /// OPTION D gate: may [encodePhase] encode this frame straight from its
  /// planar buffer, deferring the upconvert seam until after?
  ///
  /// Every conjunct is load-bearing:
  /// - an encoder must exist, or there is nothing to defer FOR;
  /// - [canEncodePlanarDirectly] must hold: the frame is planar AND
  ///   native-backed. An rgba8 decode has no direct entry to take, and a
  ///   Dart-heap frame has no pointer to give one;
  /// - the frame must NOT need a GPU pass. The rotated arm's ordering is
  ///   deliberately untouched by this contract, and its `fullRes.rgba` is a
  ///   readback that aliases nothing planar anyway.
  bool _canDeferUpconvert(DecodedRgba decoded, int exifOrientation) =>
      pointerYuv420PayloadEncoder != null &&
      canEncodePlanarDirectly(decoded) &&
      !fullResNeedsGpuPass(
        declared: exifOrientation,
        applied: decoded.appliedOrientation,
      );

  /// Produces the decode-side half for [path] at [longEdge]: everything a RAW
  /// decode (or its cheap/fallback substitutes) yields BEFORE the re-encode.
  ///
  /// Steps, per §3.1:
  ///   1/2. the native bridge answers with an encoded bitstream (the file
  ///        itself for a JPEG, or the embedded preview it selected)
  ///   3.   no usable embedded JPEG -> RAW decode, immediately reduced to
  ///        window-resolution oriented pixels
  ///   3b.  no decoder, or the decoder threw -> permanent miss (no legacy
  ///        channel exists to fall back to, M6 U-12)
  ///   4.   nothing worked -> null payload, which the caller MUST record as a
  ///        permanent miss (see §3.4: this is the one path where a spinner
  ///        could otherwise strand forever)
  ///
  /// [allowExpensive] false stops at the discovery: the bridge is asked (which
  /// is how the cost is learned at all, and is the same single round trip the
  /// pre-M3 code made for every item in the window), but no RAW decode runs.
  /// The caller gets `observedCost: expensive` with a
  /// null payload and re-enqueues the item on the serial decode lane, whose
  /// task body is the only caller that passes true. Without this split, a
  /// probe-unmeasurable file would perform its FFI decode inline on whichever
  /// parallel window load happened to discover it, and a 9-step navigation
  /// burst would fire nine concurrent decodes -- which is what the lane, not a
  /// radius, now prevents.
  ///
  /// Split out of the old one-shot `load` (P3) so the JPEG re-encode can run
  /// OUTSIDE the `DecodeLane` slot: this method's body is exactly the old
  /// `load`'s body with the re-encode step removed -- see [SourceDecode] and
  /// [encodePhase].
  Future<SourceDecode> decodePhase(
    String path, {
    required int longEdge,
    bool allowExpensive = true,
  }) async {
    // F4/AC6: the loader is handed the SAME [longEdge] the frozen AD-033
    // comparison in [probeSource] used, instead of enforcing its own hardcoded
    // 2800. Two thresholds for one predicate is what routed probe-classified-
    // cheap items into full RAW decodes on a sub-2800 window.
    final result = await loader(
      path,
      purpose: ImageRequestPurpose.preview,
      targetLongEdge: longEdge,
    );
    switch (result) {
      case NativeImageBytes(:final bytes):
        return (
          encodedPayload: await _normalizedEncoded(bytes),
          pixelFallback: null,
          rawDecodeRan: false,
          // Deliberately NULL. `fullRes` means "pixels from the SAME FFI
          // decode that produced this payload"; the normaliser's ENGINE decode
          // is not that, and materialising it would cost a full-resolution
          // frame for every cheap item in the window -- `imageCacheBudgetBytes`
          // is sized for five, and this plan may not re-derive it. Cheap items
          // reach tier-2 through `TierTwoScheduler.publishFromPayload` like
          // every other item.
          fullRes: null,
          observedCost: SourceCost.cheap,
          deferred: false,
          exifOrientation: null,
          failureCode: null,
          nativeAddress: 0,
          nativeKeepAlive: null,
          pendingPlanarEncode: null,
        );

      case NativeImageNeedsRawDecode(
        :final exifOrientation,
        :final declaredPreviewsUnreadable,
      ):
        final decoder = dngDecoder;
        final orienting = orientingDngDecoder;
        if (decoder == null && orienting == null) {
          // D3 (docs/logs/2026-08-26/raw-support-contract.md): a missing
          // native library is a static platform property, decided HERE,
          // before any decoder is invoked -- never inferred from a caught
          // exception. No FFI work exists to defer, and no legacy channel
          // exists to fall back to any more (M6 U-12): a genuine permanent
          // miss, recorded immediately rather than left as a spinner.
          return (
            encodedPayload: null,
            pixelFallback: null,
            rawDecodeRan: false,
            fullRes: null,
            observedCost: SourceCost.expensive,
            deferred: false,
            exifOrientation: null,
            failureCode: kNoNativeDecoderCode,
            nativeAddress: 0,
            nativeKeepAlive: null,
          pendingPlanarEncode: null,
          );
        }
        if (!allowExpensive) {
          return (
            encodedPayload: null,
            pixelFallback: null,
            rawDecodeRan: false,
            fullRes: null,
            observedCost: SourceCost.expensive,
            deferred: true,
            exifOrientation: exifOrientation,
            failureCode: null,
            nativeAddress: 0,
            nativeKeepAlive: null,
          pendingPlanarEncode: null,
          );
        }
        OrientedFullRes? handedOut;
        try {
          // P0 (docs/logs/2026-09-05/pool-round-contract.md AC7 /
          // pipeline-architecture-v2.md §5-P0): `decode.ffi` measures the
          // native FFI decode call itself -- DELIBERATELY a different event
          // name from `materialize`, which is now emitted at the
          // architecture doc's own 4 sites (decoded_rgba_image_provider.dart,
          // raw_pixels_image.dart, tier_two_scheduler.dart,
          // sidebar_thumbnail_codec.dart) so the two measurements are not
          // conflated: this is FFI/decode wall time, `materialize` is the
          // GPU-texture/engine-buffer hand-off cost.
          final materializeStartUs = PerfLog.enabled ? PerfLog.us : 0;
          // Task 8: prefer the orienting seam when the caller wired one --
          // [decoder] is guaranteed non-null in the `else` arm because the
          // guard above only lets this try block run when at least one of
          // the two is non-null.
          final decoded = orienting != null
              ? await orienting(path, exifOrientation: exifOrientation)
              : await decoder!(path);
          if (PerfLog.enabled) {
            PerfLog.log(
              'decode.ffi|id=$path'
              '|bytes=${decoded.rgba.lengthInBytes}'
              '|dur_us=${PerfLog.us - materializeStartUs}',
            );
          }
          // OPTION D: hand the PLANAR frame to [encodePhase] untouched when it
          // can encode from it directly. No conversion may run first --
          // `materialiseRgba` releases the planar slot, and that slot is what
          // the direct encoder reads. On success [encodePhase] encodes,
          // releases the slot and produces no RGBA (q70-decouple R1).
          if (_canDeferUpconvert(decoded, exifOrientation)) {
            return (
              encodedPayload: null,
              // Built in [encodePhase], after the materialise that path owes:
              // a window-resolution fallback needs RGBA, which does not exist
              // yet at this point.
              pixelFallback: null,
              rawDecodeRan: true,
              fullRes: null,
              observedCost: SourceCost.expensive,
              deferred: false,
              // The bridge answer is the only orientation source for a file the
              // probe could not measure; carried so the caller memoises it and
              // the tier-2 file fallback can orient its own fresh decode.
              exifOrientation: exifOrientation,
              failureCode: null,
              nativeAddress: decoded.nativeAddress,
              nativeKeepAlive: decoded.nativeKeepAlive,
              pendingPlanarEncode: (
                frame: decoded,
                exifOrientation: exifOrientation,
                longEdge: longEdge,
              ),
            );
          }
          final fullRes = await decodedRgbaToOrientedFullRes(
            decoded,
            exifOrientation: exifOrientation,
            gate: compositeGate,
          );
          handedOut = fullRes;
          // LAZY (WP1). Identical arguments to the eager call this replaces,
          // captured at the same point in the same scope. The closure captures
          // only objects this record ALREADY keeps alive across the encode --
          // `decoded` aliases `fullRes.rgba` on the identity path, and
          // `fullRes.image` is held until publish on the rotated path -- so it
          // extends NO lifetime. Invoked at most once, and only by
          // `reencodePayload`'s failure exits.
          Future<PixelPayload> buildFallback() {
            pixelFallbackBuilds++;
            return fullRes.image == null
                ? decodedRgbaToPixelPayload(
                    decoded,
                    exifOrientation: exifOrientation,
                    longEdge: longEdge,
                    gate: compositeGate,
                  )
                : pixelPayloadFromOrientedImage(
                    fullRes.image!,
                    longEdge: longEdge,
                    gate: compositeGate,
                  );
          }

          debugPixelFallbackRetained++;
          return (
            encodedPayload: null,
            pixelFallback: buildFallback,
            rawDecodeRan: true,
            fullRes: fullRes,
            observedCost: SourceCost.expensive,
            deferred: false,
            exifOrientation: exifOrientation,
            failureCode: null,
            nativeAddress: decoded.nativeAddress,
            nativeKeepAlive: decoded.nativeKeepAlive,
            pendingPlanarEncode: null,
          );
        } catch (e) {
          // The miss below carries no reason, so this line is the only trace
          // of WHY the decode failed (a silent swallow here hid a Windows
          // worker-isolate crash behind blank thumbnails, 2026-09-30).
          debugPrint(
            'halcyon.decode.threw|path=$path|$e',
          );
          // Step 3b. A throwing decoder is NOT the D3 no-native-decoder state.
          // [failureCodeForDecodeThrow] splits it: a verdict on the file
          // (parse failed / unsupported) is the permanent null-payload miss,
          // any other throw carries [kTransientDecodeFailureCode] and is not
          // latched.
          //
          // This is the point where the AD-022 verdict is finally FORMED
          // (user ruling 2026-08-26). The loader no longer pre-empts a
          // container whose declared previews are all unreadable; it routes it
          // here and carries the finding on `declaredPreviewsUnreadable`. Only
          // now, with the decode outcome known, can the two states be told
          // apart:
          //   - previews unreadable AND the decode also failed -> the
          //     container really is broken: DNG_PARSE_FAILED.
          //   - anything else that failed to decode -> the uniform miss, code
          //     null, exactly as before.
          // A file whose previews are unreadable but whose sensor data decodes
          // never reaches this catch at all, which is the whole point of the
          // override: it renders instead of being called broken.
          //
          // I-DISPOSE: nothing downstream will ever see this record, so the
          // handle has no other owner.
          handedOut?.image?.dispose();
          return (
            encodedPayload: null,
            pixelFallback: null,
            rawDecodeRan: false,
            fullRes: null,
            observedCost: SourceCost.expensive,
            deferred: false,
            exifOrientation: null,
            failureCode: failureCodeForDecodeThrow(
              e,
              declaredPreviewsUnreadable: declaredPreviewsUnreadable,
            ),
            nativeAddress: 0,
            nativeKeepAlive: null,
          pendingPlanarEncode: null,
          );
        }

      case NativeImageFailure():
        // No native bridge succeeded (including MISSING_PLUGIN on a platform
        // with no bridge at all). The pure-Dart embedded-JPEG walker is the
        // last resort; a null here is a genuine "unreadable".
        final recovered = await fallbackAfterNativeFailure(path);
        return (
          encodedPayload: recovered == null
              ? null
              : await _normalizedEncoded(recovered),
          pixelFallback: null,
          rawDecodeRan: false,
          fullRes: null,
          observedCost: recovered == null ? null : SourceCost.cheap,
          deferred: false,
          exifOrientation: null,
          failureCode: null,
          nativeAddress: 0,
          nativeKeepAlive: null,
          pendingPlanarEncode: null,
        );
    }
  }

  /// Runs the expensive half after an earlier pass already received
  /// `NativeImageNeedsRawDecode` and carried [exifOrientation] forward. This
  /// is the I6-preserving path: the serial lane's retry must not re-ask the
  /// native bridge for the same answer just to get the orientation back.
  ///
  /// Same P3 split as [decodePhase] -- see [SourceDecode] and [encodePhase].
  Future<SourceDecode> decodePhaseExpensive(
    String path, {
    required int longEdge,
    required int exifOrientation,
  }) async {
    final decoder = dngDecoder;
    final orienting = orientingDngDecoder;
    if (decoder == null && orienting == null) {
      // D3: decided before invoking anything, same as [decodePhase]'s arm
      // above -- see its comment. In practice this arm is unreachable today
      // (a null decoder never defers in [decodePhase], so there is nothing
      // for this resumed pass to reach), but it is kept symmetric with
      // [decodePhase] rather than left to silently diverge if that invariant
      // ever changes.
      return (
        encodedPayload: null,
        pixelFallback: null,
        rawDecodeRan: false,
        fullRes: null,
        observedCost: SourceCost.expensive,
        deferred: false,
        exifOrientation: null,
        failureCode: kNoNativeDecoderCode,
        nativeAddress: 0,
        nativeKeepAlive: null,
          pendingPlanarEncode: null,
      );
    }
    OrientedFullRes? handedOut;
    try {
      // P0 -- `decode.ffi`, see the matching comment in [decodePhase]'s try block.
      final materializeStartUs = PerfLog.enabled ? PerfLog.us : 0;
      // Task 8: same orienting-seam preference as [decodePhase] -- see its
      // comment on why [decoder]'s null-assert is safe here.
      final decoded = orienting != null
          ? await orienting(path, exifOrientation: exifOrientation)
          : await decoder!(path);
      if (PerfLog.enabled) {
        PerfLog.log(
          'decode.ffi|id=$path'
          '|bytes=${decoded.rgba.lengthInBytes}'
          '|dur_us=${PerfLog.us - materializeStartUs}',
        );
      }
      // OPTION D -- see [decodePhase]'s RAW arm. The two arms must not
      // diverge: they are the same decode reached by two entry points.
      if (_canDeferUpconvert(decoded, exifOrientation)) {
        return (
          encodedPayload: null,
          pixelFallback: null,
          rawDecodeRan: true,
          fullRes: null,
          observedCost: SourceCost.expensive,
          deferred: false,
          exifOrientation: null,
          failureCode: null,
          nativeAddress: decoded.nativeAddress,
          nativeKeepAlive: decoded.nativeKeepAlive,
          pendingPlanarEncode: (
            frame: decoded,
            exifOrientation: exifOrientation,
            longEdge: longEdge,
          ),
        );
      }
      final fullRes = await decodedRgbaToOrientedFullRes(
        decoded,
        exifOrientation: exifOrientation,
        gate: compositeGate,
      );
      handedOut = fullRes;
      // LAZY (WP1) -- see the identical closure in [decodePhase]'s RAW arm for
      // the lifetime argument. The two arms must not diverge: they are the
      // same decode reached by two entry points.
      Future<PixelPayload> buildFallback() {
        pixelFallbackBuilds++;
        return fullRes.image == null
            ? decodedRgbaToPixelPayload(
                decoded,
                exifOrientation: exifOrientation,
                longEdge: longEdge,
                gate: compositeGate,
              )
            : pixelPayloadFromOrientedImage(
                fullRes.image!,
                longEdge: longEdge,
                gate: compositeGate,
              );
      }

      debugPixelFallbackRetained++;
      return (
        encodedPayload: null,
        pixelFallback: buildFallback,
        rawDecodeRan: true,
        fullRes: fullRes,
        observedCost: SourceCost.expensive,
        deferred: false,
        exifOrientation: null,
        failureCode: null,
        nativeAddress: decoded.nativeAddress,
        nativeKeepAlive: decoded.nativeKeepAlive,
        pendingPlanarEncode: null,
      );
    } catch (e) {
      // Same trace as [decodePhase]'s RAW arm -- the two must not diverge.
      debugPrint(
        'halcyon.decode.threw|path=$path|$e',
      );
      // Classified like [decodePhase]'s RAW arm (one function): only a verdict
      // on the file is a permanent miss, any other throw is transient.
      handedOut?.image?.dispose();
      return (
        encodedPayload: null,
        pixelFallback: null,
        rawDecodeRan: false,
        fullRes: null,
        observedCost: SourceCost.expensive,
        deferred: false,
        exifOrientation: null,
        failureCode: failureCodeForDecodeThrow(e),
        nativeAddress: 0,
        nativeKeepAlive: null,
          pendingPlanarEncode: null,
      );
    }
  }

  /// The second half of an expensive load: turn the decode's FULL-RESOLUTION
  /// pixels into the single bitstream the item retains.
  ///
  /// Split out of [decodePhase] so it can run off the `DecodeLane`. It never
  /// disposes `decode.fullRes.image` -- that handle's owner is whoever
  /// publishes it (see [SourceOutcome.fullRes]'s ownership note).
  Future<SourceOutcome> encodePhase(SourceDecode decode) async {
    SourceOutcome outcomeWith(SourcePayload? payload) => (
          payload: payload,
          observedCost: decode.observedCost,
          deferred: decode.deferred,
          exifOrientation: decode.exifOrientation,
          fullRes: decode.fullRes,
          failureCode: decode.failureCode,
        );

    final ready = decode.encodedPayload;
    if (ready != null) return outcomeWith(ready);
    // OPTION D, and it must come BEFORE the `fallback == null` exit below: a
    // deferred decode deliberately carries no thunk (a window-resolution
    // fallback needs RGBA, which does not exist until this method materialises
    // it). Reaching that exit would drop the frame -- no payload, no publish,
    // and a planar slot that never returns to the pool.
    final pending = decode.pendingPlanarEncode;
    if (pending != null) return await _encodePlanarPayload(decode, pending);
    final fallback = decode.pixelFallback;
    // Covers the deferred hand-off, the no-decoder verdict, the decoder-threw
    // miss and the unrecoverable NativeImageFailure -- all of which have
    // nothing to encode and must keep their fields exactly as decoded.
    if (fallback == null) return outcomeWith(null);
    // WP1: from here on this method owns the thunk, and every exit below
    // either invokes it or drops it -- so the decode record stops being a
    // reachable holder of the decoded frame either way.
    debugPixelFallbackRetained--;
    final fullRes = decode.fullRes;
    // R2b: the pointer path is only valid when `fullRes.rgba` really IS the
    // native-backed buffer the forwarded address describes.
    //
    // THAT ADDRESS COMES FROM `fullRes`, NOT FROM `decode` (mem8 T15a defect,
    // 2026-09-20). `decode.nativeAddress` is the PRE-SEAM frame's address; once
    // the decoder emits yuv420, `materialiseRgba` upconverts into a different
    // pooled slot and releases the planar one, so forwarding it handed the encoder a
    // freed 1.5 B/px buffer to read `w*h*4` from -- a use-after-free plus a
    // 2.67x overrun that crashed on every RAW file. `fullRes` carries the
    // address of the buffer it actually holds, which cannot drift out of step
    // with `fullRes.rgba` the way a second frame's field can.
    //
    // `fullRes.image == null` is still checked, and still for its original
    // reason: on the rotated path `fullRes.rgba` is a fresh `toByteData` GPU
    // readback with no native backing. That path now also reports address 0,
    // so the two conditions agree -- belt and braces, deliberately kept.
    final usePointer = fullRes != null &&
        fullRes.image == null &&
        fullRes.nativeAddress != 0;
    // PHASE 13 (one buffer, user ruling 2026-08-30) -- UNCHANGED by WP1. The
    // re-encode still happens HERE, before the outcome exists, so the payload
    // the controller writes to the cache is already final: publishing a
    // PixelPayload and swapping it later would change payload object identity
    // and orphan the ImageCache key and the tier-2 registry entry keyed
    // on it. WP1 changes only WHEN the fallback CANDIDATE is built, never when
    // a payload is published.
    return outcomeWith(
      await reencodePayload(
        encoder: payloadEncoder,
        fallback: fallback,
        fullRes: fullRes == null
            ? null
            : (
                rgba: fullRes.rgba,
                width: fullRes.width,
                height: fullRes.height,
              ),
        pointerEncoder: pointerPayloadEncoder,
        nativeAddress: usePointer ? fullRes.nativeAddress : 0,
        keepAlive: usePointer ? fullRes.nativeKeepAlive : null,
        nativeBytes: usePointer ? fullRes.nativeBytes : 0,
      ),
    );
  }

  /// R1 (q70-decouple, 2026-09-29): encode the PLANAR frame into the q70
  /// payload, release the planar slot, and produce NO RGBA.
  ///
  /// This method used to end with an unconditional `materialiseRgba` whose
  /// only consumer was the piggyback publish -- so every out-of-window decode
  /// paid a 96.6 MB (24 MP) conversion and threw the result away. Tier-2
  /// display is now served by decoding the payload (R2), which makes decode,
  /// payload production and display three independent stages.
  ///
  /// The DEGRADE arm below still materialises RGBA, because the rgba8/byte
  /// fallback encoders read it. That is R8, not a leftover.
  Future<SourceOutcome> _encodePlanarPayload(
    SourceDecode decode,
    ({DecodedRgba frame, int exifOrientation, int longEdge}) pending,
  ) async {
    final frame = pending.frame;
    final encoder = pointerYuv420PayloadEncoder;

    // STEP 1 -- the direct encode, while the planar slot is still alive.
    Uint8List? jpeg;
    final startUs = PerfLog.enabled ? PerfLog.us : 0;
    if (PerfLog.enabled) {
      PerfLog.log(
        'reencode.submit|id=${identityHashCode(frame.rgba)}'
        '|path=yuv420|bytes=${frame.rgba.lengthInBytes}',
      );
    }
    try {
      // `srcCapacity` is the REAL readable extent of this buffer, never
      // `w*h*1.5` recomputed here -- the native entry's `-412` check is only
      // meaningful when handed the true figure.
      jpeg = await encoder!(
        nativeAddress: frame.nativeAddress,
        srcCapacity: frame.rgba.lengthInBytes,
        width: frame.width,
        height: frame.height,
        quality: kReencodeJpegQuality,
        keepAlive: frame.nativeKeepAlive,
      );
      if (jpeg.isEmpty) jpeg = null;
    } catch (e) {
      // LOUD, by contract. Every direct-encode failure lands here and
      // degrades to the byte/rgba8 arms below -- but a degrade
      // that left no trace would be indistinguishable from the feature
      // working, which is the exact shape of the two defects this campaign
      // already produced.
      jpeg = null;
      if (PerfLog.enabled) {
        PerfLog.log('reencode.degrade|path=yuv420|reason=$e');
      }
    }
    if (jpeg == null) noteReencodeFallback();
    if (PerfLog.enabled) {
      PerfLog.log(
        'reencode.end|id=${identityHashCode(frame.rgba)}'
        '|dur_us=${PerfLog.us - startUs}|bytes=${jpeg?.length ?? 0}',
      );
    }

    SourceOutcome outcomeWith(SourcePayload? payload, OrientedFullRes? fullRes) => (
          payload: payload,
          observedCost: decode.observedCost,
          deferred: decode.deferred,
          exifOrientation: decode.exifOrientation,
          fullRes: fullRes,
          failureCode: decode.failureCode,
        );

    if (jpeg != null) {
      // THE DECOUPLING. The planar slot's last reader was the encoder above,
      // so it goes back here -- not inside a conversion nothing consumes.
      frame.releaseNative?.call();
      return outcomeWith(
        EncodedPayload(jpeg, width: frame.width, height: frame.height),
        null,
      );
    }

    // ---- DEGRADED (R8). Only here does RGBA still exist. ----
    final fullRes = await decodedRgbaToOrientedFullRes(
      frame,
      exifOrientation: pending.exifOrientation,
      gate: compositeGate,
    );
    // R6: the fallback builder is handed the MATERIALISED frame, never the
    // planar source. `materialiseRgba` returns an rgba8 frame unchanged at its
    // first line, so nothing converts twice and nothing re-reads the planar
    // slot `decodedRgbaToOrientedFullRes` just released. This replaces the
    // Expando memo T3 deletes.
    final materialised = DecodedRgba(
      rgba: fullRes.rgba,
      width: fullRes.width,
      height: fullRes.height,
      nativeAddress: fullRes.nativeAddress,
      nativeKeepAlive: fullRes.nativeKeepAlive,
      releaseNative: null, // ownership stays with `fullRes`
      appliedOrientation: pending.exifOrientation,
    );
    Future<PixelPayload> buildFallback() {
      pixelFallbackBuilds++;
      return decodedRgbaToPixelPayload(
        materialised,
        exifOrientation: pending.exifOrientation,
        longEdge: pending.longEdge,
        gate: compositeGate,
      );
    }

    final usePointer = fullRes.image == null && fullRes.nativeAddress != 0;
    return outcomeWith(
      await reencodePayload(
        encoder: payloadEncoder,
        fallback: buildFallback,
        fullRes: (
          rgba: fullRes.rgba,
          width: fullRes.width,
          height: fullRes.height,
        ),
        pointerEncoder: pointerPayloadEncoder,
        nativeAddress: usePointer ? fullRes.nativeAddress : 0,
        keepAlive: usePointer ? fullRes.nativeKeepAlive : null,
        nativeBytes: usePointer ? fullRes.nativeBytes : 0,
      ),
      fullRes,
    );
  }

  /// One-shot decode-and-encode. Retained verbatim in behaviour because every
  /// decode-only test binds it, and because non-lane callers have no reason to
  /// split the two halves.
  Future<SourceOutcome> load(
    String path, {
    required int longEdge,
    bool allowExpensive = true,
  }) async => encodePhase(
        await decodePhase(
          path,
          longEdge: longEdge,
          allowExpensive: allowExpensive,
        ),
      );

  /// One-shot twin of [loadExpensive]'s original contract -- see [decodePhase].
  Future<SourceOutcome> loadExpensive(
    String path, {
    required int longEdge,
    required int exifOrientation,
  }) async => encodePhase(
        await decodePhaseExpensive(
          path,
          longEdge: longEdge,
          exifOrientation: exifOrientation,
        ),
      );

  /// Measures [path] from its CONTENT in ONE bounded walk, reading at most a
  /// few tens of KB and never a JPEG strip.
  ///
  /// This is THE probe seam: the single call that answers both of the pipeline's
  /// pre-load questions (see [ProbeResult]). There is deliberately no second
  /// entry point for orientation -- one walk, both answers, so an expensive
  /// item can reach the decoder after the debounce without any further loader
  /// or channel call (invariant I6).
  ///
  /// The cost half replaces the `.dng` extension test that decided the rung
  /// before M3 and was wrong 13 times in 14. It also gets non-DNG raw formats
  /// for free: the walker only checks the TIFF magic, never the extension.
  static Future<ProbeResult> probeSource(
    String path, {
    required int longEdge,
    void Function(int byteCount)? onDiskRead,
  }) async {
    // ONE open, ONE walk, both answers. Steps 1 and 2 of §3.1 both happen
    // inside this single call: the JPEG magic check (two bytes and out, so the
    // hot path stays free -- design §5) and, for a TIFF/DNG, the IFD walk that
    // finds the biggest embedded JPEG without reading it AND picks up IFD0's
    // orientation on the way past.
    //
    // The magic check deliberately does NOT live here any more. Peeking at the
    // first two bytes through a handle of this layer's own turned a one-open
    // probe into a two-open one, which is what test TC-090 counts.
    //
    // Every read goes through [onDiskRead], so the AC14 budget covers the
    // combined probe rather than only its cost half.
    final content = await DngEmbeddedJpegExtractor.probeContent(
      path,
      onDiskRead: onDiskRead,
    );
    if (content == null) return (cost: null, exifOrientation: null);
    if (content.jpegBitstream) {
      return (cost: SourceCost.cheap, exifOrientation: null);
    }
    // FROZEN threshold (user ruling 2026-08-27, recorded in memory.md AD-033):
    // any embedded preview smaller than the viewport's physical pixels means a
    // full RAW decode. This must never be loosened — no tolerance factor, no
    // "close enough". A sub-viewport preview scaled up is visibly blurry;
    // waiting for the decode is better.
    return (
      cost: content.largestLongEdge >= longEdge
          ? SourceCost.cheap
          : SourceCost.expensive,
      exifOrientation: content.orientation,
    );
  }

  /// Last-resort preview recovery after the native preview channel has already
  /// failed entirely (`NativeImageFailure`), via the pure-Dart embedded-JPEG
  /// extractor -- additive, and only reachable when native extraction already
  /// failed, so it never fires on a platform where native extraction
  /// succeeded (macOS unaffected).
  ///
  /// Extension gate removed (M6 F-08): the walker keys on the TIFF magic and
  /// self-rejects anything else, so .arw/.cr2/.nef/.orf/.rw2 embedded
  /// previews are recoverable on every platform. Non-TIFF input returns
  /// null exactly as before.
  static Future<Uint8List?> fallbackAfterNativeFailure(String path) async {
    return DngEmbeddedJpegExtractor.extractFullSizeEmbeddedJpegFromFile(path);
  }
}

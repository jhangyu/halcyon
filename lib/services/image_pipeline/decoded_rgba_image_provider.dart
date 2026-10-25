import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ceyx/ceyx.dart';
import 'package:ffi/ffi.dart' show malloc;
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../perf/perf_log.dart';
import 'dng_decode_contract.dart';
import 'exif_orientation.dart';
import 'idle_publish_scheduler.dart';
import 'photo_payload.dart';

/// Turns a [DecodedRgba] (RGBA8 straight from the native DNG decoder) into a
/// display-ready [ui.Image], applying EXIF orientation.
///
/// The decoder deliberately does NOT read or apply EXIF Orientation (see the
/// round-3b handover §6), so it has to happen here or every portrait phone
/// DNG shows up sideways.
///
/// Ownership: the returned [ui.Image] belongs to the CALLER, which must
/// [ui.Image.dispose] it. At 4080x3056 RGBA8 that handle is ~50MB, so
/// dropping it on the floor is a leak, not a nit. The intermediate
/// unoriented image is owned by this function and disposed here.
Future<ui.Image> decodedRgbaToImage(
  DecodedRgba decodedIn, {
  required int exifOrientation,
  CompositeGate gate = immediateCompositeGate,
}) async {
  // mem8 T15a: the seam, FIRST, before anything branches. See materialiseRgba.
  final rgba = await materialiseRgba(decodedIn);
  // PACED BEFORE ALLOCATION (contract deliverable 2). The slot is bought here,
  // where this function owns nothing, and not around the compositing call
  // below: a slow or never-granted slot must not be able to leave a ~50MB
  // `ui.Image` parked with no owner. AC7: an identity orientation composites
  // nothing, so it buys nothing.
  final residual = residualExifOrientation(
    declared: exifOrientation,
    applied: rgba.appliedOrientation,
  );
  // SR-4 (mem8 T8 follow-up, reviewer SF-1): `finally`, not a bare line after
  // the materialize. A throw from `gate()` (a refused pacing slot) or from
  // `_imageFromPixels` (the buffer/dimension guard) used to leave the function
  // ABOVE the release, so the slot came back only when the GC ran ceyx's
  // safety-net `Finalizer` -- the GC-dependent return SR-4 deletes, surviving
  // on the failure branch. On the success branch this releases at exactly the
  // same point it did before.
  late final ui.Image raw;
  try {
    if (!_ExifTransform.forOrientation(residual).isIdentity) {
      await gate();
    }
    raw = await _imageFromPixels(rgba);
  } finally {
    rgba.releaseNative?.call();
  }
  // SR-4 (mem8 T8), chain audit B.7b(1): the LAST READ of the pooled slot on
  // the catch-up upgrade path, so it goes back at the `finally` above.
  //
  // Before this line nobody released it at all: `_upgradeFullRes`
  // (tier_two_scheduler.dart) decodes a RAW file, hands the frame here, and
  // never had a release site -- the slot came back only when the garbage
  // collector eventually ran ceyx's safety-net `Finalizer`. That is the
  // GC-dependent return SR-4 exists to delete, and it is why
  // `CeyxNativeBufferPool.debugFinalizerReleases` is a defect counter rather
  // than a statistic.
  //
  // Placed HERE, not in a `finally` at the `_upgradeFullRes` call site: this
  // is the same reasoning as T7's Step 7.1 in the sibling function below. The
  // engine has copied the pixels by the time `_imageFromPixels` completes, so
  // this is the earliest sound point; releasing at the call site instead would
  // hold the slot across the compositing pass, re-creating in miniature the
  // late-release shape SR-3 just removed, and would leave every future caller
  // of this function to remember the rule. `applyExifOrientation` below reads
  // `raw`, never `rgba.rgba`.
  late final ui.Image oriented;
  try {
    oriented = await applyExifOrientation(raw, residual);
  } catch (_) {
    raw.dispose();
    rethrow;
  }
  // applyExifOrientation never disposes, and returns `src` itself for the
  // identity case -- so only dispose the intermediate when it really is a
  // separate image.
  if (!identical(oriented, raw)) raw.dispose();
  return oriented;
}

/// Applies EXIF [orientation] (1..8) to [src].
///
/// **The caller owns both images**: this function never disposes anything,
/// including [src]. For orientation 1 (and for any unrecognised value -- an
/// unknown orientation tag is not a reason to refuse to show the photo) it
/// returns [src] ITSELF, so callers must use [identical] before disposing an
/// intermediate.
/// NOT gated: pacing is bought by the three entry points above, BEFORE they
/// allocate. Adding a gate here would charge two slots for one pass.
Future<ui.Image> applyExifOrientation(ui.Image src, int orientation) async {
  final transform = _ExifTransform.forOrientation(orientation);
  if (transform.isIdentity) return src;
  // ponytail: re-render through the GPU rather than permuting the 50MB byte
  // buffer on the Dart heap. Costs one transient extra ui.Image; a Dart-side
  // rotate would allocate the same 50MB AND be slower.
  return _applyTransform(src, transform);
}

// --- mem8 T15a: the yuv420 -> RGBA8 materialisation seam (SR-12) ----------

/// Test seam: how many times the seam actually ran the upconvert. Reset by the
/// tests that assert convert-once.
@visibleForTesting
int debugUpconvertCount = 0;

/// Test seam: how many pooled destination slots the seam acquired.
@visibleForTesting
int debugUpconvertPoolAcquireCount = 0;

/// Test seam for the pooled destination allocator (T15a step 4). Non-null only
/// in tests; production always goes to `CeyxNativeBufferPool.shared`.
@visibleForTesting
Future<CeyxNativeBuffer> Function(int bytes)? debugUpconvertAcquire;

/// Test seam for the release of a pooled destination slot.
@visibleForTesting
void Function(CeyxNativeBuffer buffer)? debugUpconvertRelease;

/// Test seam for the native converter itself (T13's single implementation).
/// Non-null only in tests — Dart must NEVER open-code the colour maths, so
/// this is an injection point, not an alternative implementation (SR-11).
@visibleForTesting
void Function({
  required int srcAddress,
  required int srcCapacity,
  required int dstAddress,
  required int dstCapacity,
  required int width,
  required int height,
})? debugUpconvertConverter;

/// Resets every seam counter and override. For `tearDown`.
@visibleForTesting
void debugResetUpconvertSeam() {
  debugUpconvertCount = 0;
  debugUpconvertPoolAcquireCount = 0;
  debugUpconvertAcquire = null;
  debugUpconvertRelease = null;
  debugUpconvertConverter = null;
}

/// Returns [decoded] in RGBA8, converting through ceyx's SINGLE native
/// upconvert when the decoder produced planar yuv420 (mem8 T15a, SR-11/SR-12).
///
/// THE SEAM SITS AT THE CONVERSION POINTS, NOT AT `_imageFromPixels` (T15a.2).
/// Two of the three public producers in this file short-circuit AROUND that
/// private helper and hand back `decoded.rgba` directly, so a seam placed
/// there alone would emit planar yuv bytes from both short-circuit arms — a
/// defect that yields plausible-looking garbage rather than a crash. Every
/// public entry point therefore calls this FIRST, before it branches.
///
/// NO FORMAT BRANCH EXISTS ABOVE THIS FUNCTION (T15a step 2, R-L). Every RAW
/// decode path — including the 200 px sidebar thumbnail — requests yuv420 and
/// converts here. The per-tile conversion cost on the thumbnail path is a
/// KNOWINGLY ACCEPTED TRADE, not an oversight: uniformity is the design, and
/// one "optimised" exemption reintroduces the mixed-format lane problem R-D
/// made moot. Do not add a branch back.
///
/// OWNERSHIP. On the converting path the SOURCE slot is released as soon as
/// the converter has read it — that read is its last — and the returned frame
/// owns a POOLED destination slot whose `releaseNative` is idempotent. The
/// existing release sites (`decodedRgbaToImage`'s `finally`,
/// `decodedRgbaToOrientedFullRes`'s `finally` and its identity short-circuit's
/// record, `_finishOffLane`'s callback) therefore keep working unchanged: they
/// were always "release whatever this frame carries", and after the seam the
/// frame they see carries the destination.
///
/// Destinations come from a never-waiting pool acquire (inlined below) and NEVER from a fresh Dart
/// allocation (T15a step 4) — otherwise the campaign trades arena residency
/// for GC pressure, which is the opposite of SR-12's point. The slot size goes
/// through `ceyxOutputFormatByteCount`, never open-coded arithmetic.
///
/// THE INVARIANT OF THIS FILE (2026-09-21 deadlock fix, design G): **no
/// acquire in [materialiseRgba] may await the shared pool while that function
/// already holds a buffer from it.** See the DEADLOCK INVARIANT comment at the
/// acquire site.
Future<DecodedRgba> materialiseRgba(DecodedRgba decoded) async {
  if (decoded.format == CeyxOutputFormat.rgba8) return decoded;

  // R6 (q70-decouple, 2026-09-29): the convert-once Expando memo is GONE.
  // It existed for one caller pair -- the encode-failure degrade arm, which
  // reached this function twice for the same frame -- and it did so by
  // handing out a frame whose pooled slot a previous consumer may already
  // have released (the GC-5 stale-memo hazard). That arm now passes the
  // MATERIALISED frame downstream (`photo_source.dart`), which returns at
  // the line above without converting, so the memo has no remaining consumer.
  // Every surviving caller is the single entry point of its own producer.

  // Sized through the FROZEN contract entry, both sides. The `ceil(w/2)` term
  // inside the yuv420 arm is load-bearing: an odd-dimension frame sized with
  // `(w/2)*(h/2)` under-allocates and the converter reads past the source.
  final srcBytes = ceyxOutputFormatByteCount(
    decoded.format,
    decoded.width,
    decoded.height,
  );
  // This function owns the source slot from here (the `finally` below returns
  // it on success), so every throw before that `try` returns it too.
  if (decoded.rgba.length != srcBytes) {
    decoded.releaseNative?.call();
    throw ArgumentError(
      'DecodedRgba buffer is ${decoded.rgba.length} bytes but '
      '${decoded.width}x${decoded.height} ${decoded.format.name} needs '
      '$srcBytes',
    );
  }
  final dstBytes = ceyxOutputFormatByteCount(
    CeyxOutputFormat.rgba8,
    decoded.width,
    decoded.height,
  );

  // DEADLOCK INVARIANT, PRESERVED (2026-09-21 design G; OQ-A1 ruling
  // 2026-09-29): this acquire must NEVER await the shared pool, because
  // `decoded` is itself a pool slot -- awaiting here is "wait for a slot while
  // holding one", which at N >= cap deadlocked every holder
  // (`docs/logs/2026-09-21/h5-farm-verdict.md`, observed as checkedOut=8
  // waiters=11 idle=0 with zero upconverts completing). Only the old
  // helper's name was deleted; the behaviour lives here.
  // `acquireOrNull` is total and synchronous; its null is answered with
  // malloc + `adoptUnpooled` -- still POOL-OWNED (registered in `_byAddress`,
  // idempotent release, counted by `hasOutstandingCheckouts`) but occupying no
  // slot. An escape firing in steady state is a LEDGER-SIZING defect to
  // REPORT, not to absorb (`native_buffer_pool.dart:73-76`).
  final acquire = debugUpconvertAcquire ??
      (int bytes) async =>
          CeyxNativeBufferPool.shared.acquireOrNull(bytes) ??
          CeyxNativeBufferPool.shared
              .adoptUnpooled(malloc<ffi.Uint8>(bytes).address, bytes);
  debugUpconvertPoolAcquireCount++;
  final CeyxNativeBuffer dst;
  try {
    dst = await acquire(dstBytes);
  } catch (_) {
    decoded.releaseNative?.call();
    rethrow;
  }
  final dstView = ffi.Pointer<ffi.Uint8>.fromAddress(
    dst.address,
  ).asTypedList(dstBytes);

  var srcAddress = decoded.nativeAddress;
  CeyxNativeBuffer? stagedSrc;
  try {
    if (srcAddress == 0) {
      // The legacy Dart-heap arm (and any fake decoder) has no address to
      // hand the converter. Stage the bytes through a pooled slot rather than
      // refusing: the converter is native and takes pointers, and a throw here
      // would turn an A/B control arm into a crash.
      debugUpconvertPoolAcquireCount++;
      final staged = await acquire(srcBytes);
      stagedSrc = staged;
      ffi.Pointer<ffi.Uint8>.fromAddress(
        staged.address,
      ).asTypedList(srcBytes).setAll(0, decoded.rgba);
      srcAddress = staged.address;
    }
    // A non-zero rc surfaces as ceyx's ArgumentError, unmapped and uncaught.
    // READING ONE IF IT EVER FIRES (confirmed by T13's implementer against the
    // native source, six extents observed): `-301` means the DESTINATION could
    // not hold `w*h*4`, whereas `-1` covers a null pointer, a non-positive
    // extent, OR a SOURCE shorter than the yuv420 byte count. ceyx's binding
    // maps both to ArgumentError, so do not read `-1` as "bad argument" and go
    // looking at the dimensions — a short source lands there too.
    final convert = debugUpconvertConverter ?? ceyxYuv420ToRgba8;
    debugUpconvertCount++;
    convert(
      srcAddress: srcAddress,
      srcCapacity: srcBytes,
      dstAddress: dst.address,
      dstCapacity: dstBytes,
      width: decoded.width,
      height: decoded.height,
    );
  } catch (_) {
    (debugUpconvertRelease ?? CeyxNativeBufferPool.shared.release)(dst);
    rethrow;
  } finally {
    final release = debugUpconvertRelease ?? CeyxNativeBufferPool.shared.release;
    if (stagedSrc != null) release(stagedSrc);
    // The converter has read the source; that read was its last, so the
    // source slot goes back HERE rather than travelling with a frame that no
    // longer references it.
    decoded.releaseNative?.call();
  }

  var released = false;
  final materialised = DecodedRgba(
    rgba: dstView,
    width: decoded.width,
    height: decoded.height,
    nativeAddress: dst.address,
    nativeKeepAlive: dst,
    releaseNative: () {
      // Idempotent: more than one release site may reach this destination slot.
      if (released) return;
      released = true;
      (debugUpconvertRelease ?? CeyxNativeBufferPool.shared.release)(dst);
    },
    appliedOrientation: decoded.appliedOrientation,
  );
  return materialised;
}

/// The out-of-bounds guard, extracted so BOTH the engine path and the
/// short-circuit path enforce it. A length mismatch means the buffer and the
/// dimensions disagree; letting it through reads out of bounds in the engine,
/// and letting it through on the short-circuit path hands a mislabelled buffer
/// to the JPEG encoder, which trusts width*height to bound its scanline reads.
void _assertDecodedBufferLength(DecodedRgba decoded) {
  final expected = decoded.width * decoded.height * 4;
  if (decoded.rgba.length != expected) {
    throw ArgumentError(
      'DecodedRgba buffer is ${decoded.rgba.length} bytes but '
      '${decoded.width}x${decoded.height} RGBA8 needs $expected',
    );
  }
}

/// Debug-only: three sampled alpha bytes, not a full scan.
///
/// The short-circuit below returns the decoder's STRAIGHT RGBA where the
/// readback path returned PREMULTIPLIED rawRgba. The two agree exactly for
/// opaque pixels, which is every pixel the RAW decoders produce -- but that is
/// an assertion about ceyx's HEIF/JXL routes as well as its RAW route, and it
/// is cheaper to fail loudly here than to debug a colour shift later.
bool _sampledOpaque(Uint8List rgba) {
  if (rgba.length < 4) return true;
  final pixels = rgba.length ~/ 4;
  for (final p in <int>[0, pixels ~/ 2, pixels - 1]) {
    if (rgba[p * 4 + 3] != 0xFF) return false;
  }
  return true;
}

Future<ui.Image> _imageFromPixels(DecodedRgba decoded, {String? src}) {
  _assertDecodedBufferLength(decoded);
  final completer = Completer<ui.Image>();
  // P0 (docs/logs/2026-09-05/pool-round-contract.md AC7 /
  // pipeline-architecture-v2.md §5-P0): this is the architecture doc's own
  // materialize call site -- the RGBA buffer becomes a GPU-resident
  // `ui.Image` here. No photo id reaches this deep (only the raw pixel
  // buffer), so `identityHashCode(decoded.rgba)` stands in as a
  // per-call correlation id, same convention as payload_reencoder.dart.
  final materializeStartUs = PerfLog.enabled ? PerfLog.us : 0;
  final materializeId = PerfLog.enabled ? identityHashCode(decoded.rgba) : 0;
  ui.decodeImageFromPixels(
    decoded.rgba,
    decoded.width,
    decoded.height,
    ui.PixelFormat.rgba8888,
    (image) {
      if (PerfLog.enabled) {
        PerfLog.log(
          'materialize|id=$materializeId'
          '|bytes=${decoded.rgba.lengthInBytes}'
          '|dur_us=${PerfLog.us - materializeStartUs}'
          // `src=` (native-rotation-spec.md AC-9.1 fix cycle 1): APPEND-ONLY
          // field, existing fields/order frozen. Only the full-res call site
          // (decodedRgbaToOrientedFullRes) passes `src: 'fullres'` -- this is
          // the tag that lets tools/perf/analyze_perf.py's AC-9.1 gate count a
          // full-frame materialize directly instead of inferring it from a
          // downstream reencode.submit| line, which is silently absent when
          // the reencode is skipped/fails after materialize already ran.
          '${src != null ? '|src=$src' : ''}',
        );
      }
      completer.complete(image);
    },
  );
  return completer.future;
}

/// Reduces a freshly decoded RAW frame to window-resolution RGBA pixels,
/// applying EXIF [exifOrientation] and the downscale to [longEdge] in the SAME
/// GPU pass, and disposes every intermediate.
///
/// This is `PhotoSource` step 3, and it is what makes RAW items affordable to
/// retain (design §3.1/§3.2). The decoder hands back a full-resolution frame --
/// 4080x3056 RGBA8 is ~50MB, and the FFI call that produced it cost 61-406ms --
/// which is far too expensive to keep nine of. What survives this function is
/// the window-resolution buffer only (at 2800px long edge, ~14MB), from which
/// the displayed image rebuilds in a memcpy plus a GPU upload.
///
/// Nothing is left owned by the caller: both `ui.Image` intermediates are
/// disposed here and the result is a plain [Uint8List].
Future<PixelPayload> decodedRgbaToPixelPayload(
  DecodedRgba decodedIn, {
  required int exifOrientation,
  required int longEdge,
  CompositeGate gate = immediateCompositeGate,
}) async {
  // mem8 T15a: the seam, FIRST. The identity short-circuit below returns
  // `decoded.rgba` as an owned copy without ever reaching `_imageFromPixels`,
  // so a seam placed there instead would copy planar yuv into a PixelPayload.
  final decoded = await materialiseRgba(decodedIn);
  if (identical(decoded, decodedIn)) {
    return _rgbaToPixelPayload(
      decoded,
      exifOrientation: exifOrientation,
      longEdge: longEdge,
      gate: gate,
    );
  }
  // A converted frame is a pool slot only this function knows of; the
  // payload below is an owned copy, so the slot goes back when this returns.
  try {
    return await _rgbaToPixelPayload(
      decoded,
      exifOrientation: exifOrientation,
      longEdge: longEdge,
      gate: gate,
    );
  } finally {
    decoded.releaseNative?.call();
  }
}

Future<PixelPayload> _rgbaToPixelPayload(
  DecodedRgba decoded, {
  required int exifOrientation,
  required int longEdge,
  required CompositeGate gate,
}) async {
  _assertDecodedBufferLength(decoded);
  final transform = _ExifTransform.forOrientation(
    residualExifOrientation(
      declared: exifOrientation,
      applied: decoded.appliedOrientation,
    ),
  );

  // SHORT-CIRCUIT. With an identity transform and no downscale to apply, the
  // old code uploaded ~50MB to the GPU, drew nothing new, and read ~50MB back
  // -- to produce a buffer byte-equivalent to the one the caller already
  // holds. This branch skips that entire GPU round trip for every non-rotated
  // file; that, not zero cost, is why it is worth taking.
  //
  // It costs ONE memcpy (mem8 T6, SR-2). The returned buffer must be OWNED,
  // never `decoded.rgba` itself: a retained `PixelPayload` that aliased the
  // decoder's buffer would pin the pooled native slot for as long as the
  // payload is cached, and the release site in `_finishOffLane`'s `finally`
  // would have to skip it. With a copy the pooled slot is returnable on every
  // outcome. The copy is bounded by the branch guard itself -- it fires only
  // when `longestEdge <= longEdge`, so the frame is already at or below
  // window resolution (~22MB at the production 2800px preview long edge,
  // 31MB at the 2800x2800 worst case). A GPU downscale instead would buy an
  // upload plus a readback to produce byte-identical output, so the copy is
  // the cheaper of the two owned-buffer options.
  //
  // `swap` is false for an identity transform, so the oriented long edge is
  // just the source's long edge and the scale is decidable without an upload.
  if (transform.isIdentity) {
    final longestEdge = math.max(decoded.width, decoded.height);
    if (longEdge <= 0 || longestEdge <= longEdge) {
      assert(
        _sampledOpaque(decoded.rgba),
        'identity short-circuit returns STRAIGHT RGBA where the readback path '
        'returned PREMULTIPLIED; the two agree only for opaque pixels',
      );
      return PixelPayload(
        rgba: Uint8List.fromList(decoded.rgba), // COPY -- see above (T6/SR-2)
        width: decoded.width,
        height: decoded.height,
      );
    }
  }

  // Past the short-circuit a GPU pass IS going to run: upload, draw, read
  // back. Paced here, before the upload, for the same ownership reason as
  // `decodedRgbaToImage`.
  await gate();

  final raw = await _imageFromPixels(decoded);
  ui.Image? scaled;
  try {
    final swap = transform.quarterTurnsCw.isOdd;
    final orientedLongEdge = swap
        ? math.max(raw.height, raw.width)
        : math.max(raw.width, raw.height);
    // Never upscale: a preview smaller than the window stays its own size, so
    // a small embedded frame does not get inflated into a bigger buffer than
    // the pixels justify.
    final scale = longEdge <= 0 || orientedLongEdge <= longEdge
        ? 1.0
        : longEdge / orientedLongEdge;

    final source = transform.isIdentity && scale == 1.0
        ? raw
        : (scaled = await _applyTransform(raw, transform, scale));

    // ponytail: rawRgba is PREMULTIPLIED where the decoder's input was
    // straight RGBA. The two agree exactly for opaque pixels, which is every
    // pixel a RAW decode produces. Revisit only if a decoder starts emitting
    // alpha.
    final data = await source.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) {
      throw StateError('could not read back the scaled RAW frame');
    }
    return PixelPayload(
      rgba: data.buffer.asUint8List(),
      width: source.width,
      height: source.height,
    );
  } finally {
    scaled?.dispose();
    raw.dispose();
  }
}

/// Full-resolution, EXIF-oriented pixels, plus the `ui.Image` that produced
/// them WHEN a GPU pass was needed anyway.
///
/// [image] is non-null if and only if a `PictureRecorder` pass ran, i.e. the
/// EXIF transform was not the identity. It exists so the tier-2 piggyback can
/// hand the ImageCache a frame that is already on the GPU instead of
/// re-uploading [rgba] -- the old code read that frame back and then uploaded
/// the very same pixels again one call later.
/// [releaseNative] (WP6, erratum E-WP4-1) is how [rgba]'s native buffer goes
/// back to `CeyxNativeBufferPool`, or null when no pooled buffer backs this
/// decode (every Dart-heap decode and every test fake). Null means "nothing to
/// release", NEVER "leak" -- the pool's `NativeFinalizer` is the safety net.
/// It rides on THIS record rather than on `DecodedRgba` because the single
/// release site, `_finishOffLane`'s `finally`, can reach `decode.fullRes` and
/// nothing else decode-scoped; `DecodedRgba` is not retained past
/// `decodePhase`.
typedef OrientedFullRes = ({
  Uint8List rgba,
  int width,
  int height,
  ui.Image? image,
  void Function()? releaseNative,
  /// Address of the native buffer [rgba] ALIASES, or 0 when [rgba] is a
  /// Dart-heap buffer with no native backing.
  ///
  /// mem8 T15a defect (2026-09-20 crash): callers used to reach back to the
  /// PRE-SEAM `DecodedRgba.nativeAddress` for this. After `materialiseRgba`
  /// that address describes the yuv420 SOURCE, which the seam has already
  /// released — so the pointer-encode arm was handed a freed 1.5 B/px slot and
  /// read `w*h*4` from it. The address MUST travel with the record that owns
  /// the buffer, so that "the pixels" and "where the pixels are" can never
  /// again be sourced from two different frames.
  int nativeAddress,

  /// Keeps the native slot behind [nativeAddress] alive while it is in flight.
  Object? nativeKeepAlive,

  /// Capacity in bytes of the buffer at [nativeAddress] (0 when there is
  /// none). Carried so a consumer can check the POINTER it is about to hand a
  /// native reader, rather than checking [rgba] and hoping the two agree —
  /// that mismatch is exactly what made `payload_reencoder`'s length guard
  /// structurally blind to the T15a defect.
  int nativeBytes,
});

/// True when [decoded] can be handed STRAIGHT to a planar JPEG encoder, so the
/// encode arm needs no upconvert at all (2026-09-20 direct-yuv420-encode
/// contract, AC3).
///
/// The format test lives HERE, in the file that already owns format knowledge,
/// rather than in `photo_source.dart` where it is consumed. That keeps the
/// encode-arm dispatch from making a fourth `lib/` file format-aware; the caller asks a
/// question about capability and never names a pixel layout.
///
/// Requires a native address because the planar entry takes a pointer: a
/// Dart-heap frame (the pure-Dart TIFF arm, every fake decoder in the suite)
/// has nothing to give it and must keep the copying byte arm.
bool canEncodePlanarDirectly(DecodedRgba decoded) {
  if (decoded.format != CeyxOutputFormat.yuv420) return false;
  return decoded.nativeAddress != 0;
}

/// True when [decodedRgbaToOrientedFullRes] will need a GPU pass for this
/// frame, i.e. when it will take the ROTATED arm rather than the identity
/// short-circuit.
///
/// Exposed for the 2026-09-20 direct-yuv420-encode routing (Option D). The
/// encode arm has to know, BEFORE the upconvert seam runs, whether this frame
/// is one whose pixels it may encode straight from the planar source. It is
/// deliberately the SAME two inputs and the SAME decision the producer itself
/// makes at `decodedRgbaToOrientedFullRes`'s `transform.isIdentity` branch --
/// a caller re-deriving "is it rotated" from the declared EXIF value alone
/// would disagree with the producer on any natively-oriented frame (where
/// `applied` already consumed the rotation) and would defer the materialise on
/// a frame that is about to need a GPU pass.
bool fullResNeedsGpuPass({required int declared, required int applied}) =>
    !_ExifTransform.forOrientation(
      residualExifOrientation(declared: declared, applied: applied),
    ).isIdentity;

/// Reduces a freshly decoded RAW frame to FULL-RESOLUTION oriented RGBA,
/// keeping the oriented `ui.Image` when one had to be rendered.
///
/// Ownership: [OrientedFullRes.image], when non-null, belongs to the CALLER,
/// which must [ui.Image.dispose] it on every path that does not hand it to the
/// [ImageCache]. At 4080x3056 RGBA8 that handle is ~50MB, so dropping it on the
/// floor is a leak, not a nit. The intermediate unoriented image is owned by
/// this function and disposed here.
Future<OrientedFullRes> decodedRgbaToOrientedFullRes(
  DecodedRgba decodedIn, {
  required int exifOrientation,
  CompositeGate gate = immediateCompositeGate,
}) async {
  // mem8 T15a: the seam, FIRST. The identity short-circuit below returns
  // `decoded.rgba` VERBATIM (transient aliasing kept by T6), so this is the
  // second of the two arms that bypass `_imageFromPixels` entirely.
  final decoded = await materialiseRgba(decodedIn);
  // This function owns the frame's release (rotated path below, or the
  // record it returns), so a rejected buffer goes back here.
  try {
    _assertDecodedBufferLength(decoded);
  } catch (_) {
    decoded.releaseNative?.call();
    rethrow;
  }
  final residual = residualExifOrientation(
    declared: exifOrientation,
    applied: decoded.appliedOrientation,
  );
  final transform = _ExifTransform.forOrientation(residual);

  // PROBE 1 (jank-rootcause-analysis.md §6): the REAL EXIF orientation and
  // whether it forces a GPU pass. `req_end`'s `exifOrientation=` is null on
  // every RAW item by construction (photo_source.dart's decode arm reports
  // "nothing to carry forward", not "no rotation"), so the log could not tell
  // a rotated item from an identity one -- which is exactly the split that
  // decides whether this item pays two full-frame on-isolate copies. Logged
  // here because this is the single place that knows both facts.
  //
  // `applied=`/`residual=` (Task 7, native-rotation-spec.md §1.4): appended
  // fields, existing field names/meanings frozen. `rotated` still means "a
  // GPU pass will run" -- now decided by the RESIDUAL, not the declared
  // value, so a natively-oriented RAW frame correctly reports `rotated=false`.
  if (PerfLog.enabled) {
    PerfLog.log(
      'orient|exif=$exifOrientation'
      '|applied=${decoded.appliedOrientation}'
      '|residual=$residual'
      '|rotated=${!transform.isIdentity}'
      '|bytes=${decoded.rgba.lengthInBytes}',
    );
  }

  // Same short-circuit as decodedRgbaToPixelPayload's: nothing to rotate and
  // nothing to scale means there is nothing for the GPU to do.
  if (transform.isIdentity) {
    assert(
      _sampledOpaque(decoded.rgba),
      'identity short-circuit returns STRAIGHT RGBA where the readback path '
      'returned PREMULTIPLIED; the two agree only for opaque pixels',
    );
    return (
      rgba: decoded.rgba,
      width: decoded.width,
      height: decoded.height,
      image: null,
      // The buffer handed out here IS `decoded.rgba` (transient aliasing,
      // deliberately kept by T6). Since the q70 decouple nothing downstream
      // reads it -- tier-2 is published by decoding the q70 payload -- so the
      // release handle travels with the record and the controller's terminal
      // net in `_finishOffLane` is what returns it.
      // There is no longer a release GUARD to describe here -- T8 deleted
      // `canReleaseNativeBuffer`, because the only pair it refused became
      // unconstructible once T6 made the retained payload an owned copy.
      releaseNative: decoded.releaseNative,
      // POST-SEAM values, from `decoded` (what `materialiseRgba` returned) and
      // never from `decodedIn`: on the converting path those are the pooled
      // RGBA destination, while `decodedIn`'s slot is already back in the pool.
      nativeAddress: decoded.nativeAddress,
      nativeKeepAlive: decoded.nativeKeepAlive,
      nativeBytes: decoded.nativeAddress == 0
          ? 0
          : decoded.rgba.lengthInBytes,
    );
  }

  // SR-4 (mem8 T8 follow-up, reviewer SF-1): the gate and the materialize live
  // inside the `try` so a refused pacing slot or a rejected buffer returns the
  // native slot too, instead of stranding it until the GC runs ceyx's
  // safety-net `Finalizer`. The identity short-circuit returns ABOVE this and
  // deliberately does NOT release: there the handle travels with the record to
  // the controller's terminal release net, which is that record's single
  // owner.
  late final ui.Image raw;
  try {
    await gate();
    raw = await _imageFromPixels(decoded, src: 'fullres');
  } finally {
    decoded.releaseNative?.call();
  }
  // SR-3 (mem8 T7), rotated path: the materialize above is the last read of
  // the pooled native slot, so it goes back at that `finally` rather than at
  // the end of `_finishOffLane`.
  // `_imageFromPixels` completes only when `ui.decodeImageFromPixels`'s
  // callback has fired, i.e. when the ENGINE HAS COPIED the pixels out of
  // `decoded.rgba`. That copy is the assumption this release rests on -- if it
  // were wrong, the next decode into the same slot would tear the image we
  // just materialized. It is pinned by a test (TC-1280: overwrite the source
  // buffer with a sentinel after this point and assert the oriented image's
  // pixels are unchanged), not by assumption, because the measured corpus is
  // 0% rotated and would never exercise it.
  //
  // The `finally` does NOT extend around the transform below: the slot's last
  // read is the materialize, and nothing past it reads `decoded.rgba` --
  // `_applyTransform` reads `raw`, and the returned `rgba` is a fresh
  // `toByteData` readback.
  ui.Image oriented;
  try {
    oriented = await _applyTransform(raw, transform);
  } finally {
    raw.dispose();
  }
  try {
    final data = await oriented.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) {
      throw StateError('could not read back the oriented RAW frame');
    }
    return (
      rgba: data.buffer.asUint8List(),
      width: oriented.width,
      height: oriented.height,
      image: oriented,
      // SR-3 (mem8 T7): NULL, because the slot was already returned at the
      // materialize point above. `releaseToPool` is idempotent on the ceyx
      // side so a second call would be harmless, but a null is what makes the
      // single-owner rule readable and T8's grep-class acceptance decidable.
      // `rgba` here is a FRESH readback buffer and aliases nothing native.
      releaseNative: null,
      // Likewise zero: there is no native buffer for this readback to alias,
      // so the pointer-encode arm must not engage on the rotated path.
      nativeAddress: 0,
      nativeKeepAlive: null,
      nativeBytes: 0,
    );
  } catch (_) {
    // A failure must not leak the handle the caller never received.
    oriented.dispose();
    rethrow;
  }
}

/// Window-resolution pixels derived from an ALREADY-ORIENTED GPU image.
///
/// BORROWS [oriented]: this function never disposes it. The caller's
/// ownership contract for [OrientedFullRes.image] (see that typedef's doc,
/// `:238-242`) is unchanged -- disposal stays the caller's job.
///
/// This exists so the window-resolution payload can be derived from the
/// full-resolution oriented image the caller already produced (and is
/// keeping), instead of re-materializing the decoded buffer a second time.
Future<PixelPayload> pixelPayloadFromOrientedImage(
  ui.Image oriented, {
  required int longEdge,
  CompositeGate gate = immediateCompositeGate,
}) async {
  final longestEdge = math.max(oriented.width, oriented.height);
  // Never upscale: mirrors the rule in decodedRgbaToPixelPayload (`:187-195`).
  final scale = longEdge <= 0 || longestEdge <= longEdge
      ? 1.0
      : longEdge / longestEdge;

  if (scale == 1.0) {
    // Identity buys nothing (AC7, `:32-37`): no draw pass, no gate.
    final data = await oriented.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) {
      throw StateError('could not read back the oriented RAW frame');
    }
    return PixelPayload(
      rgba: data.buffer.asUint8List(),
      width: oriented.width,
      height: oriented.height,
    );
  }

  // A GPU pass IS going to run: paced before the draw, same ownership reason
  // as the other entry points in this file.
  await gate();

  const identity = _ExifTransform(0, false);
  ui.Image? scaled;
  try {
    scaled = await _applyTransform(oriented, identity, scale);
    final data = await scaled.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) {
      throw StateError('could not read back the scaled RAW frame');
    }
    return PixelPayload(
      rgba: data.buffer.asUint8List(),
      width: scaled.width,
      height: scaled.height,
    );
  } finally {
    scaled?.dispose();
  }
}

Future<ui.Image> _applyTransform(
  ui.Image src,
  _ExifTransform t, [
  double scale = 1.0,
]) async {
  final swap = t.quarterTurnsCw.isOdd;
  final orientedWidth = swap ? src.height : src.width;
  final orientedHeight = swap ? src.width : src.height;
  final outWidth = math.max(1, (orientedWidth * scale).round());
  final outHeight = math.max(1, (orientedHeight * scale).round());

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  // Applied first so the orientation maths below can stay in source-pixel
  // units: one pass, one resample.
  if (scale != 1.0) canvas.scale(scale);
  if (t.mirrored) {
    // Source-pixel units, because canvas.scale above already established
    // them -- using the scaled output width here would mirror about the wrong
    // axis and silently crop.
    canvas.translate(orientedWidth.toDouble(), 0);
    canvas.scale(-1, 1);
  }
  switch (t.quarterTurnsCw) {
    case 1:
      canvas.translate(src.height.toDouble(), 0);
      canvas.rotate(math.pi / 2);
    case 2:
      canvas.translate(src.width.toDouble(), src.height.toDouble());
      canvas.rotate(math.pi);
    case 3:
      canvas.translate(0, src.width.toDouble());
      canvas.rotate(-math.pi / 2);
  }
  canvas.drawImage(
    src,
    Offset.zero,
    Paint()
      // Pure rotation/mirroring is an exact multiple of 90 degrees, so
      // filtering it can only blur. A DOWNSCALE is the opposite case: nearest
      // neighbour at 0.3x drops most of the pixels and aliases badly.
      ..filterQuality = scale == 1.0
          ? FilterQuality.none
          : FilterQuality.medium
      ..isAntiAlias = false,
  );
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(outWidth, outHeight);
  } finally {
    picture.dispose();
  }
}

/// EXIF Orientation decomposed into "mirror horizontally, then rotate N
/// quarter-turns clockwise". Both steps are exact multiples of 90 degrees, so
/// the re-render is pixel-exact with filtering off.
@immutable
class _ExifTransform {
  const _ExifTransform(this.quarterTurnsCw, this.mirrored);

  final int quarterTurnsCw;
  final bool mirrored;

  bool get isIdentity => quarterTurnsCw == 0 && !mirrored;

  static _ExifTransform forOrientation(int orientation) {
    // Shared 8-case table (`exif_orientation.dart`) -- this class is only the
    // dart:ui-side representation of it.
    final t = exifTransformFor(orientation);
    return _ExifTransform(t.quarterTurnsCw, t.mirrored);
  }
}

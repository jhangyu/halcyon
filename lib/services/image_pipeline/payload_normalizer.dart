import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../perf/perf_log.dart'; // PERF-INSTRUMENTATION (D1 round-2, H1)
import 'payload_reencoder.dart';
import 'photo_payload.dart';

/// A bitstream at or under this size passes through untouched.
///
/// Below this, a full decode + re-encode spends ~100ms of CPU and a
/// full-resolution RGBA buffer to save a fraction of half a megabyte. It is
/// also the single lever that turns normalisation OFF for embedded JPEGs
/// (plan §1.1 option B): raise it above the largest embedded JPEG and those
/// files are retained as-is, with no code deleted.
const int kNormalizePassthroughMaxBytes = 512 * 1024;

/// Decodes an encoded bitstream to FULL-SIZE RGBA8, or null on any failure.
typedef EncodedRgbaDecoder =
    Future<({Uint8List rgba, int width, int height})?> Function(
      Uint8List encoded,
    );

/// How many times normalisation degraded to the original bytes because the
/// input could not be turned into a q70 payload -- i.e. the passthrough-size
/// bitstream was decoded but re-encoding it via [reencodePayload] failed for
/// any of that function's reasons (undecodable, dimension mismatch, encoder
/// exception). Those cases share `reencodeFallbacks` (`payload_reencoder.dart`,
/// amendment E-M1) rather than duplicating a second counter for the same
/// event; this counter is reserved for normalisation's OWN refusal (the
/// output-not-smaller-than-input rule) that `reencodePayload` knows nothing
/// about.
@visibleForTesting
int normalizeFallbacks = 0;

@visibleForTesting
void resetNormalizeCounters() {
  normalizeFallbacks = 0;
}

/// Test-only replacement for [decodeEncodedToRgba].
///
/// A library field, not a constructor parameter on `PhotoSource`: the engine
/// codec is unavailable in a plain unit test, and threading a decoder through
/// `PhotoSource` would widen a production seam for a test-only reason. Task 3
/// is the consumer; it is declared here so the seam lives with the thing it
/// replaces.
@visibleForTesting
EncodedRgbaDecoder? debugEncodedRgbaDecoderOverride;

/// Production [EncodedRgbaDecoder]: the engine's own codec, full size.
Future<({Uint8List rgba, int width, int height})?> decodeEncodedToRgba(
  Uint8List encoded,
) async {
  ui.Image? image;
  // PERF-INSTRUMENTATION (D1 round-2, H1's "highest-value addition"): this
  // work happens entirely inside the req_start->req_end gap with no event of
  // its own, so a normalize_start/end pair plus an internal phase split is
  // the only way round-2 analysis can see it. No id is threaded down to this
  // function (see [normalizeEncodedPayload]'s doc) -- callers correlate by
  // nearest timestamp against the surrounding req_start/req_end/decode lines
  // for the same photo, which are already logged one call frame up.
  final tStart = PerfLog.us;
  PerfLog.log('normalize_start|bytes=${encoded.lengthInBytes}');
  try {
    final tCodec = PerfLog.us;
    final codec = await ui.instantiateImageCodec(encoded);
    PerfLog.log(
      'normalize_phase|phase=instantiateImageCodec|dur=${PerfLog.us - tCodec}',
    );
    final tFrame = PerfLog.us;
    final frame = await codec.getNextFrame();
    PerfLog.log('normalize_phase|phase=getNextFrame|dur=${PerfLog.us - tFrame}');
    image = frame.image;
    final tByteData = PerfLog.us;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    PerfLog.log('normalize_phase|phase=toByteData|dur=${PerfLog.us - tByteData}');
    if (data == null) {
      PerfLog.log('normalize_end|ok=false|dur=${PerfLog.us - tStart}');
      return null;
    }
    PerfLog.log(
      'normalize_end|ok=true|dur=${PerfLog.us - tStart}'
      '|w=${image.width}|h=${image.height}',
    );
    return (
      rgba: data.buffer.asUint8List(),
      width: image.width,
      height: image.height,
    );
  } catch (_) {
    PerfLog.log('normalize_end|ok=false|error=true|dur=${PerfLog.us - tStart}');
    return null;
  } finally {
    image?.dispose();
  }
}

/// Turns an ENCODED bitstream into the same q70 full-resolution JPEG payload
/// the RAW sensor path produces, so a JPG, an embedded preview and a decoded
/// RAW are literally the same cache citizen at the same quality.
///
/// USER RULING 2026-08-30 (contract D5): "ALL items (RAW & JPG) full-size
/// decode -> q70 re-encode -> ONE shared payload cache". This is the half of
/// that ruling that covers items which never reach the sensor decoder.
///
/// Amendment E-M1: the decode-success path (dimension guard, encoder
/// exception, empty output) is NOT duplicated here -- it delegates to
/// [reencodePayload], which already implements those guards and owns
/// `reencodeFallbacks`. This function keeps only its OWN two rules: the
/// small-input passthrough, and the "never make a payload bigger" refusal,
/// which `reencodePayload` has no opinion on because it never receives the
/// original encoded length to compare against.
///
/// Every failure returns the ORIGINAL bytes unchanged. Normalisation is an
/// optimisation of what we retain, never a gate on whether the item is
/// displayable: a failure here must leave the item exactly as renderable as
/// it was, and must never produce a permanent miss.
Future<SourcePayload> normalizeEncodedPayload({
  required Uint8List encoded,
  required PayloadEncoder encoder,
  int quality = kReencodeJpegQuality,
  EncodedRgbaDecoder? decodeToRgba,
}) async {
  // Resolved at call time, not as a default argument: Task 3 needs an
  // override seam that `PhotoSource` does not thread through its own
  // constructor, and a default argument cannot be replaced from outside.
  final decode =
      decodeToRgba ?? debugEncodedRgbaDecoderOverride ?? decodeEncodedToRgba;
  if (encoded.lengthInBytes <= kNormalizePassthroughMaxBytes) {
    return EncodedPayload(encoded);
  }
  final fallback = EncodedPayload(encoded);
  final decoded = await decode(encoded);
  final result = await reencodePayload(
    encoder: encoder,
    // WP1 made this parameter a thunk. Normalisation's fallback is a value
    // that already exists (the original bytes, allocated above), so the
    // thunk just hands the SAME object back -- which is what keeps the
    // `identical(result, fallback)` degradation check below working.
    fallback: () async => fallback,
    fullRes: decoded,
    quality: quality,
  );
  if (identical(result, fallback)) {
    // reencodePayload already degraded to our own fallback and already
    // counted it in `reencodeFallbacks` -- nothing left for us to do.
    return result;
  }
  if (result is EncodedPayload &&
      result.bytes.lengthInBytes >= encoded.lengthInBytes) {
    // Never make a payload bigger. A camera JPEG already smaller than our
    // q70 output is one worth keeping exactly as it is. This refusal is
    // normalisation-specific: `reencodePayload` never sees the original
    // encoded length, only the caller does.
    normalizeFallbacks++;
    return fallback;
  }
  return result;
}

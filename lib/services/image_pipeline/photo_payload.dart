import 'package:flutter/foundation.dart';

/// What the pipeline retains for one photo: an encoded bitstream, the
/// cheapest form from which the displayed image can be rebuilt.
///
/// [byteCost] is the ONLY thing the cache is allowed to know about a payload.
/// It is deliberately the whole interface: see `photo_payload_cache.dart`,
/// where `grep -c "EncodedPayload"` == 0 is an acceptance criterion. The
/// subclass lives in this file, not that one, so that criterion is structural
/// rather than a matter of discipline.

/// WHICH retained form a payload is, without naming a subclass.
///
/// It exists so `photo_payload_cache.dart` can report a per-kind split while
/// keeping `grep -c "EncodedPayload"` == 0 in that file (design
/// §3.2's structural check, restated as invariant I8). Nothing branches on it
/// for POLICY: retention is still decided on [SourcePayload.byteCost] alone.
enum PayloadKind { encoded }

@immutable
sealed class SourcePayload {
  const SourcePayload();

  /// Resident size in bytes. Retention is decided on this number alone.
  int get byteCost;

  /// Which retained form this is. Observation only -- see [PayloadKind].
  PayloadKind get kind;
}

/// An encoded bitstream (JPEG, PNG, ...) ready for `MemoryImage`/`ResizeImage`.
///
/// This is what a JPEG file and an embedded DNG preview both reduce to, so
/// both are literally the same cache citizen.
@immutable
class EncodedPayload extends SourcePayload {
  const EncodedPayload(this.bytes, {this.width, this.height});

  final Uint8List bytes;

  /// Pixel dimensions of the frame [bytes] encodes, when the producer knew
  /// them. Null means "not recorded", NEVER "unknown size at display time":
  /// the cheap/preview population (a JPG file's own bytes, an embedded
  /// preview, `normalizeEncodedPayload`'s passthrough and its
  /// not-actually-smaller refusal) comes from a bitstream this layer never
  /// decoded, so there is nothing to record there. AC-1's full-size claim is
  /// evaluated on the RAW re-encode population, which always records them.
  final int? width;
  final int? height;

  @override
  int get byteCost => bytes.lengthInBytes;

  @override
  PayloadKind get kind => PayloadKind.encoded;
}

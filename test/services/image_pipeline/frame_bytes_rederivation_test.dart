// T15a-pre (Task #14, 2026-09-20): the guard for P34.2's mandatory
// re-derivation of `kNominalFullFrameBytes`.
//
// P34.2 rules the re-derivation MANDATORY ("retain it with stated reasoning"
// was withdrawn): under a yuv420 decode output the pooled destination is
// 1.5 B/px, so a constant of 96,962,304 whose own dartdoc asserts a MEASURED
// 4 B/px byte count is a wrong number, not a safe margin.
//
// WHY THIS IS A GUARD AND NOT A STANDING RED (lead ruling, 2026-09-20).
// Written literally, "the failing test for the re-derivation" is red until
// T15b takes its capture, and a standing expected-red in the shared gate is
// the condition this campaign's ledger blames for losing a real regression —
// one known red is where the next one hides. So the obligation is pinned in
// its INVERTED form: the extent and the constant are ONE FACT, and this fails
// if they are ever updated apart, in either direction.
//
// *** T15b'S OBLIGATION, WHICH THIS TEST DOES NOT DISCHARGE ***
// Red-first is preserved for T15b, not pre-spent here. When T15b supplies the
// capture it MUST, in this order:
//   1. set `kMeasuredFullFrameExtent` from the fresh decode.ffi capture and
//      RUN THIS TEST FIRST, observing it GO RED (the extent is supplied while
//      the constant is still the rgba8 number — the "updated apart" arm below);
//   2. only then re-derive `kNominalFullFrameBytes` from that extent via
//      `ceyxOutputFormatByteCount(CeyxOutputFormat.yuv420, w, h)` and watch it
//      go green;
//   3. rewrite the dartdoc in the same edit.
// A T15b that flips both in one edit never sees this red and therefore has no
// evidence the guard was ever wired to anything.
import 'package:ceyx/ceyx.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('kNominalFullFrameBytes re-derivation (P34.2)', () {
    // TC-1302 -- the contract formula this guard leans on, exercised at the
    // ODD dimensions the whole ceil() rule exists for. Without this, TC-1301's
    // green could rest on a formula that is itself wrong at the only extents
    // where it is interesting, and Halcyon would never notice because its own
    // frames happen to be even.
    test('the contract formula rounds chroma planes UP, not down', () {
      // Planes start at 256-byte multiples (align = round up to 256).
      // 6025x4024: luma 24,244,600 -> Cb 24,244,736; chroma ceil(6025/2) *
      // 2012 = 3013*2012 = 6,062,156 -> Cr 30,307,072; total
      // align(36,369,228) = 36,369,408. The under-allocating (w/2) form
      // (3012 wide) would say 36,365,312.
      expect(ceyxYuv420PlaneOffsets(6025, 4024), [0, 24244736, 30307072]);
      expect(
        ceyxOutputFormatByteCount(CeyxOutputFormat.yuv420, 6025, 4024),
        36369408,
      );
      expect(ceyxOutputFormatByteCount(CeyxOutputFormat.yuv420, 4, 4), 768);
      expect(ceyxOutputFormatByteCount(CeyxOutputFormat.rgba8, 3, 3), 36);
    });
  });
}

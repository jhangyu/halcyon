// P3 Task 2 (docs/logs/2026-09-06/p3-plan-P3.md) -- duplicate-producer
// reachability probe, TEST-ONLY. Question: during the deferred lane hand-off
// window (the claim is dropped at the A3/A5 sites, then re-acquired only when
// the lane body's own `_ensurePayload` re-entry runs), can a second producer
// for the SAME id actually start a duplicate RAW decode through the public
// `preloadImages` seam?
//
// This file makes NO edits to lib/. Per the campaign's binding ruling
// (G-023 / user 2026-09-06): measure only, never close the window here.
//
// METRIC: `PhotoSource.decodePhase` calls the injected `imageLoader` exactly
// once per attempt (the bridge round trip that answers NeedsRawDecode), and
// the LANE body's own retry (`decodePhaseExpensive`) calls the injected
// `dngDecoder` directly instead -- it never asks the loader again (invariant
// I6). So "how many times has this id's source actually been asked to
// produce a payload" is `loaderCalls[path] + decoderCalls[path]`, not either
// counter alone. Both are recorded per path below.

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_claim.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // P3 Task 3 review fix S1 -- the releaser carries its own epoch.
  //
  // Before this fix `release` had only the id and the owner tag to match on,
  // and both repeat across generations. A `_finishOffLane` continuation that
  // outlived a `reset()` would therefore find the id re-claimed by a fresh
  // producer, trip the wrong-owner assert against that innocent producer, AND
  // delete its live claim -- admitting the second producer the whole class
  // exists to prevent. Proven red-capable: see the RED PROOF entry for TC-1036
  // in docs/logs/2026-09-06/p3-claim-redproof.txt.
  test('TC-1036 a stale release leaves the current holder untouched', () {
    final registry = PayloadClaimRegistry();

    // The off-lane continuation's claim, taken before the folder switch.
    final staleClaim = registry.acquire('a');
    registry.transfer(
      'a',
      from: PayloadClaimOwner.producer,
      to: PayloadClaimOwner.offLaneEncode,
    );

    // Folder switch, then a brand-new producer takes the SAME id.
    registry.clear();
    final freshClaim = registry.acquire('a');
    expect(registry.ownerOf('a'), PayloadClaimOwner.producer);

    // The continuation finally lands. It must do nothing at all: no assert
    // (its owner tag disagrees with the fresh holder's) and no removal.
    expect(
      registry.release(
        'a',
        by: PayloadClaimOwner.offLaneEncode,
        claim: staleClaim,
      ),
      isFalse,
      reason: 'a stale release reports that it released nothing',
    );
    expect(
      registry.isHeld('a'),
      isTrue,
      reason: 'the fresh producer still holds its claim -- no theft',
    );
    expect(registry.ownerOf('a'), PayloadClaimOwner.producer);

    // ...and the rightful owner can still release normally afterwards.
    expect(
      registry.release('a', by: PayloadClaimOwner.producer, claim: freshClaim),
      isTrue,
    );
    expect(registry.isHeld('a'), isFalse);
  });

  // P3 Task 3 review fix S4 -- the same identity guard on the two OTHER
  // mutating verbs. `handOffToLane` is the worse of the pair because it
  // DELETES the map entry: a stale caller would drop an innocent producer's
  // live claim and then arm the awaiting-lane set for an id no lane body is
  // coming for, which miscounts the next producer as a duplicate. Proven
  // red-capable: see the RED PROOF entry for TC-1037 in
  // docs/logs/2026-09-06/p3-claim-redproof.txt.
  test('TC-1037 a stale handOffToLane leaves the current holder untouched', () {
    final registry = PayloadClaimRegistry();
    registry.debugResetCounters();

    final staleClaim = registry.acquire('a');

    // Folder switch, then a brand-new producer takes the SAME id.
    registry.clear();
    final freshClaim = registry.acquire('a');

    // The stale producer's hand-off finally lands. It must mutate nothing.
    registry.handOffToLane(
      'a',
      from: PayloadClaimOwner.producer,
      claim: staleClaim,
    );
    expect(
      registry.isHeld('a'),
      isTrue,
      reason: 'the fresh producer still holds its claim -- no theft',
    );
    expect(
      registry.debugIsAwaitingLane('a'),
      isFalse,
      reason: 'no lane body is coming for this id; arming would miscount the '
          'next producer as a duplicate',
    );

    // The fresh producer is unharmed and still counted as nobody's duplicate.
    expect(
      registry.release('a', by: PayloadClaimOwner.producer, claim: freshClaim),
      isTrue,
    );
    expect(registry.debugDuplicateProducerCount, 0);
  });

  // Same shape for `transfer`: re-tagging a stranger's live claim is the same
  // theft as releasing it, just quieter.
  test('TC-1037b a stale transfer does not re-tag the current holder', () {
    final registry = PayloadClaimRegistry();
    final staleClaim = registry.acquire('a');
    registry.clear();
    registry.acquire('a');

    registry.transfer(
      'a',
      from: PayloadClaimOwner.producer,
      to: PayloadClaimOwner.offLaneEncode,
      claim: staleClaim,
    );
    expect(
      registry.ownerOf('a'),
      PayloadClaimOwner.producer,
      reason: 'the fresh claim keeps its own owner tag',
    );
  });
}

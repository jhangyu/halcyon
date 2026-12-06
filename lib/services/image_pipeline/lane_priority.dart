/// THE one place lane priorities are decided (async-pipeline-refactor-plan.md
/// §3 Phase 4).
///
/// Before this file the three producers each did their own arithmetic against
/// their own base constant, and the only thing keeping them in the ruled order
/// was that nobody had yet written a distance big enough to punch through a
/// base gap of 1000. This file makes the ordering a property of one pure
/// function instead of a coincidence of three call sites.
///
/// ## The bands, in the ruled order
///
/// | Band | Base | What |
/// |---|---|---|
/// | [LaneGroup.navigationWindow] (P1) | 0 | the selected item and the rest of the retention window |
/// | [LaneGroup.sidebarVisible] (P2) | 1000 | sidebar rows on screen |
/// | [LaneGroup.sidebarMargin] (P3) | 2000 | sidebar prefetch rows off screen |
///
/// ## Why the within-group distance is clamped
///
/// Base spacing alone is not a guarantee. Retention distances are tiny (max 11
/// on the generous tier), but a sidebar VISIBLE range is bounded only by the
/// window height and the folder size — nothing in the code stops it exceeding
/// [kLaneBandGap] rows, and a row at distance >= 1000 in the P2 band would
/// outrank the band above it. The plan offered "clamp" or
/// "widen the gap" and chose to widen; this file does BOTH, because the gap is
/// an assumption about data ([kLaneBandGap] rows never visible at once) while
/// the clamp is an invariant of the code. The cost is that two rows further
/// than [kMaxWithinGroupDistance] apart can tie; ties inside one band are
/// harmless (the lane is stable for equal priorities) whereas a punch-through
/// between bands is a user-visible ordering defect.
library;

/// The gap between two adjacent bands, and therefore the exclusive upper bound
/// on any within-group distance.
const int kLaneBandGap = 1000;

/// The largest within-group distance that can never punch through the band
/// above. Distances are clamped to this value.
const int kMaxWithinGroupDistance = kLaneBandGap - 1;

/// What a piece of lane work is FOR, in the order it is served.
///
/// The enum's declaration order IS the priority order: [lanePriorityFor]
/// derives each band's base from [LaneGroup.index], so a band cannot be given
/// a base that contradicts its position in this list.
enum LaneGroup {
  /// P1 — payload production for the selected item and the retention window.
  navigationWindow,

  /// P2 — payload production the sidebar asked for, for a row on screen.
  ///
  /// USER RULING 2026-08-30 (contract D5): scrolling fills the payload cache,
  /// so the sidebar MAY ask for payloads — and it asks LAST.
  sidebarVisible,

  /// P3 — payload production the sidebar asked for, for an off-screen
  /// prefetch (margin) row.
  sidebarMargin,
}

/// The base priority of [group]: strictly increasing with the enum's order.
int laneBaseFor(LaneGroup group) => group.index * kLaneBandGap;

/// The lane priority for a piece of work in [group] at [withinGroupDistance].
///
/// [withinGroupDistance] must be non-negative; it is clamped to
/// [kMaxWithinGroupDistance] so no group's work can ever reach the next
/// group's base. Lower is served first.
int lanePriorityFor({
  required LaneGroup group,
  required int withinGroupDistance,
}) {
  assert(
    withinGroupDistance >= 0,
    'within-group distance must be non-negative, got $withinGroupDistance',
  );
  final d = withinGroupDistance.clamp(0, kMaxWithinGroupDistance);
  return laneBaseFor(group) + d;
}

/// Classifies a NAVIGATION payload enqueue.
///
/// [signedDistance] is the signed offset from the selected index (negative =
/// before it). The within-group rank keeps the user-ruled near-to-far walk
/// (0, +1, -1, +2, -2, ...) via [laneRankForDistance]: forward slots win ties
/// against the mirrored backward slot because navigation is predominantly
/// forward.
int navigationPriorityFor(int signedDistance) => lanePriorityFor(
  group: LaneGroup.navigationWindow,
  withinGroupDistance: laneRankForDistance(signedDistance),
);

/// Classifies a SIDEBAR payload enqueue for the row at [index], given the
/// visible range `[safeStart, safeEnd]`.
///
/// A visible row ranks by distance from the visible CENTRE; a margin row ranks
/// in its own band by distance from the nearest visible EDGE. Both alternate
/// directions through [laneRankForDistance], so equal distances never tie. This is the
/// landed D1 behaviour (contract 2026-09-06), re-expressed: D1 got "every
/// visible row outranks every margin row" by adding a synthetic
/// `marginDistanceBase` derived from the visible span, because it had only one
/// band to work with. With P2 and P3 as real bands the synthetic offset is no
/// longer needed — the band boundary does that job — and, unlike the offset,
/// the boundary cannot be out-run by a tall viewport.
int sidebarPriorityFor({
  required int index,
  required int safeStart,
  required int safeEnd,
}) {
  if (index >= safeStart && index <= safeEnd) {
    final centre = (safeStart + safeEnd) ~/ 2;
    return lanePriorityFor(
      group: LaneGroup.sidebarVisible,
      withinGroupDistance: laneRankForDistance(index - centre),
    );
  }
  // Signed edge distance: rows below the visible range are positive, so they
  // win the tie against the mirrored row above (INV-38 alternation).
  final signedEdgeDistance = index < safeStart
      ? index - safeStart
      : index - safeEnd;
  return lanePriorityFor(
    group: LaneGroup.sidebarMargin,
    withinGroupDistance: laneRankForDistance(signedEdgeDistance),
  );
}

/// The near-to-far rank of a signed distance: 0, +1, -1, +2, -2, ... maps to
/// 0, 1, 2, 3, 4, ...
///
/// Produces exactly the user-ruled start order 0, +1, -1, +2, -2, +3, -3, +4,
/// +5 (2026-08-26 ruling): forward before backward at equal absolute distance,
/// because browsing is overwhelmingly forwards -- the same asymmetry the
/// retention window (-3..+5) already encodes. Moved here from
/// `decode_lane.dart` so every input to a lane priority comes from this file;
/// the old alias was deleted 2026-10-02.
int laneRankForDistance(int signedDistance) {
  final d = signedDistance.abs();
  if (d == 0) return 0;
  return signedDistance > 0 ? 2 * d - 1 : 2 * d;
}

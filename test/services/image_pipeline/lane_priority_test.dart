import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/lane_priority.dart';

void main() {
  test('INV-38: sidebar rows are served nearest-first, alternating', () {
    const start = 10, end = 19, margin = 20;
    final rows = [for (var i = start - margin; i <= end + margin + 1; i++) i];
    int p(int i) =>
        sidebarPriorityFor(index: i, safeStart: start, safeEnd: end);
    final order = [...rows]..sort((a, b) => p(a).compareTo(p(b)));

    expect(rows.length, 51);
    expect(rows.map(p).toSet().length, 51, reason: 'priorities distinct');
    expect(order.take(10).toList(), [14, 15, 13, 16, 12, 17, 11, 18, 10, 19]);
    expect(order.skip(10).take(6).toList(), [20, 9, 21, 8, 22, 7]);

    final visible = [for (var i = start; i <= end; i++) p(i)];
    final margins = [
      for (final i in rows)
        if (i < start || i > end) p(i),
    ];
    expect(
      visible.reduce((a, b) => a > b ? a : b),
      lessThan(margins.reduce((a, b) => a < b ? a : b)),
    );
    expect(
      margins.reduce((a, b) => a > b ? a : b),
      lessThan(laneBaseFor(LaneGroup.sidebarMargin) + kLaneBandGap),
    );
    final nav = [for (var d = -3; d <= 5; d++) navigationPriorityFor(d)]
        .reduce((a, b) => a > b ? a : b);
    expect(nav, lessThan(visible.reduce((a, b) => a < b ? a : b)));
  });
}

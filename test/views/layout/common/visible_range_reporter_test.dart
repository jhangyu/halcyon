import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/views/layout/common/adaptive_geometry.dart' show StripAxis;
import 'package:halcyon_flutter/views/layout/common/photo_strip_row.dart';
import 'package:halcyon_flutter/views/layout/main_surface.dart';

const int _itemCount = 60;
const double _scrollStep = 30;

/// The strip a sidebar shows: 2 columns, 90 px rows, a 540 px viewport.
Future<(List<(int, int)>, ScrollPosition)> _pumpStrip(WidgetTester tester) async {
  final reports = <(int, int)>[];
  final strip = PhotoStripModel(
    items: [
      for (var i = 0; i < _itemCount; i++) PhotoItem(id: 'p$i', files: [File('/x/p$i.jpg')]),
    ],
    selectedId: null,
    recycleMode: false,
    onSelect: (_) {},
    imageFor: (_) => null,
    tilesChanged: ChangeNotifier(),
    onVisibleRange: (first, last) => reports.add((first, last)),
  );
  const geometry = PhotoStripRowGeometry(
    axis: StripAxis.vertical,
    chipWidth: 80,
    chipHeight: 80,
    mainAxisPitch: 90,
    crossAxisGap: 10,
    padding: 8,
    lineCount: 2,
    visibleMainAxisCount: 6,
  );
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox(
          width: 200,
          height: 540,
          child: PhotoStripRow(
            strip: strip,
            geometry: geometry,
            chipBuilder: (context, item, selected) => Text(item.id),
          ),
        ),
      ),
    ),
  );
  return (reports, tester.state<ScrollableState>(find.byType(Scrollable)).position);
}

/// Moves to [target] in [_scrollStep] px steps, one frame each.
Future<void> _scrollTo(WidgetTester tester, ScrollPosition position, double target) async {
  while (position.pixels != target) {
    final delta = target - position.pixels;
    position.jumpTo(position.pixels + delta.clamp(-_scrollStep, _scrollStep));
    await tester.pump();
  }
}

void main() {
  testWidgets('scrolling up to offset 0 leaves the last reported range starting at row 0', (tester) async {
    final (reports, position) = await _pumpStrip(tester);
    position.jumpTo(1200);
    await tester.pump();
    await _scrollTo(tester, position, 0);
    expect(reports.last.$1, 0, reason: 'at offset 0 rows 0..11 are visible; last report was ${reports.last}');
    expect(reports.last.$2, greaterThanOrEqualTo(11), reason: 'the 12 visible items must be covered; last report was ${reports.last}');
  });

  testWidgets('scrolling down to the end leaves the last reported range ending at the last item', (tester) async {
    final (reports, position) = await _pumpStrip(tester);
    await _scrollTo(tester, position, 600);
    await _scrollTo(tester, position, position.maxScrollExtent);
    expect(reports.last.$2, _itemCount - 1, reason: 'at the end the last item is visible; last report was ${reports.last}');
  });
}

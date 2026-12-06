import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_order.dart';
import 'package:halcyon_flutter/services/library/photo_library_scanner.dart';

import '../support/fixture_files.dart';
import '../support/temp_dirs.dart';

void main() {
  List<String> sorted(List<String> names) =>
      [...names]..sort(comparePhotoNames);

  test('digit runs compare by value: 1..13 in numeric order', () {
    final expected = [for (var n = 1; n <= 13; n++) 'IMG_$n.v2'];
    expect(sorted(expected.reversed.toList()), expected);
  });

  test('leading zeros compare equal by value, then plain compare decides', () {
    expect(sorted(['IMG_10', 'IMG_7', 'IMG_007', 'IMG_07']), [
      'IMG_007',
      'IMG_07',
      'IMG_7',
      'IMG_10',
    ]);
  });

  test('text compares case-insensitively, case only breaks ties', () {
    expect(sorted(['b2', 'A10', 'a2', 'B1', 'A2']), [
      'A2',
      'a2',
      'A10',
      'B1',
      'b2',
    ]);
  });

  test('digit runs longer than 64 bits do not overflow', () {
    const big = '123456789012345678901234567890';
    expect(sorted(['x${big}1', 'x$big', 'x9', 'x0$big']), [
      'x9',
      'x0$big',
      'x$big',
      'x${big}1',
    ]);
  });

  test('order is total: only identical names compare equal, sign flips', () {
    const names = [
      'IMG_7',
      'img_7',
      'IMG_007',
      'IMG_7a',
      'IMG_',
      'IMG',
      'IMG_10',
      '_IMG',
      'IMG 7',
      'IMG_7.1',
      'IMG_70',
    ];
    for (final a in names) {
      for (final b in names) {
        final ab = comparePhotoNames(a, b);
        expect(ab == 0, a == b, reason: '$a vs $b');
        expect(ab.sign, -comparePhotoNames(b, a).sign, reason: '$a vs $b');
      }
    }
    expect(sorted(names), sorted(names.reversed.toList()));
  });

  test('scanner lists a folder of 1..13 in numeric order', () async {
    final dir = await makeTempDir('photo_order_');
    for (var n = 13; n >= 1; n--) {
      await writeFixtureString(dir, 'DSC $n.jpg', '');
    }
    final items = await PhotoLibraryScanner().scan(dir);
    expect(items.map((i) => i.id), [for (var n = 1; n <= 13; n++) 'DSC $n']);
  });
}

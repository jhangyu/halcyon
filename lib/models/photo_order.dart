const int _digit0 = 0x30;
const int _digit9 = 0x39;

bool _isDigit(int unit) => unit >= _digit0 && unit <= _digit9;

/// The order photos are shown in: natural sort, as Windows Explorer and macOS
/// Finder do, so `IMG_2` comes before `IMG_10`.
///
/// Text compares case-insensitively; each run of ASCII digits compares by
/// numeric value (leading zeros stripped, then by length, then digit by digit,
/// so runs of any length never overflow). Names that are equal under those
/// rules (`img_7` / `IMG_007`) are ordered by plain [String.compareTo], so the
/// order is total and does not depend on the input order.
int comparePhotoNames(String a, String b) {
  final x = a.toLowerCase();
  final y = b.toLowerCase();
  var i = 0;
  var j = 0;
  while (i < x.length && j < y.length) {
    final cx = x.codeUnitAt(i);
    final cy = y.codeUnitAt(j);
    if (_isDigit(cx) && _isDigit(cy)) {
      while (i < x.length && x.codeUnitAt(i) == _digit0) {
        i++;
      }
      while (j < y.length && y.codeUnitAt(j) == _digit0) {
        j++;
      }
      final startX = i;
      final startY = j;
      while (i < x.length && _isDigit(x.codeUnitAt(i))) {
        i++;
      }
      while (j < y.length && _isDigit(y.codeUnitAt(j))) {
        j++;
      }
      final byLength = (i - startX).compareTo(j - startY);
      if (byLength != 0) return byLength;
      final byDigits = x.substring(startX, i).compareTo(y.substring(startY, j));
      if (byDigits != 0) return byDigits;
    } else {
      if (cx != cy) return cx.compareTo(cy);
      i++;
      j++;
    }
  }
  final byRest = (x.length - i).compareTo(y.length - j);
  if (byRest != 0) return byRest;
  return a.compareTo(b);
}

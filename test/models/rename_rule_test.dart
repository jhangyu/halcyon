import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/rename_rule.dart';

const _meta = ExifMetadata(
  captureDate: null,
  camera: 'ILCE-7M4',
  lens: 'FE 24-70mm F2.8 GM',
  make: 'SONY',
  artist: 'Jhang Yu',
  aperture: 2.8,
  focalLength: 35,
  iso: 400,
  shutter: '1/250',
  gpsImgDirection: 127.4,
);

void main() {
  final captured = DateTime(2026, 4, 7, 9, 3, 5);
  final mtime = DateTime(2020, 1, 2, 3, 4, 5);

  ExifMetadata metaWithDate(DateTime? d) => ExifMetadata(
    captureDate: d,
    camera: _meta.camera,
    lens: _meta.lens,
    make: _meta.make,
    artist: _meta.artist,
    aperture: _meta.aperture,
    focalLength: _meta.focalLength,
    iso: _meta.iso,
    shutter: _meta.shutter,
    gpsImgDirection: _meta.gpsImgDirection,
  );

  // Sentinel lets us distinguish "meta not passed" (default to synthetic
  // metadata below) from "meta explicitly passed as null" (real null,
  // exercising RenameRule's own fallback to fileModified) — both collapse to
  // `null` under a plain `ExifMetadata?` parameter.
  const unsetMeta = Object();

  String render(String template, {Object? meta = unsetMeta, int seq = 1}) {
    final resolvedMeta = identical(meta, unsetMeta)
        ? metaWithDate(captured)
        : meta as ExifMetadata?;
    return RenameRule(template).render(
      meta: resolvedMeta,
      fileModified: mtime,
      originalBase: 'DSC_0431',
      seq: seq,
    );
  }

  test('TC-028 path-hostile characters are replaced, edges trimmed', () {
    expect(render(' a/b:c '), 'a_b_c');
    expect(render('..name..'), 'name');
  });

}

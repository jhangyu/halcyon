import 'package:ceyx/supported_formats.dart' show kSupportedDecodeExtensions;
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/supported_photo_formats.dart';

void main() {
  group('SupportedPhotoFormats.decodableExtensions', () {
    test('derives exactly from kSupportedDecodeExtensions, dotted form', () {
      final expected =
          kSupportedDecodeExtensions.map((e) => '.${e.toLowerCase()}').toSet();
      // Fails if someone re-hardcodes the list instead of deriving it.
      expect(SupportedPhotoFormats.decodableExtensions, expected);
    });
  });

  test('TC-1481 .mrw (Minolta) is not a known extension anywhere (INV-5)', () {
    expect(SupportedPhotoFormats.decodableExtensions, isNot(contains('.mrw')));
    expect(
      SupportedPhotoFormats.browseOnlyRawExtensions,
      isNot(contains('.mrw')),
    );
    expect(SupportedPhotoFormats.rawExtensions, isNot(contains('.mrw')));
    expect(SupportedPhotoFormats.supportedExtensions, isNot(contains('.mrw')));
    expect(SupportedPhotoFormats.isSupportedPath('/p/a.mrw'), isFalse);
    expect(SupportedPhotoFormats.isSupportedPath('/p/a.MRW'), isFalse);
  });

  group('D2 browse-only extensions (.cr2, .iiq)', () {
    test('are NOT in decodableExtensions', () {
      for (final ext in ['.cr2', '.iiq']) {
        expect(
          SupportedPhotoFormats.decodableExtensions.contains(ext),
          isFalse,
          reason: '$ext must not be reported as engine-decodable (D2)',
        );
      }
    });

    test('ARE in rawExtensions and supportedExtensions', () {
      for (final ext in ['.cr2', '.iiq']) {
        expect(
          SupportedPhotoFormats.rawExtensions.contains(ext),
          isTrue,
          reason: '$ext must stay browsable (D2)',
        );
        expect(
          SupportedPhotoFormats.supportedExtensions.contains(ext),
          isTrue,
          reason: '$ext must stay browsable (D2)',
        );
      }
    });
  });

  group('isDecodablePath', () {
    test('true for an engine-decodable extension', () {
      expect(SupportedPhotoFormats.isDecodablePath('/tmp/a.dng'), isTrue);
    });

    test('false for a D2 browse-only extension', () {
      expect(SupportedPhotoFormats.isDecodablePath('/tmp/a.cr2'), isFalse);
    });

    test('false for an unsupported extension', () {
      expect(SupportedPhotoFormats.isDecodablePath('/tmp/a.heic'), isFalse);
    });
  });

  group('rawExtensions / supportedExtensions composition', () {
    test('rawExtensions == decodableExtensions union browseOnlyRawExtensions', () {
      expect(
        SupportedPhotoFormats.rawExtensions,
        SupportedPhotoFormats.decodableExtensions
            .union(SupportedPhotoFormats.browseOnlyRawExtensions),
      );
    });

    test('supportedExtensions includes engine bitstreams, bitmap-decode and '
        'all raw extensions', () {
      expect(
        SupportedPhotoFormats.supportedExtensions,
        SupportedPhotoFormats.engineBitstreamExtensions
            .union(SupportedPhotoFormats.bitmapDecodeExtensions)
            .union(SupportedPhotoFormats.rawExtensions),
      );
    });
  });

  group('phase-1 bitmap formats', () {
    test('TC-302: .webp/.tif/.tiff are supported, .xyz is not', () {
      for (final path in ['a.webp', 'b.tif', 'c.tiff', 'D.WEBP', 'E.TIF']) {
        expect(
          SupportedPhotoFormats.isSupportedPath(path),
          isTrue,
          reason: '$path must survive the folder scan whitelist',
        );
      }
      expect(SupportedPhotoFormats.isSupportedPath('d.xyz'), isFalse);
      expect(SupportedPhotoFormats.isSupportedPath('e.heic'), isTrue,
          reason: 'phase 2 claims HEIC: the native libheif route exists');
      expect(SupportedPhotoFormats.isSupportedPath('f.HEIF'), isTrue,
          reason: 'extension matching is case-insensitive');
    });

    test('TC-302: .webp is an engine bitstream, .tif/.tiff are bitmap-decode',
        () {
      expect(SupportedPhotoFormats.isEncodedBitstreamPath('a.webp'), isTrue);
      expect(SupportedPhotoFormats.isBitmapDecodePath('a.webp'), isFalse);
      expect(SupportedPhotoFormats.isEncodedBitstreamPath('b.tif'), isFalse);
      expect(SupportedPhotoFormats.isBitmapDecodePath('b.tif'), isTrue);
      expect(SupportedPhotoFormats.isBitmapDecodePath('c.tiff'), isTrue);
      // Codec expansion (2026-08-30, Task 13): AVIF (via the existing libheif
      // arm) and JXL (a new arm) joined the bitmap-decode set --
      // the 'full decoder dispatch' group's (decoded_rgba_test.dart) "codec expansion: AVIF and JXL
      // routing" group pins the routing itself.
      expect(SupportedPhotoFormats.bitmapDecodeExtensions,
          {'.tif', '.tiff', '.heic', '.heif', '.avif', '.jxl'});
    });

  });

  group('phase-2 HEIC formats', () {
    test('TC-302: .heic/.heif are bitmap-decode, not engine bitstreams', () {
      for (final path in ['a.heic', 'b.heif', 'C.HEIC', 'D.HEIF']) {
        expect(SupportedPhotoFormats.isSupportedPath(path), isTrue);
        expect(SupportedPhotoFormats.isBitmapDecodePath(path), isTrue);
        expect(
          SupportedPhotoFormats.isEncodedBitstreamPath(path),
          isFalse,
          reason: 'the Flutter engine cannot decode HEIC on every platform, '
              'which is why it needs the native route at all',
        );
      }
      // See the phase-1 group's identical assertion above for why AVIF/JXL
      // are in this set post codec-expansion.
      expect(SupportedPhotoFormats.bitmapDecodeExtensions,
          {'.tif', '.tiff', '.heic', '.heif', '.avif', '.jxl'});
    });

  });
}

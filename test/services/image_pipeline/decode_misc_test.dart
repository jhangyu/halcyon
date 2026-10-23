import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_normalizer.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_reencoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:halcyon_flutter/services/image_pipeline/raw_pixels_image.dart';
import '../../support/preload_fixtures.dart';

// --- top-level helpers for the 'payload normalizer' group ---
Uint8List _bytes(int length, {int fill = 7}) =>
    Uint8List.fromList(List<int>.filled(length, fill));

// --- top-level helpers for the 'dng decoder smoke' group ---
/// Round-3b smoke test: proves `decodeDngFull` really decodes a DNG that has
/// no embedded full-size JPEG preview, through the actual native dylib.
///
/// Uses plain `test()`, NOT `testWidgets()` — a `testWidgets` body runs in a
/// FakeAsync zone and awaiting a real native/isolate future hangs until
/// timeout (this cost a prior round two false diagnoses).
///
/// ponytail: the dylib-preload workaround below is test-only scaffolding
/// (dyld cannot resolve a bare leaf name cold under `flutter test`'s cwd;
/// see round-3b handover §8 fact list). Production resolves the dylib from
/// `<App>.app/Contents/Frameworks/`, where the `ceyx` plugin pod
/// vendors it, via dng_bindings.dart's own search order — this file must never
/// leak that workaround into lib/.

// --- top-level helpers for the 'raw coverage wiring' group ---
/// Contract: docs/logs/2026-08-26/raw-support-contract.md
///
/// T4 scope: full-decoder wiring through the preload controller / app_state
/// side of the pipeline. `image_source_types.dart`/`dart_image_loader.dart`
/// are owned by other members (T2/T3); these tests drive the CONTROLLER
/// through the same public seam the pre-existing suite uses (see
/// photo_source_test.dart's design note) rather than asserting on those
/// files' internals.

// --- top-level helpers for the 'raw pixels image' group ---
// Plain test(), never testWidgets(): decoding awaits a real engine future
// (ui.decodeImageFromPixels), which hangs forever inside testWidgets'
// FakeAsync zone.

void main() {
  group('payload normalizer', () {
      setUp(() {
        resetNormalizeCounters();
        resetReencodeCounters();
      });

      // TC-415 (amendment E-M1: delegates to reencodePayload, shared counter)
      test('undecodable input keeps the original bytes and counts a fallback',
          () async {
        final input = _bytes(kNormalizePassthroughMaxBytes + 1);
        var encoderCalls = 0;
        final out = await normalizeEncodedPayload(
          encoded: input,
          encoder: (rgba, {required width, required height, required quality}) async {
            encoderCalls++;
            return _bytes(4);
          },
          decodeToRgba: (bytes) async => null,
        );
        expect(identical((out as EncodedPayload).bytes, input), isTrue);
        expect(encoderCalls, 0);
        expect(reencodeFallbacks, 1);
        expect(normalizeFallbacks, 0);
      });

      // TC-418 (amendment E-M1: delegates to reencodePayload, shared counter)
      test('an rgba buffer disagreeing with its dimensions never reaches the '
          'encoder', () async {
        final input = _bytes(kNormalizePassthroughMaxBytes + 1);
        var encoderCalls = 0;
        final out = await normalizeEncodedPayload(
          encoded: input,
          encoder: (rgba, {required width, required height, required quality}) async {
            encoderCalls++;
            return _bytes(4);
          },
          decodeToRgba: (bytes) async => (rgba: Uint8List(8), width: 80, height: 60),
        );
        expect(identical((out as EncodedPayload).bytes, input), isTrue);
        expect(encoderCalls, 0);
        expect(reencodeFallbacks, 1);
        expect(normalizeFallbacks, 0);
      });

  });

  group('raw pixels image', () {
      TestWidgetsFlutterBinding.ensureInitialized();

      setUp(clearImageCacheSetUp);

      PixelPayload payloadOf(Uint8List rgba) =>
          PixelPayload(rgba: rgba, width: 2, height: 2);

      Uint8List freshPixels() =>
          Uint8List.fromList(List<int>.generate(2 * 2 * 4, (i) => i));

      Future<ui.Image> resolveOnce(ImageProvider provider) {
        final completer = Completer<ui.Image>();
        final stream = provider.resolve(const ImageConfiguration());
        late ImageStreamListener listener;
        listener = ImageStreamListener((info, _) {
          stream.removeListener(listener);
          completer.complete(info.image);
        }, onError: (error, _) {
          stream.removeListener(listener);
          completer.completeError(error);
        });
        stream.addListener(listener);
        return completer.future;
      }

      group('RawPixelsImage (I1: buffer identity IS the cache key)', () {
        // The successor to the deleted DecodedRgbaImageProvider ownership group:
        // there is no master handle to keep alive, so eviction is allowed to
        // dispose what it holds and NOTHING outside the cache is affected.
        test('TC-068 eviction disposes the cache\'s own image and touches nothing '
            'the pipeline owns', () async {
          final rgba = freshPixels();
          final provider = RawPixelsImage(payloadOf(rgba));
          await resolveOnce(provider);
          PaintingBinding.instance.imageCache.clearLiveImages();
          PaintingBinding.instance.imageCache.evict(provider);

          expect(PaintingBinding.instance.imageCache.currentSize, 0);
          // The payload -- the pipeline's actual retained state -- is untouched by
          // an ImageCache eviction. This is the whole I5 dissolution: eviction can
          // never destroy something the pipeline still needs, because what the
          // pipeline retains is bytes, not a handle.
          expect(rgba.lengthInBytes, 2 * 2 * 4);
          final again = await resolveOnce(RawPixelsImage(payloadOf(rgba)));
          expect(again.width, 2, reason: 'rebuildable from the retained bytes '
              'alone -- no native call, no ownership contract');
        });
      });

  });
}


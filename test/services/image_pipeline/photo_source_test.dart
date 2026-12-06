import 'dart:io';
import 'package:ceyx/ceyx.dart' show DngDecodeException, DngErrorCode;
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import '../../support/temp_dirs.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_embedded_jpeg_extractor.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_source.dart';
import '../../support/event_loop.dart';
import '../../support/preload_fixtures.dart';
import '../../support/sample_photos.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_reencoder.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_normalizer.dart';
import 'package:halcyon_flutter/perf/perf_log.dart';
import '../../support/loader_stubs.dart';
import '../../support/fake_display_surface.dart';

// --- top-level helpers for the 'photo source' group ---
/// A verdict on the file itself: the only kind of decode throw that is a
/// permanent miss (anything else is transient, see transient_decode_test.dart).
DngDecodeException _corruptFile() =>
    DngDecodeException(DngErrorCode.parseFailed, 'corrupt');

/// M2: source-selection was moved from an inline check in
/// `image_preload_controller.dart` into `photo_source.dart`, behind the
/// existing `ImageBytesLoader` seam. Most of these tests deliberately do NOT
/// import `photo_source.dart` or assert on its internals (design-doc
/// round-1 handoff warning: an observer that moves with the behavior is a
/// false green); they drive the CONTROLLER through the same public
/// API/fakes the pre-existing suite uses, and assert on what the controller
/// hands back — i.e. they observe from outside the seam. M6 P2.2 (F-08)
/// adds one direct `PhotoSource.fallbackAfterNativeFailure` case, matching
/// the sibling probe test files (the 'photo source probe' group et al.) that
/// already import photo_source.dart directly for a static method's own
/// contract rather than its wiring.
///
/// Real samples only, per repo convention (see dng_embedded_jpeg_extractor_test.dart):
/// ../ceyx/image_samples/.
/// An opaque (alpha 0xFF) RGBA8 fixture of [pixelCount] pixels: the
/// identity-transform short-circuit in decoded_rgba_image_provider.dart
/// asserts every RAW decode is opaque, so a zero-filled buffer would trip it.
Uint8List _opaqueRgba(int pixelCount) {
  final bytes = Uint8List(pixelCount * 4);
  for (var p = 0; p < pixelCount; p++) {
    bytes[p * 4 + 3] = 0xFF;
  }
  return bytes;
}

// --- top-level helpers for the 'photo source two phase' group ---
NativeImageLoad _loaderReturning(NativeImageResult result) =>
    (path, {required purpose, targetLongEdge}) async => result;

Future<DecodedRgba> _decoderTwoPhase(String path) async {
  final bytes = Uint8List(8 * 6 * 4);
  for (var p = 0; p < 8 * 6; p++) {
    bytes[p * 4 + 3] = 255;
  }
  return DecodedRgba(rgba: bytes, width: 8, height: 6);
}

Future<DecodedRgba> _throwingDecoderTwoPhase(String path) async =>
    throw StateError('boom');

Future<Uint8List> _encoderTwoPhase(
  Uint8List rgba, {
  required int width,
  required int height,
  required int quality,
}) async => Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);

/// Compares every field the pipeline reads, `fullRes` by presence only (the
/// two runs decode separately, so their buffers are different objects).
void expectSameOutcome(SourceOutcome split, SourceOutcome oneShot) {
  expect(split.payload.runtimeType, oneShot.payload.runtimeType);
  expect(split.observedCost, oneShot.observedCost);
  expect(split.deferred, oneShot.deferred);
  expect(split.exifOrientation, oneShot.exifOrientation);
  expect(split.failureCode, oneShot.failureCode);
  expect(split.fullRes == null, oneShot.fullRes == null);
  if (split.payload is EncodedPayload) {
    expect(
      (split.payload! as EncodedPayload).bytes,
      orderedEquals((oneShot.payload! as EncodedPayload).bytes),
    );
  }
}

// --- top-level helpers for the 'photo source probe' group ---
// Real samples only, per repo red line: ../ceyx/image_samples/.
// The whole point of the probe is that it reads CONTENT, so a synthetic
// fixture would only test the parser, not the claim.

// --- top-level helpers for the 'photo source single probe' group ---
// The user's single-probe ruling, made mechanical.
//
// The rejected seam asked one question per call: probe() for the rung, then
// probeOrientation() for the orientation. Two opens, two header+IFD0 walks,
// and -- worse -- a debounced RAW decode that went back to the native bridge
// for a value the first walk already had in its hand. These tests pin the
// three properties that make a re-split fail here rather than in review:
//
//   TC-090  ONE file open per probe, counted
//   TC-091  the fused orientation equals the dedicated reader's answer
//   TC-092  AC14's <=300 KB budget measured over the COMBINED probe
//   TC-093  an expensive item reaches its RAW decode with ZERO loader calls
//
// Real samples only (repo red line, ../ceyx/image_samples/): the probe's
// whole claim is about content, so a synthetic fixture would only exercise the
// parser.




// --- top-level helpers for the 'photo source composite gate' group ---
// Deliverable 2, plumbing half: the gate injected at the composition root
// actually reaches every compositing call on the decode-completion path.
// TC-902 / TC-903.



/// Counts slot requests and opens them immediately, so a test can assert
/// "the gate was consulted" without also having to drive completion order.
class CountingGate {
  int requests = 0;
  Future<void> call() {
    requests++;
    return Future<void>.value();
  }
}

late DecodedRgba lastDecoded;
Future<DecodedRgba> _throwingDecoderFullres(String path) async =>
    throw StateError('decode failed');

Future<Uint8List> _encoderFullres(
  Uint8List rgba, {
  required int width,
  required int height,
  required int quality,
}) async => Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);

// --- top-level helpers for the 'photo source reencode' group ---
Future<T> withStubDecoder<T>(
  EncodedRgbaDecoder stub,
  Future<T> Function() body,
) async {
  final previous = debugEncodedRgbaDecoderOverride;
  debugEncodedRgbaDecoderOverride = stub;
  try {
    return await body();
  } finally {
    debugEncodedRgbaDecoderOverride = previous;
  }
}

/// Opaque (alpha 0xFF): the identity-transform short-circuit in
/// decoded_rgba_image_provider.dart asserts every RAW decode is opaque, so a
/// zero-filled buffer would trip it.
Uint8List _opaqueRgbaReencode(int pixelCount) {
  final bytes = Uint8List(pixelCount * 4);
  for (var p = 0; p < pixelCount; p++) {
    bytes[p * 4 + 3] = 0xFF;
  }
  return bytes;
}

Future<DecodedRgba> _fakeDecoder(String path) async =>
    DecodedRgba(rgba: _opaqueRgbaReencode(64 * 48), width: 64, height: 48);

Future<Uint8List> _fakeEncoder(
  Uint8List rgba, {
  required int width,
  required int height,
  required int quality,
}) async => Uint8List.fromList([0xFF, 0xD8, width & 0xFF, height & 0xFF]);

// --- top-level helpers for the 'photo source single materialize' group ---
/// T2 (docs/logs/2026-09-06/h1h2-plan.md, spec §1.6/§3 AC-H1-2): independent
/// red->green proof that [PhotoSource.decodePhase] /
/// [PhotoSource.decodePhaseExpensive] materialize the decoded RGBA buffer
/// into a `ui.Image` EXACTLY ONCE per decode, for a non-identity EXIF
/// orientation (orientation 6 forces the GPU pass -- see
/// the 'p0 perf instrumentation' group's (lane_priority_misc_test.dart) `needsRawDecodeLoaderOrientation6` convention).
///
/// Observation seam: `PerfLog.testSink` (lib/perf/perf_log.dart:245),
/// deliberately NOT `debugPrint` capture (lessons-learned 2026-08-17:
/// debugPrint is process-wide and order-dependent across the suite).
/// `testSink` fires BEFORE the `PerfLog.enabled` gate, so no file I/O or
/// `PerfLog.init` is needed to observe emitted lines.
///
/// TC-1001 (grepped for collision against the whole tree, incl. untracked,
/// at paste time -- highest prior in docs/sop/unit_test.md was TC-997).
///
/// PRE-REGISTRATION / expected RED (before T1 landed): the pre-change
/// `decodePhase`/`decodePhaseExpensive` body called BOTH
/// `decodedRgbaToOrientedFullRes` AND `decodedRgbaToPixelPayload` on the same
/// `decoded` buffer for a non-identity orientation -- two separate
/// `_imageFromPixels` calls, hence two `materialize|` events with two
/// DIFFERENT `id=` values (id = `identityHashCode(decoded.rgba)`, which is
/// stable across both calls since it is the SAME buffer -- so the red
/// signature is "two events, same id", not "two different ids"). The fixed
/// shape derives the window payload from the already-materialized oriented
/// image via `pixelPayloadFromOrientedImage`, which performs zero additional
/// `_imageFromPixels` calls -- so exactly one `materialize|` event should
/// appear post-fix.
///
/// TIMELINE NOTE: T1 landed mid-round, in this shared tree, before this
/// file's tests could be run against a genuinely pre-T1 state -- both
/// twinned call sites (`decodePhase` and `decodePhaseExpensive`) were
/// already committed (commit `c10e9c5`) by the time this test harness was
/// correctly wired (an earlier harness bug -- `PerfLog.testSink` alone does
/// not bypass the emit sites' own `if (PerfLog.enabled)` guard -- produced a
/// false "0 events" reading first; fixed by also setting
/// `PerfLog.enabled = true`, still with no `PerfLog.init()` call so no file
/// I/O is introduced). Both tests are GREEN against this tree from the
/// first correctly-wired run.
///
/// Per "do not fabricate red evidence": RED was NOT invented by mutating
/// this test. Instead, the actual pre-T1 commit (`0b08152`, T1's parent) was
/// materialized read-only via `git show 0b08152:<path>`, `cp`-swapped into
/// place (never `git checkout --`/`stash`/`reset`, per the shared-tree red
/// lines), the suite run, and the swap `cp`-restored from a backup
/// immediately after -- `git status --porcelain` confirmed a clean restore
/// (byte-identical `diff -q` against the pre-swap backup) before this file
/// was finalized. Both TC-1001 and TC-1001b went RED exactly as predicted:
/// two `materialize|` events sharing the same `id=` (the SAME
/// `decoded.rgba` buffer materialized twice). Full run, with the
/// prediction written above the output, filed at
/// `docs/logs/2026-09-06/t2-redproof-single-materialize.txt`.

void main() {
  group('photo source', () {
      TestWidgetsFlutterBinding.ensureInitialized();

      const noPreviewSample = kSampleNoPreviewDng;

      test(
        'a .dng with no embedded preview still falls through to hasFailed, '
        'not a crash, when the native preview channel fails',
        () async {
          final path = '${sampleRootDir.path}/$noPreviewSample';

          final timers = ManualTimers();
          final controller = ImagePreloadController(
            createDisplaySurface: fakeDisplaySurfaceFactory,
            imageLoader: (requestedPath, {required purpose, int? targetLongEdge}) async {
              return const NativeImageFailure(
                'NULL_RESULT',
                'simulated native failure',
              );
            },
            createTimer: timers.create,
          );
          addTearDown(controller.dispose);

          final items = [PhotoItem(id: 'dng-2', files: [File(path)])];

          await controller.preloadImages(
            items: items,
            selectedItemId: 'dng-2',
            notifyLoaded: () {},
          );

          // The OBSERVATION POINT moved, not the behaviour under test. Under the
          // user's probe-first ruling (Amendment 3 clause 2) the content probe
          // measures this no-preview .dng as expensive BEFORE any loader call, so
          // the immediate pass defers it -- frozen TC-088 requires exactly zero
          // loader calls for it at distance 0. The fall-through to hasFailed now
          // happens on the debounced pass instead of inline, so the assertions
          // below have to be read after that pass, not the instant preloadImages
          // returns. Both assertions and this test's intent are unchanged.
          //
          // The test owns the debounce clock: fire it and let the pass land.
          await settleWithClock(controller, timers);

          expect(controller.imageBytesFor('dng-2'), isNull);
          expect(controller.hasFailed('dng-2'), isTrue);
        },
        skip: samplePhotosSkipReason,
      );

      test(
        'non-TIFF garbage saved under a .jpg extension is still a permanent '
        'miss when the native preview channel fails (proves the magic check, '
        'not the extension, is what discriminates)',
        () async {
          final tmpDir = await makeTempDir('halcyon_photo_source_gate_negative_');
          final garbageJpgFile = File('${tmpDir.path}/not-an-image.jpg');
          await garbageJpgFile.writeAsBytes(
            List<int>.generate(64, (i) => i % 256),
          );

          final controller = ImagePreloadController(
            createDisplaySurface: fakeDisplaySurfaceFactory,
            imageLoader: (requestedPath, {required purpose, int? targetLongEdge}) async {
              return const NativeImageFailure(
                'NULL_RESULT',
                'simulated native failure',
              );
            },
          );
          addTearDown(controller.dispose);

          final items = [PhotoItem(id: 'jpg-2', files: [garbageJpgFile])];

          await controller.preloadImages(
            items: items,
            selectedItemId: 'jpg-2',
            notifyLoaded: () {},
          );

          // PHASE 3 settle: the permanent-miss latch is now recorded after the
          // pass returns, so wait for the LATCH (not for a payload -- there never
          // is one here). Both assertions are unchanged, and the isNull one is
          // strictly harder to satisfy after this wait than before it.
          await waitForState(
            controller.progress,
            () => controller.hasFailed('jpg-2'),
            reason: 'the permanent-miss latch to be recorded',
          );
          expect(controller.imageBytesFor('jpg-2'), isNull);
          expect(controller.hasFailed('jpg-2'), isTrue);
        },
      );

      test(
        'fallbackAfterNativeFailure recovers a non-DNG RAW with an embedded '
        'preview (extension gate removed)',
        () async {
          final dir = await makeTempDir('photo_source_f08');
          final withPreview = File('${sampleDngDir.path}/$kSamplePreviewDng');
          final asNef = File('${dir.path}/sample.nef');
          await withPreview.copy(asNef.path);
          expect(await PhotoSource.fallbackAfterNativeFailure(asNef.path), isNotNull);
        },
        skip: samplePhotosSkipReason,
      );

      // -------------------------------------------------------------------
      // ACCEPTANCE #2 (user ruling 2026-08-26). The loader no longer pre-empts a
      // container whose declared previews are all unreadable — it routes it to the
      // decoder. AD-022's requirement that the two "no preview" end states stay
      // TELLABLE APART survives that override, and THIS is where it is proven:
      // at the point the failure surfaces, with the decode outcome known.
      //
      // Asserted on the surfaced failure CODES, not on the loader's flag. The flag
      // is the mechanism; two different codes reaching the caller is the
      // requirement. A test that only checked the flag would still pass if this
      // layer dropped it on the floor.
      //
      // Direct against PhotoSource.load with fakes, deliberately: driving a real
      // decode failure through the controller would need a genuinely broken
      // container AND a real decoder, and would prove less.
      // -------------------------------------------------------------------
      group('AD-022 after the pre-empt override: the two no-preview states stay '
          'distinguishable once the decode outcome is known', () {
        Future<String?> failureCodeWhenDecodeFails({
          required bool declaredPreviewsUnreadable,
        }) async {
          final source = PhotoSource(
            loader: (path, {required purpose, int? targetLongEdge}) async => NativeImageNeedsRawDecode(
              exifOrientation: kDefaultExifOrientation,
              declaredPreviewsUnreadable: declaredPreviewsUnreadable,
            ),
            dngDecoder: (path) async => throw _corruptFile(),
            payloadEncoder: throwingPayloadEncoder,
          );
          final outcome = await source.load('/fake/x.dng', longEdge: 2800);
          expect(outcome.payload, isNull);
          return outcome.failureCode;
        }

        test('previews declared but unreadable AND the decode also failed '
            'surfaces the broken-file code', () async {
          expect(
            await failureCodeWhenDecodeFails(declaredPreviewsUnreadable: true),
            'DNG_PARSE_FAILED',
          );
        });

        test('no preview declared and the decode failed stays the uniform miss, '
            'NOT the broken-file code', () async {
          expect(
            await failureCodeWhenDecodeFails(declaredPreviewsUnreadable: false),
            isNull,
          );
        });

        test('the two codes actually differ — the states are not collapsed',
            () async {
          final broken =
              await failureCodeWhenDecodeFails(declaredPreviewsUnreadable: true);
          final ordinary =
              await failureCodeWhenDecodeFails(declaredPreviewsUnreadable: false);
          expect(broken, isNot(ordinary));
        });

        test('a container with unreadable previews whose decode SUCCEEDS is not '
            'reported broken at all — the point of the override', () async {
          final source = PhotoSource(
            loader: (path, {required purpose, int? targetLongEdge}) async => const
                NativeImageNeedsRawDecode(
              exifOrientation: kDefaultExifOrientation,
              declaredPreviewsUnreadable: true,
            ),
            dngDecoder: (path) async => DecodedRgba(
              // Opaque fixture (alpha 0xFF): the identity-transform short-circuit
              // (decoded_rgba_image_provider.dart) asserts every RAW decode is
              // opaque; a zero-filled buffer trips that assert and turns this
              // decode-succeeds case into a caught exception.
              rgba: _opaqueRgba(4 * 4),
              width: 4,
              height: 4,
            ),
            payloadEncoder: throwingPayloadEncoder,
          );
          final outcome = await source.load('/fake/x.dng', longEdge: 2800);
          expect(outcome.failureCode, isNull);
          expect(outcome.payload, isNotNull);
        });
      });

      group('TC-321: a corrupt TIFF is an ordinary permanent miss', () {
        test('a throwing decoder on a TIFF yields failureCode null, NOT '
            'DNG_PARSE_FAILED', () async {
          final source = PhotoSource(
            // What Task 2's loader branch returns for a .tif at preview:
            // declaredPreviewsUnreadable is structurally false because no preview
            // probe ever runs for a bitmap container.
            loader: (path, {required purpose, int? targetLongEdge}) async =>
                const NativeImageNeedsRawDecode(exifOrientation: 1),
            dngDecoder: (path) async => throw _corruptFile(),
            payloadEncoder: throwingPayloadEncoder,
          );
          final outcome = await source.load('/tmp/broken.tif', longEdge: 2800);
          expect(outcome.payload, isNull);
          expect(outcome.deferred, isFalse);
          expect(
            outcome.failureCode,
            isNull,
            reason: 'DNG_PARSE_FAILED is reserved for a RAW container whose '
                'declared previews were all unreadable (AD-022)',
          );
          expect(outcome.observedCost, SourceCost.expensive);
        });

        test('any other throw from the decoder is transient, not a miss',
            () async {
          final source = PhotoSource(
            loader: (path, {required purpose, int? targetLongEdge}) async =>
                const NativeImageNeedsRawDecode(
                  exifOrientation: 1,
                  declaredPreviewsUnreadable: true,
                ),
            dngDecoder: (path) async => throw StateError('buffer pool'),
            payloadEncoder: throwingPayloadEncoder,
          );
          final outcome = await source.load('/tmp/x.dng', longEdge: 2800);
          expect(outcome.payload, isNull);
          expect(outcome.failureCode, kTransientDecodeFailureCode);
        });

        test('the DNG_PARSE_FAILED arm is still reachable for a RAW container '
            'with unreadable declared previews', () async {
          // Negative control: without this, the test above would also pass if the
          // DNG_PARSE_FAILED arm had simply been deleted.
          final source = PhotoSource(
            loader: (path, {required purpose, int? targetLongEdge}) async =>
                const NativeImageNeedsRawDecode(
                  exifOrientation: 1,
                  declaredPreviewsUnreadable: true,
                ),
            dngDecoder: (path) async => throw _corruptFile(),
            payloadEncoder: throwingPayloadEncoder,
          );
          final outcome = await source.load('/tmp/broken.dng', longEdge: 2800);
          expect(outcome.failureCode, 'DNG_PARSE_FAILED');
        });
      });

  });

  group('photo source two phase', () {
      TestWidgetsFlutterBinding.ensureInitialized();

      final cases = <String, PhotoSource>{
        'cheap jpeg': PhotoSource(
          loader: _loaderReturning(
            NativeImageBytes(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9])),
          ),
          dngDecoder: _decoderTwoPhase,
          payloadEncoder: throwingPayloadEncoder,
        ),
        'raw success': PhotoSource(
          loader: _loaderReturning(
            const NativeImageNeedsRawDecode(exifOrientation: 1),
          ),
          dngDecoder: _decoderTwoPhase,
          payloadEncoder: _encoderTwoPhase,
        ),
        'no decoder': PhotoSource(
          loader: _loaderReturning(
            const NativeImageNeedsRawDecode(exifOrientation: 1),
          ),
          payloadEncoder: throwingPayloadEncoder,
        ),
        'throwing decoder': PhotoSource(
          loader: _loaderReturning(
            const NativeImageNeedsRawDecode(exifOrientation: 1),
          ),
          dngDecoder: _throwingDecoderTwoPhase,
          payloadEncoder: _encoderTwoPhase,
        ),
      };

      // TC-831a
      cases.forEach((name, source) {
        test('two-phase equals one-shot: $name', () async {
          final oneShot = await source.load('x.dng', longEdge: 64);
          final split = await source.encodePhase(
            await source.decodePhase('x.dng', longEdge: 64),
          );
          expectSameOutcome(split, oneShot);
          oneShot.fullRes?.image?.dispose();
          split.fullRes?.image?.dispose();
        });
      });

      // TC-831a (deferred arm needs allowExpensive: false)
      test('two-phase equals one-shot: deferred', () async {
        final source = PhotoSource(
          loader: _loaderReturning(
            const NativeImageNeedsRawDecode(exifOrientation: 6),
          ),
          dngDecoder: _decoderTwoPhase,
          payloadEncoder: _encoderTwoPhase,
        );
        final oneShot =
            await source.load('x.dng', longEdge: 64, allowExpensive: false);
        final split = await source.encodePhase(
          await source.decodePhase('x.dng', longEdge: 64, allowExpensive: false),
        );
        expectSameOutcome(split, oneShot);
        expect(split.deferred, isTrue);
        expect(split.exifOrientation, 6);
      });

  });

  group('photo source probe', () {
      final dngDir = sampleDngDir;
      sampleJpgDir;
      final hasSamples = samplePhotosAvailable;

      // The display window this pipeline actually asks for.
      const windowLongEdge = 2800;

      group('PhotoSource.probeSource (cost gate)', () {
        // THE KILLER for the entire cost-gate premise. The pre-M3 rule was "a
        // .dng needs an expensive RAW decode", and the design's central
        // measurement is that this is wrong 13 times in 14. Both halves are
        // asserted by NAME, so neither a probe that answers `expensive` for
        // everything (the old behaviour, which would still "work") nor one that
        // answers `cheap` for everything (which would strand the no-preview file
        // in a 9-wide decode storm) can pass.
        test('TC-072 content, not the extension, decides the rung: the SAME '
            'extension yields both answers', () async {
          final withPreview = File('${dngDir.path}/$kSamplePreviewDng');
          final withoutPreview =
              File('${sampleRootDir.path}/$kSampleNoPreviewDng');
          expect(withPreview.existsSync(), isTrue, reason: 'sample missing');
          expect(withoutPreview.existsSync(), isTrue, reason: 'sample missing');

          expect(
            (await PhotoSource.probeSource(
              withPreview.path,
              longEdge: windowLongEdge,
            )).cost,
            SourceCost.cheap,
            reason: 'this .dng carries a full-size embedded JPEG; charging it a '
                'RAW decode is the 13-in-14 error M3 exists to fix',
          );
          expect(
            (await PhotoSource.probeSource(
              withoutPreview.path,
              longEdge: windowLongEdge,
            )).cost,
            SourceCost.expensive,
            reason: 'this .dng has no usable embedded JPEG -- promoting it to the '
                'cheap rung puts nine FFI decodes in flight at once',
          );
        }, skip: hasSamples ? null : 'no local samples');

        test('TC-076 an unmeasurable file is UNDETERMINED, not expensive', () async {
          expect(
            (await PhotoSource.probeSource(
              '/tmp/halcyon-no-such-file.dng',
              longEdge: windowLongEdge,
            )).cost,
            isNull,
            reason: 'null and expensive must stay distinct: the caller resolves '
                'the undetermined case from the first bridge answer instead of '
                'guessing a rung (frozen contract A-section-2)',
          );
        });
      });

  });

  group('photo source single probe', () {
      TestWidgetsFlutterBinding.ensureInitialized();

      sampleJpgDir;
      final hasSamples = samplePhotosAvailable;

      // The no-preview witness: the one sample in fourteen that genuinely needs a
      // RAW decode, and therefore the only one whose orientation the pipeline must
      // carry across the debounce.
      final noPreviewDng = File('${sampleRootDir.path}/$kSampleNoPreviewDng');

      const windowLongEdge = 2800;

      group('single-probe seam', () {
        // A single walk must not be a DEGRADED walk. If the fused version ever
        // guessed -- folding an unreadable tag to 1, say -- the RAW decode would
        // silently orient pixels wrongly and nothing downstream would notice.
        test('TC-091 the fused orientation equals the dedicated reader',
            () async {
          // One file per orientation route: orientation 1, orientation 8, and
          // a file with no embedded preview.
          for (final file in [
            File('${sampleDngDir.path}/$kSamplePreviewDng'),
            File('${sampleDngDir.path}/$kSampleRotatedPreviewDng'),
            noPreviewDng,
          ]) {
            expect(
              (await PhotoSource.probeSource(
                file.path,
                longEdge: windowLongEdge,
              )).exifOrientation,
              await DngEmbeddedJpegExtractor.readOrientation(file.path),
              reason: file.path,
            );
          }
        }, skip: hasSamples ? null : 'no local samples');

      });

      // The caller's list is LIVE. AppState hands the controller its own photo
      // list and clears it on a folder reload, which can land in the middle of one
      // of preloadImages' awaits -- after which `items.length - 1` is -1 and the
      // retention-window clamp throws ArgumentError from inside an async gap.
      //
      // The aliasing always existed; probe-first made it reachable on the ordinary
      // path by adding an await before the clamp. The fix is a snapshot at entry,
      // and this is the assertion that fails if anyone removes it: the list is
      // emptied while the first probe is still in flight, which is precisely the
      // window the crash lived in.
      test('TC-094 emptying the caller list mid-load does not crash preloadImages',
          () async {
        expect(noPreviewDng.existsSync(), isTrue, reason: 'sample missing');
        final controller = ImagePreloadController(
          createDisplaySurface: fakeDisplaySurfaceFactory,
          imageLoader: (path, {required purpose, int? targetLongEdge}) async =>
              const NativeImageFailure('NULL_RESULT', 'not the subject'),
        );
        addTearDown(controller.dispose);
        controller.updateTargetSize(800, 600);

        final live = [PhotoItem(id: 'live-0', files: [noPreviewDng])];
        final pending = controller.preloadImages(
          items: live,
          selectedItemId: 'live-0',
          notifyLoaded: () {},
        );
        // Mid-flight, exactly as a folder reload does it.
        live.clear();

        await expectLater(
          pending,
          completes,
          reason: 'preloadImages must not index a list the caller mutated under '
              'it -- before the snapshot this threw ArgumentError from the '
              'window clamp',
        );
      }, skip: hasSamples ? null : 'no local samples');

  });

  group('photo source fullres handle', () {
      TestWidgetsFlutterBinding.ensureInitialized();

      // TC-827c -- a decode that fails leaves no handle and no fullRes.
      test('a throwing decoder returns no handle to leak', () async {
        const source = PhotoSource(
          loader: needsRawDecodeLoaderOrientation6,
          dngDecoder: _throwingDecoderFullres,
          payloadEncoder: _encoderFullres,
        );
        final outcome = await source.load('x.dng', longEdge: 0);
        expect(outcome.payload, isNull);
        expect(outcome.fullRes, isNull);
      });

  });

  group('photo source reencode', () {
      TestWidgetsFlutterBinding.ensureInitialized();

      // TC-364
      test('load() re-encodes a decoded RAW into a plain EncodedPayload', () async {
        const source = PhotoSource(
          loader: needsRawDecodeLoader,
          dngDecoder: _fakeDecoder,
          payloadEncoder: _fakeEncoder,
        );
        final outcome = await source.load('x.dng', longEdge: 32);
        expect(outcome.payload, isA<EncodedPayload>());
        expect((outcome.payload! as EncodedPayload).bytes.first, 0xFF);
        // The piggyback RGBA must SURVIVE the re-encode: it is a free tier-2 upload.
        expect(outcome.fullRes, isNotNull);
      });

      // TC-421
      test('a throwing payloadEncoder keeps the loader bytes identical '
          '(compressed-residency v2 Task 2: the wrap-only arm is gone, so '
          'the bytes now go through normalizeEncodedPayload -- which still '
          'decodes to try the re-encode, then falls back to the original '
          'bytes when the encoder throws)', () async {
        final fileBytes = Uint8List.fromList(
          List<int>.filled(kNormalizePassthroughMaxBytes + 1, 9),
        );
        var decodes = 0;
        final source = PhotoSource(
          loader: (path, {required purpose, int? targetLongEdge}) async => NativeImageBytes(fileBytes),
          payloadEncoder: throwingPayloadEncoder,
        );
        final outcome = await withStubDecoder(
          (bytes) async {
            decodes++;
            return (rgba: Uint8List(4), width: 1, height: 1);
          },
          () => source.load('/x/a.jpg', longEdge: 2800),
        );
        expect(
          identical((outcome.payload! as EncodedPayload).bytes, fileBytes),
          isTrue,
        );
        // The wrap-only early return is gone (Task 2): normalizeEncodedPayload
        // now always attempts the decode before falling back, so this count
        // moves from 0 to 1. The identity-fallback guarantee above -- the
        // assertion this test actually exists to pin -- is unchanged.
        expect(decodes, 1);
      });

  });

  group('photo source lazy fallback', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    setUp(() {
      resetPixelFallbackCounters();
      resetReencodeCounters();
    });

    tearDown(() {
      PerfLog.testSink = null;
      PerfLog.enabled = false;
    });

    // TC-1041 (WP1, AC1.3). Laziness must not cost the failure path its
    // displayable result: the thunk fires exactly once when the encoder throws.
    test('encode failure still yields a displayable payload', () async {
      final source = PhotoSource(
        loader: needsRawDecodeLoader,
        dngDecoder: _fakeDecoder,
        payloadEncoder:
            (rgba, {required width, required height, required quality}) async =>
                throw StateError('encoder down'),
      );
      final outcome = await source.load('a.dng', longEdge: 32);
      expect(outcome.payload, isA<PixelPayload>());
      expect(pixelFallbackBuilds, 1);
      expect(reencodeFallbacks, 1);
    });

    // TC-1041b (WP1, AC1.6). The thunk must not outlive the encode: once
    // `encodePhase` has produced a final payload, nothing reachable from the
    // outcome holds the closure (SourceOutcome carries no fallback field), so
    // the retained-closure counter is back to zero. Asserted mechanically
    // rather than argued from the closure's capture list.
    test('the fallback closure is not retained past a successful encode',
        () async {
      const source = PhotoSource(
        loader: needsRawDecodeLoader,
        dngDecoder: _fakeDecoder,
        payloadEncoder: _fakeEncoder,
      );
      final outcome = await source.load('a.dng', longEdge: 32);
      expect(outcome.payload, isA<EncodedPayload>());
      expect(pixelFallbackBuilds, 0);
      expect(
        debugPixelFallbackRetained,
        0,
        reason: 'encodePhase must drop the thunk before it returns',
      );
    });

  });
}

/// Set immediately before each `PhotoSource` call in this file -- `const`
/// `PhotoSource` construction requires top-level function references, so the
/// fixture itself is threaded through this mutable top-level instead of a
/// closure.
late DecodedRgba lastDecodedFixture;


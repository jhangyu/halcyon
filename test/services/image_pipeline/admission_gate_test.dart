import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/frame_bytes.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_preload_controller.dart';
import 'package:halcyon_flutter/services/image_pipeline/inflight_bytes_budget.dart';
import 'package:halcyon_flutter/services/image_pipeline/retention_policy.dart';

import '../../support/preload_fixtures.dart' show waitForState;
import '../../support/loader_stubs.dart';
import '../../support/fake_display_surface.dart';

void main() {
  // S1.1/S1.4 (2026-09-11). Replaces the `inflightByteBudgetFor` group, which
  // pinned the DELETED retention-derived rule (TC-1042/TC-1042b): the decode
  // budget no longer takes a RetentionPolicy at all, so those two cases cannot
  // be migrated, only replaced.
  group('decodeInflightByteBudget', () {
    // TC-1120
    test('sizes the budget from lane width, not from any retention policy', () {
      expect(
        decodeInflightByteBudget(decodeLaneWidth: 4),
        5 * kNominalFullFrameBytes,
      );
      expect(
        decodeInflightByteBudget(decodeLaneWidth: 8),
        9 * kNominalFullFrameBytes,
      );
    });

    // TC-1121
    test('keeps the historical two-frame floor at the narrowest width', () {
      expect(
        decodeInflightByteBudget(decodeLaneWidth: 1),
        2 * kNominalFullFrameBytes,
      );
    });

    // TC-1122
    test('clamps to the measured-safe maximum lane width', () {
      expect(
        decodeInflightByteBudget(decodeLaneWidth: 16),
        decodeInflightByteBudget(decodeLaneWidth: kMaxDecodeLaneWidth),
      );
      expect(
        decodeInflightByteBudget(decodeLaneWidth: 16),
        (kMaxDecodeLaneWidth + 1) * kNominalFullFrameBytes,
      );
    });

    // TC-1123
    test('treats machine memory as a ceiling and never as the driver', () {
      const bigMachine = 256 * 1024 * 1024 * 1024; // 256 GiB
      for (var width = 1; width <= kMaxDecodeLaneWidth; width++) {
        expect(
          decodeInflightByteBudget(
            decodeLaneWidth: width,
            physicalMemoryBytes: bigMachine,
          ),
          decodeInflightByteBudget(decodeLaneWidth: width),
          reason: 'the RAM reading must not move the budget at width $width',
        );
      }
    });

    // TC-1124
    test('re-floors at two frames when the memory ceiling is lower', () {
      // 2 nominal frames = 72,721,728 B since mem8 T15b re-derived the
      // decode-output constant to yuv420 (it was 193,924,608 at rgba8), so
      // the machine satisfying this test's premise had to shrink with it:
      // 256 MiB * 25% = 67,108,864 B, below the floor. 512 MiB no longer
      // qualifies -- its 25% is 134,217,728 B, already ABOVE two yuv420
      // frames. The premise assertion below is what caught that when the
      // constant moved, instead of the test quietly measuring the ceiling.
      const smallMachine = 256 * 1024 * 1024;
      expect(
        smallMachine * decodeInflightBudgetMemoryCeilingPercent ~/ 100,
        lessThan(2 * kNominalFullFrameBytes),
        reason: 'the premise: the ceiling alone would go below the floor',
      );
      expect(
        decodeInflightByteBudget(
          decodeLaneWidth: 8,
          physicalMemoryBytes: smallMachine,
        ),
        2 * kNominalFullFrameBytes,
      );
    });

    // TC-1125
    test('ignores a non-positive memory reading', () {
      expect(
        decodeInflightByteBudget(decodeLaneWidth: 4, physicalMemoryBytes: 0),
        decodeInflightByteBudget(decodeLaneWidth: 4),
      );
      expect(
        decodeInflightByteBudget(decodeLaneWidth: 4, physicalMemoryBytes: -1),
        decodeInflightByteBudget(decodeLaneWidth: 4),
      );
    });
  });

  group('InflightBytesBudget.tryAcquire', () {
    // TC-1042c
    test('admits what fits and refuses what does not, without blocking', () {
      final budget = InflightBytesBudget(maxBytes: 100);
      expect(budget.tryAcquire(60), isNotNull);
      expect(budget.tryAcquire(60), isNull);
      expect(budget.inFlightBytes, 60);
      expect(budget.tryAcquire(40), isNotNull);
      expect(budget.inFlightBytes, 100);
    });

    // TC-1042d
    test('an oversized request is admitted only when nothing is in flight', () {
      final budget = InflightBytesBudget(maxBytes: 100);
      expect(budget.tryAcquire(500), isNotNull);
      expect(budget.inFlightBytes, 500);
      expect(budget.tryAcquire(500), isNull);
    });

    // TC-1042e
    test('a parked blocking waiter is not overtaken by tryAcquire', () async {
      final budget = InflightBytesBudget(maxBytes: 100);
      expect(budget.tryAcquire(100), isNotNull);
      // ignore: unawaited_futures
      budget.acquire(100);
      expect(budget.waitingCount, 1);
      expect(budget.tryAcquire(1), isNull,
          reason: 'head-of-queue fairness must hold for tryAcquire too');
    });
  });

  group('InflightBytesBudget.adjust', () {
    // TC-1042f
    test('corrects an estimate up and down against the live epoch', () {
      final budget = InflightBytesBudget(maxBytes: 1000);
      final epoch = budget.tryAcquire(500)!;
      budget.adjust(500, 700, epoch: epoch);
      expect(budget.inFlightBytes, 700);
      budget.adjust(700, 100, epoch: epoch);
      expect(budget.inFlightBytes, 100);
    });

    // TC-1042g
    test('is a no-op against a stale epoch (TC-886 rule)', () {
      final budget = InflightBytesBudget(maxBytes: 1000);
      final epoch = budget.tryAcquire(500)!;
      budget.clear();
      budget.adjust(500, 900, epoch: epoch);
      expect(budget.inFlightBytes, 0);
    });

    // TC-1042h
    test('a downward adjustment admits a parked waiter', () async {
      final budget = InflightBytesBudget(maxBytes: 100);
      final epoch = budget.tryAcquire(100)!;
      var admitted = false;
      // ignore: unawaited_futures
      budget.acquire(50).then((_) => admitted = true);
      await Future<void>.delayed(Duration.zero);
      expect(admitted, isFalse);
      budget.adjust(100, 10, epoch: epoch);
      await Future<void>.delayed(Duration.zero);
      expect(admitted, isTrue);
    });
  });

  group('admission_gate_test.dart (controller)', () {
    /// A 4x4 OPAQUE RGBA frame, orientation 1 -- identity short-circuit, so no
    /// `ui.Image` handle is created. Same fixture shape as `encode_test.dart`.
    DecodedRgba decodedFixture() {
      final rgba = Uint8List(4 * 4 * 4);
      for (var i = 0; i < rgba.length; i += 4) {
        rgba[i] = 0x40;
        rgba[i + 1] = 0x80;
        rgba[i + 2] = 0xC0;
        rgba[i + 3] = 0xFF;
      }
      return DecodedRgba(rgba: rgba, width: 4, height: 4);
    }

    ImagePreloadController buildController({
      required Future<DecodedRgba> Function(String path) decoder,
      Future<Uint8List> Function(
        Uint8List rgba, {
        required int width,
        required int height,
        required int quality,
      })? encoder,
      int decodeLaneWidth = 1,
      int? inflightByteBudget,
      RetentionPolicy retention = const RetentionPolicy.floor(),
    }) {
      return ImagePreloadController(
        createDisplaySurface: fakeDisplaySurfaceFactory,
        imageLoader: needsRawDecodeLoader,
        dngDecoder: (path) => decoder(path),
        payloadEncoder:
            encoder ??
            (rgba, {required width, required height, required quality}) async =>
                Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
        decodeLaneWidth: decodeLaneWidth,
        inflightByteBudget: inflightByteBudget,
        retention: retention,
      );
    }

    TestWidgetsFlutterBinding.ensureInitialized();

    // ---- WP1.1: the budget follows the lane width, not the retention tier ---

    // ---- WP1.2: real-size re-accounting (AC2) -----------------------------

    // TC-1130 (AC2) -- PLAN DEVIATION, reported to lead. The plan predicted
    // `debugAdmissionAdjustmentCount == 0` here on the theory that a throwing
    // decode never reaches the re-accounting seam. It does: `PhotoSource`'s
    // decode phase SWALLOWS the decoder failure and returns a decode carrying
    // no frame, so the seam runs and settles the charge to 0 (observed count
    // 1, ledger 0). The invariant that matters -- no bytes stranded -- is
    // asserted as written; the count assertion is expressed against the
    // observed behaviour rather than the prediction.
    test('a failing decode settles its admission to zero and strands nothing',
        () async {
      final controller = buildController(
        decoder: (path) async => throw StateError('decode down'),
        decodeLaneWidth: 1,
      );
      addTearDown(controller.dispose);
      controller.updateTargetSize(32, 32);
      await controller
          .preloadImages(
            items: rawItems(['a']),
            selectedItemId: 'a',
            notifyLoaded: () {},
          )
          .timeout(const Duration(seconds: 5));
      await waitForState(
          controller.progress,
          () => controller.debugAdmissionAdjustmentCount == 1 &&
              controller.debugInflightBytes == 0);
      expect(controller.debugInflightBytes, 0);
      expect(
        controller.debugAdmissionAdjustmentCount,
        1,
        reason: 'the seam runs and settles the failed decode\'s charge to 0',
      );
    });

    // ---- WP1.3: the decode ledger is freed at the stage boundary ----------

    // TC-1135 (AC1)
    test('an encode that throws still releases its tail charge', () async {
      var encodeCalls = 0;
      final controller = buildController(
        decoder: (path) async => decodedFixture(),
        encoder:
            (rgba, {required width, required height, required quality}) async {
              encodeCalls++;
              throw StateError('encoder down');
            },
        decodeLaneWidth: 1,
      );
      addTearDown(controller.dispose);
      controller.updateTargetSize(32, 32);
      unawaited(
        controller.preloadImages(
          items: rawItems(['a']),
          selectedItemId: 'a',
          notifyLoaded: () {},
        ),
      );
      // The ledger also reads 0 before anything is admitted, so wait for the
      // encode to have run and every charge to have settled.
      await waitForState(
        controller.progress,
        () => encodeCalls == 1 && controller.isIdle,
        reason: 'the throwing encode to run and the pipeline to settle',
      );
      expect(
        controller.debugInflightBytes,
        0,
        reason: 'a throwing encode must still release its tail charge',
      );
    });

    // ---- WP0.2: the memory-ledger snapshot (schema agreed with phase 0) ----

  });

}

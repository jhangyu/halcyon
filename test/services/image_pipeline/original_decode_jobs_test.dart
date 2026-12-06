import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/dng_decode_contract.dart';
import 'package:halcyon_flutter/services/image_pipeline/image_source_types.dart';
import 'package:halcyon_flutter/services/image_pipeline/inflight_bytes_budget.dart';
import 'package:halcyon_flutter/services/image_pipeline/original_decode_jobs.dart';
import 'package:halcyon_flutter/services/image_pipeline/payload_reencoder.dart'
    show PayloadEncoder;
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_queue.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_source.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_states.dart';
import 'package:halcyon_flutter/services/image_pipeline/queue_router.dart';

import '../../support/fake_display_surface.dart';
import '../../support/preload_fixtures.dart';
import '../../support/rgba_fixtures.dart';

const _frameBytes = 1000;

/// One queue-1/2 rig: fake loader, fake full decoder, real [PhotoSource],
/// [PhotoStates], [PhotoQueue] and ledger. Every collaborator call is recorded.
class _Rig {
  _Rig({
    required this.path,
    this.cost = SourceCost.expensive,
    this._loaderAnswer,
    this._decoder,
    this.encoder = fakeJpegEncoder,
  }) {
    states = PhotoStates(
      fullPresent: stored.containsKey,
      thumbPresent: tiles.contains,
      displayReady: (_) => false,
    );
    jobs = OriginalDecodeJobs(
      source: PhotoSource(
        loader: (path, {required purpose, targetLongEdge}) async {
          loaderCalls++;
          return _loaderAnswer!;
        },
        dngDecoder: (path) {
          decoderCalls++;
          return _decoder!(path);
        },
        payloadEncoder:
            (rgba, {required width, required height, required quality}) {
              encoderCalls++;
              return encoder(
                rgba,
                width: width,
                height: height,
                quality: quality,
              );
            },
      ),
      states: states,
      storeFullPayload: (id, payload) {
        events.add('store');
        thumbAtStore.add(states.thumb(id));
        stored[id] = payload;
      },
      makeThumbnail: (id, full) async {
        events.add('thumb');
        thumbInputs.add(full);
        tiles.add(id);
        states.markSettled(id, thumb: true);
      },
      createSurface: () async {
        onCreateSurface?.call();
        return FakeDisplaySurface();
      },
      pathFor: (_) => path,
      orientationFor: (_) => 1,
      costFor: (_) async => cost,
      observe: (id, outcome, longEdge) => observed.add(outcome),
      isMain: (id) => mainId == id,
      longEdge: () => 2800,
      route: (id) {
        events.add('route');
        runningAtRoute.add(queue.isRunning(id));
      },
      folderGeneration: () => generation,
      onScreenOutput: (output) {
        events.add('screen');
        screens.add(output!);
      },
      currentScreenOutput: () => screens.lastOrNull,
    );
  }

  final String path;
  final SourceCost? cost;
  final NativeImageResult? _loaderAnswer;
  final Future<DecodedRgba> Function(String path)? _decoder;
  final PayloadEncoder encoder;

  late final PhotoStates states;
  late final OriginalDecodeJobs jobs;
  final ledger = InflightBytesBudget(maxBytes: 10 * _frameBytes);
  late PhotoQueue queue;

  String? mainId;
  int generation = 0;
  void Function()? onCreateSurface;
  int loaderCalls = 0;
  int decoderCalls = 0;
  int encoderCalls = 0;
  final events = <String>[];
  final stored = <String, EncodedPayload>{};
  final thumbAtStore = <PayloadAxis>[];
  final tiles = <String>{};
  final thumbInputs = <EncodedPayload>[];
  final screens = <ScreenOutput>[];
  final observed = <SourceOutcome>[];
  final runningAtRoute = <bool>[];
  final errors = <Object>[];

  /// Runs [id] through queue 1 (`main: true`) or queue 2 and waits for it.
  Future<void> run(String id, {required bool main}) async {
    final done = Completer<void>();
    queue = PhotoQueue(
      name: main ? 'q1' : 'q2',
      width: 1,
      job: main ? jobs.mainJob : jobs.otherJob,
      onJobError: (id, error, stack) => errors.add(error),
      ledger: ledger,
      estimatedBytes: _frameBytes,
      onSettled: () {
        if (!done.isCompleted) done.complete();
      },
    );
    queue.request(id, 0);
    await done.future;
    await jobs.dispose();
  }
}

DecodedRgba _frame({void Function()? onRelease}) => DecodedRgba(
  rgba: opaqueRgba(2, 2).rgba,
  width: 2,
  height: 2,
  releaseNative: onRelease,
);

void main() {
  setUp(() => FakeDisplaySurface.decodedPaths.clear());

  test('queue 2 decodes once, encodes once, stores the full-size payload, then makes the thumbnail once', () async {
    final rig = _Rig(path: '/x/a.dng', decoder: (_) async => _frame());
    await rig.run('a', main: false);

    expect(rig.decoderCalls, 1);
    expect(rig.encoderCalls, 1);
    expect(rig.loaderCalls, 0, reason: 'expensive with a known orientation');
    expect(rig.events, ['store', 'route', 'thumb']);
    expect(rig.thumbAtStore, [
      PayloadAxis.producing,
    ], reason: 'thumbnail producing before the store, so no queue-5 request');
    expect(identical(rig.thumbInputs.single, rig.stored['a']), isTrue);
    expect(rig.states.full('a'), PayloadAxis.present);
    expect(rig.states.thumb('a'), PayloadAxis.present);
    expect(rig.screens, isEmpty);
    expect(rig.ledger.inFlightBytes, 0);
  });

  test(
    'queue 1 RAW publishes the surface output before the memory decode starts',
    () async {
      late _Rig rig;
      final order = <String>[];
      rig = _Rig(
        path: '/x/a.dng',
        decoder: (_) async {
          order.add('memory decode, screens=${rig.screens.length}');
          return _frame();
        },
      )..mainId = 'a';
      await rig.run('a', main: true);

      expect(FakeDisplaySurface.decodedPaths, ['/x/a.dng']);
      expect(rig.screens.single, isA<SurfaceOutput>());
      expect(order, ['memory decode, screens=1']);
      expect(rig.decoderCalls, 1);
      expect(rig.events, ['screen', 'store', 'route', 'thumb']);
    },
  );

  test('queue 1 encoded bitstream reads the bytes once and gives the same object to the screen and to the encoder', () async {
    final bytes = Uint8List.fromList(tinyJpegBytes);
    final rig = _Rig(
      path: '/x/a.jpg',
      cost: SourceCost.cheap,
      loaderAnswer: NativeImageBytes(bytes),
    )..mainId = 'a';
    await rig.run('a', main: true);

    expect(rig.loaderCalls, 1);
    expect(rig.decoderCalls, 0);
    final screen = rig.screens.single as BytesOutput;
    expect(identical(screen.bytes, bytes), isTrue);
    expect(identical(rig.stored['a']!.bytes, bytes), isTrue);
    expect(rig.events, ['screen', 'store', 'route', 'thumb']);
  });

  test('queue 1 bitmap or still shows an image output and builds the payload with the full decoder', () async {
    final rig = _Rig(
      path: '/x/a.tif',
      cost: SourceCost.cheap,
      loaderAnswer: const NativeImageNeedsRawDecode(exifOrientation: 1),
      decoder: (_) async => _frame(),
    )..mainId = 'a';
    await rig.run('a', main: true);

    final screen = rig.screens.single as ImageOutput;
    addTearDown(screen.image.dispose);
    expect(screen.image.width, 2);
    expect(rig.loaderCalls, 1);
    expect(rig.decoderCalls, 2, reason: 'screen decode + memory decode');
    expect(FakeDisplaySurface.decodedPaths, isEmpty);
    expect(rig.stored, contains('a'));
    expect(
      rig.observed.first.observedCost,
      SourceCost.expensive,
      reason: 'the loader verdict is memoised',
    );
  });

  test(
    'queue 1 skips the memory step when the photo is no longer main',
    () async {
      final rig = _Rig(path: '/x/a.dng', decoder: (_) async => _frame())
        ..mainId = 'a';
      rig.onCreateSurface = () => rig.mainId = 'b';
      await rig.run('a', main: true);

      expect(rig.decoderCalls, 0);
      expect(
        rig.screens,
        isEmpty,
        reason: 'output of a former main is dropped',
      );
      expect(rig.stored, isEmpty);
      expect(rig.states.full('a'), PayloadAxis.none);
      expect(rig.runningAtRoute, [
        false,
      ], reason: 'routed after the ticket closed');
      expect(rig.ledger.inFlightBytes, 0);
    },
  );

  test('an unreadable file marks both axes permanent; a transient throw marks both transient', () async {
    final unreadable = _Rig(
      path: '/x/a.dng',
      decoder: (_) async => throw UnsupportedError('not a raw'),
    );
    await unreadable.run('a', main: false);
    expect(unreadable.states.full('a'), PayloadAxis.failedPermanent);
    expect(unreadable.states.thumb('a'), PayloadAxis.failedPermanent);

    final transient = _Rig(
      path: '/x/b.dng',
      decoder: (_) async => throw StateError('pool discarded'),
    );
    await transient.run('b', main: false);
    expect(transient.states.full('b'), PayloadAxis.failedTransient);
    expect(transient.states.thumb('b'), PayloadAxis.failedTransient);

    final thrown = _Rig(path: '/x/c.jpg', cost: SourceCost.cheap);
    await thrown.run('c', main: false); // loader answer null → loader throws
    expect(thrown.errors, hasLength(1));
    expect(thrown.states.full('c'), PayloadAxis.failedTransient);
    expect(thrown.states.thumb('c'), PayloadAxis.failedTransient);
    expect(thrown.ledger.inFlightBytes, 0);
  });

  test('a full-size encode failure stores nothing and marks full-size transient, a present thumbnail stays', () async {
    final rig = _Rig(
      path: '/x/a.dng',
      decoder: (_) async => _frame(),
      encoder: throwingPayloadEncoder,
    );
    rig.tiles.add('a');
    await rig.run('a', main: false);

    expect(rig.stored, isEmpty);
    expect(rig.states.full('a'), PayloadAxis.failedTransient);
    expect(rig.states.thumb('a'), PayloadAxis.present);
  });

  test('a full-size encode failure with no thumbnail marks both axes transient', () async {
    final rig = _Rig(
      path: '/x/a.dng',
      decoder: (_) async => _frame(),
      encoder: throwingPayloadEncoder,
    );
    await rig.run('a', main: false);

    expect(rig.stored, isEmpty);
    expect(rig.events, isEmpty);
    expect(rig.states.full('a'), PayloadAxis.failedTransient);
    expect(rig.states.thumb('a'), PayloadAxis.failedTransient);
  });

  test(
    'a remake uses decodePhaseExpensive and never asks the loader',
    () async {
      for (final main in [false, true]) {
        final rig = _Rig(
          path: '/x/a.dng',
          cost: SourceCost.cheap,
          loaderAnswer: NativeImageBytes(Uint8List.fromList(tinyJpegBytes)),
          decoder: (_) async => _frame(),
        )..mainId = main ? 'a' : null;
        expect(rig.states.markBrokenPayload('a'), isTrue);
        await rig.run('a', main: main);

        expect(rig.loaderCalls, 0, reason: 'main: $main');
        expect(rig.decoderCalls, 1, reason: 'main: $main');
        expect(rig.stored, contains('a'));
        expect(rig.states.remakeWithFullDecoder('a'), isFalse);
      }
    },
  );

  test(
    'a detached ticket or a new folder drops the result and releases the frame',
    () async {
      for (final detach in [true, false]) {
        final gate = Completer<DecodedRgba>();
        var released = 0;
        final rig = _Rig(path: '/x/a.dng', decoder: (_) => gate.future);
        final run = rig.run('a', main: false);
        await pumpEventQueue();
        expect(rig.decoderCalls, 1);
        if (detach) {
          rig.queue.remove('a');
        } else {
          rig.generation++;
        }
        gate.complete(_frame(onRelease: () => released++));
        await run;

        expect(rig.stored, isEmpty, reason: 'detach: $detach');
        expect(rig.encoderCalls, 0, reason: 'detach: $detach');
        expect(released, 1, reason: 'detach: $detach');
        expect(rig.ledger.inFlightBytes, 0, reason: 'detach: $detach');
        expect(rig.events, isEmpty, reason: 'detach: $detach');
      }
    },
  );

  test('a queue-1 retry for a photo whose screen output is shown skips the screen decode', () async {
    var encodes = 0;
    final rig = _Rig(
      path: '/x/a.dng',
      decoder: (_) async => _frame(),
      encoder: (rgba, {required width, required height, required quality}) {
        encodes++;
        return encodes == 1
            ? throwingPayloadEncoder(
                rgba,
                width: width,
                height: height,
                quality: quality,
              )
            : fakeJpegEncoder(
                rgba,
                width: width,
                height: height,
                quality: quality,
              );
      },
    )..mainId = 'a';
    await rig.run('a', main: true);
    expect(FakeDisplaySurface.decodedPaths, ['/x/a.dng']);
    expect(rig.states.full('a'), PayloadAxis.failedTransient);

    await rig.run('a', main: true);
    expect(FakeDisplaySurface.decodedPaths, [
      '/x/a.dng',
    ], reason: 'the surface decode count stays the same');
    expect(rig.screens, hasLength(1));
    expect(rig.decoderCalls, 2, reason: 'the memory step ran again');
    expect(rig.stored, contains('a'));
  });

  test('a photo that loses main during its queue-1 job ends with exactly one queue-2 entry', () async {
    final gate = Completer<DecodedRgba>();
    final stored = <String>{};
    late final QueueRouter router;
    late final OriginalDecodeJobs jobs;
    final states = PhotoStates(
      fullPresent: stored.contains,
      thumbPresent: (_) => false,
      displayReady: (_) => false,
    );
    PhotoQueue queue(String name, QueueJob job) => PhotoQueue(
      name: name,
      width: 1,
      job: job,
      onJobError: (id, error, stack) => fail('$name $id: $error'),
      onSettled: () => router.originalSettled(),
    );
    final q1 = queue('q1', (t) => jobs.mainJob(t));
    final q2 = queue('q2', (t) => jobs.otherJob(t));
    PhotoQueue idle(String name) => PhotoQueue(
      name: name,
      width: 1,
      job: (_) async {},
      onJobError: (id, error, stack) => fail('$name $id: $error'),
    );
    router = QueueRouter(
      states: states,
      mainOriginal: q1,
      otherOriginal: q2,
      fullDisplay: idle('q3'),
      thumbDisplay: idle('q4'),
      thumbRecovery: idle('q5'),
      dropFullPayload: stored.remove,
      fullImageReady: (_) => false,
      rowImageReady: (_) => false,
      retainFullImages: (_) {},
    );
    var decodes = 0;
    jobs = OriginalDecodeJobs(
      source: PhotoSource(
        loader: (path, {required purpose, targetLongEdge}) =>
            throw StateError('loader not expected for $path'),
        dngDecoder: (path) {
          decodes++;
          return gate.future;
        },
        payloadEncoder: fakeJpegEncoder,
      ),
      states: states,
      storeFullPayload: (id, payload) => stored.add(id),
      makeThumbnail: (id, full) async => states.markSettled(id, thumb: true),
      createSurface: () async {
        // Main moves from a to b while a's screen step is running.
        router.handle(
          const DemandChanged(
            Demand(mainId: 'b', navDistance: {'a': -1, 'b': 0}),
          ),
        );
        return FakeDisplaySurface();
      },
      pathFor: (id) => '/x/$id.dng',
      orientationFor: (_) => 1,
      costFor: (_) async => SourceCost.expensive,
      observe: (id, outcome, longEdge) {},
      isMain: (id) => router.demand.mainId == id,
      longEdge: () => 2800,
      route: (id) => router.route([id]),
      folderGeneration: () => 0,
      onScreenOutput: (_) {},
      currentScreenOutput: () => null,
    );

    router.handle(
      const DemandChanged(Demand(mainId: 'a', navDistance: {'a': 0})),
    );
    await pumpEventQueue();

    expect(q1.isRunning('a') || q1.isWaiting('a'), isFalse);
    expect(q2.isRunning('a') || q2.isWaiting('a'), isTrue);
    expect(q2.runningCount + q2.waitingCount, 1);
    expect(q1.isRunning('b'), isTrue);

    gate.complete(_frame());
    await pumpEventQueue();
    expect(decodes, 2, reason: 'one memory decode for a (queue 2), one for b');
    expect(stored, {'a', 'b'});
    await jobs.dispose();
  });
}

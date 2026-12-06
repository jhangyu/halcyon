import 'dart:ui' as ui;

import 'package:ceyx/ceyx.dart' show CeyxDisplaySurface;
import 'package:flutter/foundation.dart';

import '../../models/supported_photo_formats.dart';
import 'decoded_rgba_image_provider.dart' show decodedRgbaToImage;
import 'dng_embedded_jpeg_extractor.dart';
import 'image_source_types.dart';
import 'payload_normalizer.dart' show normalizeEncodedPayload;
import 'photo_payload.dart';
import 'photo_queue.dart';
import 'photo_source.dart';
import 'photo_states.dart';
import 'still_decode_service.dart' show isStillRoutePath;

/// A RAW the engine decodes straight from the file: not a still-route
/// container, not a bitmap format.
bool _isSurfaceFormat(String path) =>
    !isStillRoutePath(path) &&
    !SupportedPhotoFormats.isBitmapDecodePath(path) &&
    SupportedPhotoFormats.isDecodablePath(path);

/// THE ONE PREDICATE that decides which main images queue 1 shows through the
/// native GPU display surface: a RAW the engine decodes whose embedded preview
/// does not reach the viewport long edge ([SourceCost.expensive], memoised by
/// the caller). Every other format reaches the screen as encoded bytes or a
/// decoded image (INV-10).
Future<bool> viewsThroughDisplaySurface(
  String path, {
  required Future<SourceCost?> Function() measureCost,
}) async =>
    _isSurfaceFormat(path) && await measureCost() == SourceCost.expensive;

/// Allocates a display surface registered as a Flutter texture. Production
/// passes `() => CeyxDisplaySurface.create(1, 1)`; `decodeFile` resizes it to
/// the decoded extent (keeping its engine handle when the frame fits).
typedef DisplaySurfaceFactory = Future<CeyxDisplaySurface> Function();

/// What queue 1 shows for the main photo before its payload exists.
sealed class ScreenOutput {
  const ScreenOutput(this.id);
  final String id;
}

/// A RAW decoded on the GPU into the one display surface.
final class SurfaceOutput extends ScreenOutput {
  const SurfaceOutput(super.id, this.surface);
  final CeyxDisplaySurface surface;
}

/// An encoded bitstream (file bytes or embedded preview). The SAME object is
/// the input of the payload build (user ruling 2026-12-06, round 3).
final class BytesOutput extends ScreenOutput {
  const BytesOutput(super.id, this.bytes);
  final Uint8List bytes;
}

/// A bitmap or still decoded by the full decoder. The receiver owns the
/// handle and disposes it.
final class ImageOutput extends ScreenOutput {
  const ImageOutput(super.id, this.image);
  final ui.Image image;
}

/// The job bodies of queue 1 (main image without payload) and queue 2 (other
/// photo without payload). Each job decodes the original into memory and
/// encodes the full-size payload on its own ticket, then makes the thumbnail;
/// queue 1 first shows the photo on screen.
class OriginalDecodeJobs {
  OriginalDecodeJobs({
    required this._source,
    required this._states,
    required this._storeFullPayload,
    required this._makeThumbnail,
    required this._createSurface,
    required this._pathFor,
    required this._orientationFor,
    required this._costFor,
    required this._observe,
    required this._isMain,
    required this._longEdge,
    required this._route,
    required this._folderGeneration,
    required this._onScreenOutput,
    required this._currentScreenOutput,
  });

  final PhotoSource _source;
  final PhotoStates _states;
  final void Function(String id, EncodedPayload payload) _storeFullPayload;
  final Future<void> Function(String id, EncodedPayload full) _makeThumbnail;
  final DisplaySurfaceFactory _createSurface;
  final String? Function(String id) _pathFor;
  final int? Function(String id) _orientationFor;
  final Future<SourceCost?> Function(String id) _costFor;
  final void Function(String id, SourceOutcome outcome, int longEdge) _observe;
  final bool Function(String id) _isMain;
  final int Function() _longEdge;
  final void Function(String id) _route;
  final int Function() _folderGeneration;
  final void Function(ScreenOutput? output) _onScreenOutput;

  /// The screen output shown now. Step A is skipped when it already belongs
  /// to the job's photo (a retry after a failed memory step, plan §3.1).
  final ScreenOutput? Function() _currentScreenOutput;

  /// The one display surface, created on first use and reused for every main
  /// image: the engine does not give all of a surface's GPU image back on
  /// unregister. Queue 1 has width 1, so one job touches it at a time.
  CeyxDisplaySurface? _surface;

  /// Queue 1: screen step, then (while still main) the memory step.
  Future<void> mainJob(QueueTicket ticket) => _run(ticket, main: true);

  /// Queue 2: the memory step only.
  Future<void> otherJob(QueueTicket ticket) => _run(ticket, main: false);

  /// Disposes the display surface (app shutdown).
  Future<void> dispose() async {
    final surface = _surface;
    _surface = null;
    await surface?.dispose();
  }

  Future<void> _run(QueueTicket ticket, {required bool main}) async {
    final id = ticket.id;
    final generation = _folderGeneration();
    final path = _pathFor(id);
    if (path == null) return;
    final longEdge = _longEdge();
    bool stale() => ticket.detached || generation != _folderGeneration();
    _states.markProducing(id, full: true);
    try {
      final job = _Job(ticket, path, longEdge, stale);
      final outcome = main ? await _mainSteps(job) : await _memoryStep(job);
      if (outcome == null || stale()) return;
      await _land(job, outcome);
    } catch (_) {
      // A loader, probe or encoder threw: the file may be fine. Recorded as
      // transient (retried on the next trigger event), then reported by the
      // queue's onJobError.
      if (!stale()) {
        _states.markTransient(
          id,
          full: true,
          thumb: _states.thumb(id) != PayloadAxis.present,
        );
      }
      rethrow;
    }
  }

  /// Queue 1. Returns null when the result was dropped or the memory step was
  /// skipped because the photo is no longer main.
  Future<SourceOutcome?> _mainSteps(_Job job) async {
    final id = job.id;
    final remake = _states.remakeWithFullDecoder(id);
    final cost = await _costFor(id);
    Uint8List? bytes;
    int? rawOrientation;
    if (remake ||
        await viewsThroughDisplaySurface(
          job.path,
          measureCost: () async => cost,
        )) {
      await _screenFromDecoder(job, await _orientation(job));
    } else {
      final loaded = await _source.loader(
        job.path,
        purpose: ImageRequestPurpose.preview,
        targetLongEdge: job.longEdge,
      );
      switch (loaded) {
        case NativeImageBytes(bytes: final read):
          bytes = read;
        case NativeImageNeedsRawDecode(:final exifOrientation):
          rawOrientation = exifOrientation;
          // The same record `decodePhase(allowExpensive: false)` returns for
          // this answer: the cost and orientation memos learn it here.
          _observe(id, (
            payload: null,
            observedCost: SourceCost.expensive,
            deferred: true,
            exifOrientation: exifOrientation,
            fullRes: null,
            failureCode: null,
          ), job.longEdge);
          await _screenFromDecoder(job, exifOrientation);
        case NativeImageFailure():
          bytes = await PhotoSource.fallbackAfterNativeFailure(job.path);
          if (bytes == null) {
            if (!job.stale()) _states.markUnreadable(id);
            return null;
          }
      }
      if (bytes != null && _showsScreen(job)) {
        _onScreenOutput(BytesOutput(id, bytes));
      }
    }
    if (job.stale()) return null;
    if (!_isMain(id)) {
      // Plan §2.4: the memory step is not started for a photo that is no
      // longer main. The ticket is closed first so the route below sees no
      // running entry and may queue the photo in queue 2.
      _states.markSettled(id, full: true);
      job.ticket.close();
      _route(id);
      return null;
    }
    if (bytes != null) {
      return (
        payload: await normalizeEncodedPayload(
          encoded: bytes,
          encoder: _source.payloadEncoder,
        ),
        observedCost: SourceCost.cheap,
        deferred: false,
        exifOrientation: null,
        fullRes: null,
        failureCode: null,
      );
    }
    return _memoryStep(job, cost: cost, rawOrientation: rawOrientation);
  }

  /// The only orientation fallback: memo, else a bounded file read, else the
  /// EXIF default.
  Future<int> _orientation(_Job job) async =>
      _orientationFor(job.id) ??
      await DngEmbeddedJpegExtractor.readOrientation(job.path) ??
      kDefaultExifOrientation;

  /// Step A runs only for the main photo, and not again when its screen
  /// output is already shown.
  bool _showsScreen(_Job job) =>
      _isMain(job.id) && !job.stale() && _currentScreenOutput()?.id != job.id;

  /// Queue 1 step A for a photo that has no bitstream to show: the GPU
  /// surface for a RAW, else the full decoder into a `ui.Image`. A failure
  /// keeps the interim display (thumbnail / spinner) and the memory step
  /// still runs (plan §3.1).
  Future<void> _screenFromDecoder(_Job job, int exifOrientation) async {
    final id = job.id;
    if (!_showsScreen(job)) return;
    try {
      if (_isSurfaceFormat(job.path)) {
        final surface = _surface ??= await _createSurface();
        await surface.decodeFile(job.path, exifOrientation: exifOrientation);
        if (_isMain(id) && !job.stale()) {
          _onScreenOutput(SurfaceOutput(id, surface));
        }
        return;
      }
      final orienting = _source.orientingDngDecoder;
      final plain = _source.dngDecoder;
      if (orienting == null && plain == null) return;
      final decoded = orienting != null
          ? await orienting(job.path, exifOrientation: exifOrientation)
          : await plain!(job.path);
      final image = await decodedRgbaToImage(
        decoded,
        exifOrientation: exifOrientation,
        gate: _source.compositeGate,
      );
      if (_isMain(id) && !job.stale()) {
        _onScreenOutput(ImageOutput(id, image));
      } else {
        image.dispose();
      }
    } catch (error) {
      debugPrint('halcyon.screen.decode.failed|path=${job.path}|$error');
    }
  }

  /// Decode into memory and encode the full-size payload, on the job's ticket.
  /// A remake skips the loader and uses the full decoder (ruling round 3).
  Future<SourceOutcome?> _memoryStep(
    _Job job, {
    SourceCost? cost,
    int? rawOrientation,
  }) async {
    final id = job.id;
    final knownCost = cost ?? await _costFor(id);
    final expensive =
        _states.remakeWithFullDecoder(id) ||
        rawOrientation != null ||
        (knownCost == SourceCost.expensive && _orientationFor(id) != null);
    final decode = expensive
        ? await _source.decodePhaseExpensive(
            job.path,
            longEdge: job.longEdge,
            exifOrientation: rawOrientation ?? await _orientation(job),
          )
        : await _source.decodePhase(job.path, longEdge: job.longEdge);
    job.ticket.adjust(
      decode.fullRes?.rgba.lengthInBytes ??
          decode.pendingPlanarEncode?.frame.rgba.lengthInBytes ??
          0,
    );
    var encoded = false;
    try {
      if (job.stale()) return null;
      final outcome = await _source.encodePhase(decode);
      encoded = true;
      // The frame's last reader was the encoder: nothing displays it.
      outcome.fullRes?.image?.dispose();
      (outcome.fullRes ?? decode.fullRes)?.releaseNative?.call();
      job.ticket.adjust(0);
      return outcome;
    } finally {
      if (!encoded) {
        releasePendingPlanarEncode(decode);
        decode.fullRes?.image?.dispose();
        decode.fullRes?.releaseNative?.call();
      }
    }
  }

  Future<void> _land(_Job job, SourceOutcome outcome) async {
    final id = job.id;
    _observe(id, outcome, job.longEdge);
    final payload = outcome.payload;
    if (payload is EncodedPayload) {
      final makeThumb = _states.thumb(id) != PayloadAxis.present;
      // Producing BEFORE the store, so the route below never sees F present
      // with T missing and asks queue 5 for the tile this job is about to make.
      if (makeThumb) _states.markProducing(id, thumb: true);
      _storeFullPayload(id, payload);
      _states.markSettled(id, full: true);
      _route(id);
      if (makeThumb) await _makeThumbnail(id, payload);
      return;
    }
    if (payload != null) {
      // The full-size encode produced no JPEG: nothing is stored and the
      // thumbnail axis is untouched (no payload to derive it from).
      _states.markTransient(id, full: true);
      return;
    }
    if (outcome.failureCode == kTransientDecodeFailureCode) {
      _states.markTransient(
        id,
        full: true,
        thumb: _states.thumb(id) != PayloadAxis.present,
      );
      return;
    }
    _states.markUnreadable(id);
  }
}

class _Job {
  _Job(this.ticket, this.path, this.longEdge, this.stale);
  final QueueTicket ticket;
  final String path;
  final int longEdge;
  final bool Function() stale;
  String get id => ticket.id;
}

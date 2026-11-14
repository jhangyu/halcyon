import 'dart:io';
import 'dart:isolate';

import 'package:exif/exif.dart' as pkg;
import 'package:flutter/foundation.dart';

import '../../models/rename_rule.dart';

/// Injection seam for reading EXIF for a batch of paths, mirroring the
/// `DngFullDecoder` typedef pattern so `AppState` can be tested without a
/// platform channel. Returned list is index-aligned with the input; an entry
/// is null when nothing could be read.
typedef ExifBatchReader =
    Future<List<ExifMetadata?>> Function(
      List<String> paths, {
      void Function(int done, int total)? onProgress,
      bool Function()? isCancelled,
    });

/// Paths per chunk: one `Isolate.run` parses one chunk sequentially, so the
/// spawn cost is paid once per 32 files and progress stays smooth.
const int kExifChunkSize = 32;

/// Upper bound on concurrent EXIF worker isolates (the lower bound is 2).
const int kExifReadWorkerCap = 8;
const int _kExifReadWorkerFloor = 2;

class ExifMetadataService {
  /// Reads metadata for [paths], order preserved (index-aligned result).
  ///
  /// Workers pull chunk indices (same pattern as `PhotoExportService`); each
  /// chunk is one isolate that parses its files sequentially. A file that
  /// cannot be parsed yields null for that file only; an isolate that itself
  /// fails propagates. Workers stop taking chunks once [isCancelled] returns
  /// true, leaving the untaken entries null (no exception on cancel).
  static Future<List<ExifMetadata?>> readBatch(
    List<String> paths, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final results = List<ExifMetadata?>.filled(paths.length, null);
    final chunkCount = (paths.length / kExifChunkSize).ceil();
    var nextChunk = 0;
    var done = 0;

    Future<void> worker() async {
      while (isCancelled?.call() != true && nextChunk < chunkCount) {
        final start = (nextChunk++) * kExifChunkSize;
        final end = (start + kExifChunkSize).clamp(0, paths.length);
        final chunk = paths.sublist(start, end);
        final parsed = await _runChunk(chunk);
        results.setRange(start, end, parsed);
        done += chunk.length;
        onProgress?.call(done, paths.length);
      }
    }

    final workers = Platform.numberOfProcessors.clamp(
      _kExifReadWorkerFloor,
      kExifReadWorkerCap,
    );
    await Future.wait(List.generate(workers, (_) => worker()));
    return results;
  }

  /// Static so the isolate closure captures only [chunk]: a closure created
  /// inside the worker would drag the caller's callbacks (and their Timers)
  /// into the isolate message, which is unsendable.
  static Future<List<ExifMetadata?>> _runChunk(List<String> chunk) =>
      Isolate.run(() => _parseChunk(chunk));

  /// Runs inside an isolate: parsing a RAW header reads and scans megabytes.
  static Future<List<ExifMetadata?>> _parseChunk(List<String> chunk) async {
    final out = <ExifMetadata?>[];
    for (final path in chunk) {
      try {
        out.add(await _parseWithPackage(path));
      } catch (e) {
        // A bad file maps to null (rename falls back to file mtime).
        assert(() {
          if (File(path).existsSync()) {
            debugPrint('EXIF package read failed for $path: $e');
          }
          return true;
        }());
        out.add(null);
      }
    }
    return out;
  }

  static Future<ExifMetadata?> _parseWithPackage(String path) async {
    final tags = await pkg.readExifFromFile(File(path), details: false);
    if (tags.isEmpty) return null;
    String? tag(String key) => tags[key]?.printable.trim();
    return ExifMetadata(
      captureDate: _parseDate(tag('EXIF DateTimeOriginal')),
      camera: _blankToNull(tag('Image Model')),
      lens: _blankToNull(tag('EXIF LensModel')),
      make: _blankToNull(tag('Image Make')),
      artist: _blankToNull(tag('Image Artist')),
      shutter: _blankToNull(tag('EXIF ExposureTime')),
      aperture: _ratio(tag('EXIF FNumber')),
      focalLength: _ratio(tag('EXIF FocalLength')),
      gpsImgDirection: _ratio(tag('GPS GPSImgDirection')),
      iso: int.tryParse(tag('EXIF ISOSpeedRatings') ?? ''),
    );
  }

  /// EXIF dates are `yyyy:MM:dd HH:mm:ss`, which `DateTime.parse` rejects.
  static DateTime? _parseDate(Object? value) {
    if (value is! String) return null;
    final match = RegExp(
      r'^(\d{4})\D(\d{2})\D(\d{2})\D(\d{2})\D(\d{2})\D(\d{2})',
    ).firstMatch(value.trim());
    if (match == null) return null;
    return DateTime(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
      int.parse(match.group(6)!),
    );
  }

  static String? _blankToNull(String? value) =>
      value == null || value.isEmpty ? null : value;

  /// The package prints rationals as `28/10`; a plain number passes through.
  static double? _ratio(String? value) {
    if (value == null || value.isEmpty) return null;
    final parts = value.split('/');
    if (parts.length == 2) {
      final n = double.tryParse(parts[0]);
      final d = double.tryParse(parts[1]);
      if (n != null && d != null && d != 0) return n / d;
      return null;
    }
    return double.tryParse(value);
  }
}

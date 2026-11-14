import 'dart:io';

import 'package:path/path.dart' as p;

import '../../models/photo_item.dart';
import '../platform/file_retry.dart';
import '../platform/trash_service.dart';

typedef TrashFile = Future<void> Function(File file);
typedef MoveFile = Future<void> Function(File file, String newPath);

/// `/dir/IMG_0001.JPG` -> `/dir/._IMG_0001.JPG`.
///
/// The ONE place the AppleDouble sidecar prefix is built. It used to be
/// inlined at six call sites across this file and `rename_service.dart`.
String sidecarPathFor(String filePath) =>
    p.join(p.dirname(filePath), '._${p.basename(filePath)}');

/// Moves the `._` sidecar of a photo that has ALREADY moved from [photoFrom]
/// to [photoTo], via [move]. Returns true if it moved a file, false if no
/// sidecar was left at the old name. The ONE sidecar-move rule, shared by
/// rename and recycle.
///
/// Call it only after the photo move landed. On a macOS volume without
/// native extended attributes (exFAT, FAT, SMB) the kernel moves `._X` along
/// with `X`, so a sidecar listed beforehand is gone by now. Moving it again
/// failed with errno 2 and booked the photo as failed -- the "the displayed
/// photo always fails to rename" report. A sidecar that is gone for any
/// other reason (deleted after the listing) also needs nothing: it holds
/// Finder metadata, never photo data. One code path on every platform: the
/// decision is what the disk shows now, not which OS this is.
Future<bool> moveSidecarAfterPhoto(
  String photoFrom,
  String photoTo,
  Future<void> Function(String from, String to) move,
) async {
  final from = sidecarPathFor(photoFrom);
  if (!await File(from).exists()) return false;
  await move(from, sidecarPathFor(photoTo));
  return true;
}

/// Result of a recycle batch. [failures] entries are
/// `"<filename>: <error message>"` and MUST be surfaced to the user — a
/// silently failed delete looks identical to a broken app.
class RecycleOutcome {
  const RecycleOutcome({required this.movedCount, required this.failures});

  final int movedCount;
  final List<String> failures;
}

/// Result of a copy/move/delete batch. Mirrors [RecycleOutcome]: a batch NEVER
/// aborts on the first error, and [failures] entries are
/// `"<filename>: <error message>"` and MUST be surfaced to the user.
class BatchFileOutcome {
  const BatchFileOutcome({
    required this.processedCount,
    required this.failures,
    this.bridgeUnavailable = false,
  });

  final int processedCount;
  final List<String> failures;

  /// True when the batch was aborted early because the system-trash bridge
  /// is absent on this machine; the caller should recycle the remainder.
  final bool bridgeUnavailable;
}

/// Outcome of a batch delete, returned to the view layer so feedback lives
/// in the widgets rather than the provider. Failures are never swallowed.
class BatchDeleteResult {
  const BatchDeleteResult({
    required this.recycled,
    required this.movedCount,
    required this.failures,
    this.trashDirPath,
    this.mixedDestination = false,
  });

  final bool recycled;
  final int movedCount;
  final List<String> failures;
  final String? trashDirPath;

  /// True when the batch began deleting through the system trash and only
  /// finished in `.trash/` because the bridge went away mid-batch. Callers
  /// must not report "moved to system trash" when this is true.
  final bool mixedDestination;
}

class PhotoFileActions {
  PhotoFileActions({TrashFile? trashFile, MoveFile? moveFile})
    : _trashFile = trashFile ?? TrashService.trashFile,
      _moveFile = moveFile ?? _renameFile;

  final TrashFile _trashFile;
  final MoveFile _moveFile;

  static Future<void> _renameFile(File file, String newPath) async {
    await retryOnSharingViolation(() => file.rename(newPath));
  }

  Future<BatchFileOutcome> processStarred(
    List<PhotoItem> items,
    Directory destination, {
    required bool move,
    required bool overwriteExisting,
  }) async {
    if (!await destination.exists()) {
      return const BatchFileOutcome(processedCount: 0, failures: []);
    }

    var processed = 0;
    final failures = <String>[];

    for (final item in items) {
      if (item.status != PhotoStatus.starred) continue;
      for (final file in item.files) {
        final newPath = p.join(destination.path, p.basename(file.path));
        final destSidecarPath = sidecarPathFor(newPath);
        final srcSidecarPath = sidecarPathFor(file.path);
        try {
          if (!overwriteExisting && await File(newPath).exists()) continue;
          if (move) {
            await _moveFile(file, newPath);
            await _deleteIfExists(destSidecarPath);
            await _deleteIfExists(srcSidecarPath);
          } else {
            await retryOnSharingViolation(() => file.copy(newPath));
            await _deleteIfExists(destSidecarPath);
          }
          processed++;
        } catch (e) {
          failures.add('${p.basename(file.path)}: $e');
        }
      }
    }

    return BatchFileOutcome(processedCount: processed, failures: failures);
  }

  Future<BatchFileOutcome> deleteTrashed(List<PhotoItem> items) async {
    var processed = 0;
    final failures = <String>[];

    for (final item in items) {
      if (item.status != PhotoStatus.trashed) continue;
      for (final file in item.files) {
        try {
          await _trashFile(file);
          processed++;
        } on TrashException catch (e) {
          // A missing bridge is a fact about the machine, not about this
          // file: stop rather than emit one identical failure string per
          // photo, and let the caller finish the batch via recycleTrashed().
          if (e.bridgeUnavailable) {
            return BatchFileOutcome(
              processedCount: processed,
              failures: failures,
              bridgeUnavailable: true,
            );
          }
          failures.add('${p.basename(file.path)}: $e');
        } catch (e) {
          failures.add('${p.basename(file.path)}: $e');
        }
        final sidecarPath = sidecarPathFor(file.path);
        try {
          await _trashIfExists(sidecarPath);
        } catch (e) {
          failures.add('${p.basename(sidecarPath)}: $e');
        }
      }
    }

    return BatchFileOutcome(processedCount: processed, failures: failures);
  }

  /// Moves every file of each trashed item — plus its `._` AppleDouble
  /// sidecar — into `<dir>/.trash/`. Same-volume rename, so this is instant
  /// and works on cards where the system trash API is unavailable.
  ///
  /// Each item's photos move first; sidecars follow through
  /// [moveSidecarAfterPhoto] and keep their photo's (possibly suffixed)
  /// destination name.
  Future<RecycleOutcome> recycleTrashed(
    List<PhotoItem> items,
    Directory dir,
  ) async {
    final trashDir = Directory(p.join(dir.path, '.trash'));
    if (!await trashDir.exists()) {
      await trashDir.create(recursive: true);
    }

    var movedCount = 0;
    final failures = <String>[];

    for (final item in items) {
      if (item.status != PhotoStatus.trashed) continue;

      final landed = <({String from, String to})>[];
      for (final file in item.files) {
        // Already gone (e.g. sent to the system trash before the bridge
        // vanished mid-batch): nothing to move and nothing failed.
        if (!await file.exists()) continue;
        try {
          final to = await _availablePath(
            trashDir.path,
            p.basename(file.path),
          );
          await _moveFile(file, to);
          movedCount++;
          landed.add((from: file.path, to: to));
        } catch (e) {
          failures.add('${p.basename(file.path)}: $e');
        }
      }
      for (final move in landed) {
        try {
          if (await moveSidecarAfterPhoto(
            move.from,
            move.to,
            (from, to) => _moveFile(File(from), to),
          )) {
            movedCount++;
          }
        } catch (e) {
          failures.add('${p.basename(sidecarPathFor(move.from))}: $e');
        }
      }
    }

    return RecycleOutcome(movedCount: movedCount, failures: failures);
  }

  /// The full batch-delete policy, moved verbatim from `AppState.deleteTrashed`:
  /// intent x dir-null x bridge-unavailable x recycle-fallback, including the
  /// S2.4 mixed-destination honesty flag.
  ///
  /// Returns the result plus whether this batch PROVED the system-trash bridge
  /// absent. The caller owns the process-lifetime latch; this service only
  /// reports the fact. `bridgeUnavailable` is true on the dir-null arm too,
  /// exactly as the latch used to be set before the `dir != null` check.
  Future<({BatchDeleteResult result, bool bridgeUnavailable})> deleteBatch(
    List<PhotoItem> items,
    Directory? dir, {
    required bool recycleMode,
  }) async {
    // The branch actually taken depends on both the intent flag AND
    // `dir != null`; feedback (recycled field) must reflect that actual
    // branch, not just the intent flag, or it can claim recycling happened
    // when the fallback direct-delete branch ran instead.
    final tookRecycleBranch = recycleMode && dir != null;

    var movedCount = 0;
    final failures = <String>[];
    String? trashDirPath;
    var recycledResult = tookRecycleBranch;
    var mixed = false;
    var bridgeUnavailable = false;

    try {
      if (tookRecycleBranch) {
        trashDirPath = p.join(dir.path, '.trash');
        final outcome = await recycleTrashed(items, dir);
        movedCount = outcome.movedCount;
        failures.addAll(outcome.failures);
      } else {
        final outcome = await deleteTrashed(items);
        failures.addAll(outcome.failures);
        if (outcome.bridgeUnavailable) {
          bridgeUnavailable = true;
          if (dir != null) {
            // Finish the batch where it CAN land. Files already in the
            // system trash stay there; both destinations are recoverable,
            // but the result must not claim a single destination (S2.4).
            trashDirPath = p.join(dir.path, '.trash');
            final fallback = await recycleTrashed(items, dir);
            movedCount = fallback.movedCount;
            failures.addAll(fallback.failures);
            recycledResult = true;
            mixed = outcome.processedCount > 0;
          } else {
            // No folder in view: nowhere to recycle to. Report as before.
            failures.add('Trash service is unavailable');
          }
        }
      }
    } catch (e) {
      // Previously this only debugPrint()ed, so a card where the system trash
      // is unavailable looked like a broken app. Report it instead.
      failures.add('$e');
    }

    return (
      result: BatchDeleteResult(
        recycled: recycledResult,
        movedCount: movedCount,
        failures: failures,
        trashDirPath: trashDirPath,
        mixedDestination: mixed,
      ),
      bridgeUnavailable: bridgeUnavailable,
    );
  }

  /// `IMG_0001.jpg` -> `IMG_0001-1.jpg` -> `IMG_0001-2.jpg` when taken.
  /// Never overwrites an earlier recycle batch.
  Future<String> _availablePath(String trashDirPath, String fileName) async {
    var candidate = p.join(trashDirPath, fileName);
    if (!await File(candidate).exists()) return candidate;

    final stem = p.basenameWithoutExtension(fileName);
    final ext = p.extension(fileName);
    var counter = 1;
    do {
      candidate = p.join(trashDirPath, '$stem-$counter$ext');
      counter++;
    } while (await File(candidate).exists());
    return candidate;
  }

  Future<void> _trashIfExists(String path) async {
    final file = File(path);
    if (await file.exists()) {
      await _trashFile(file);
    }
  }

  Future<void> _deleteIfExists(String path) async {
    final file = File(path);
    if (await file.exists()) {
      await retryOnSharingViolation(() => file.delete());
    }
  }
}

import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import '../../models/photo_item.dart';
import '../library/photo_status_store.dart';
import '../../models/rename_rule.dart';
import 'rename_progress.dart';
import 'rename_service.dart';
import '../../models/status_message.dart';

/// Reads a file's metadata. Injectable so tests can count stat calls.
typedef FileStatProbe = Future<FileStat> Function(File file);

Future<FileStat> _statFile(File file) => file.stat();

/// Result error when rename or undo is asked for with no folder open.
const String kNoFolderOpenError = '沒有開啟的資料夾';

/// Status line and result error when undo finds no rename journal.
const String kNoUndoJournalMessage = '沒有可還原的重新命名紀錄';

/// Status line shown when a batch is cancelled before any file moved.
const String kRenameCancelledMessage = '已取消重新命名';

/// Owns the rename domain that used to live directly on `AppState`: renaming
/// a folder's files from EXIF-derived names, the undo journal, and the
/// remembered rule. It reads the app's live item list/selection/directory
/// through supplier callbacks (never copies) because [renameByExif] triggers
/// a mid-flight [reloadFolder] that replaces the whole item list, and
/// [undoRename] must run against post-reload state. See the architecture
/// decision entry for this extraction.
class RenameCoordinator {
  RenameCoordinator({
    required this._statusStore,
    required this._itemsOf,
    required this._dirOf,
    required this._selectedIdOf,
    required this._readMetadata,
    required this._showStatus,
    required this._reloadFolder,
    required this._notify,
    required this._pauseFileReads,
    required this._resumeFileReads,
    required this._remapIds,
    @visibleForTesting FileStatProbe statFile = _statFile,
  }) : _stat = statFile;

  final PhotoStatusStore _statusStore;
  final List<PhotoItem> Function() _itemsOf;
  final Directory? Function() _dirOf;
  final String? Function() _selectedIdOf;
  final Future<Map<String, ExifMetadata?>> Function(
    List<PhotoItem> items, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  })
  _readMetadata;
  final void Function(StatusMessage message) _showStatus;
  final Future<void> Function(Directory dir, {String? targetSelectionId})
  _reloadFolder;
  final VoidCallback _notify;

  /// Stops and drains every read Halcyon itself holds on the folder's photos
  /// (preload decodes, the caption EXIF read) and blocks navigation, so none
  /// of our own handles is open while files move. On Windows an open read
  /// makes the rename fail with a sharing violation.
  final Future<void> Function() _pauseFileReads;

  /// Undoes [_pauseFileReads]. Called in `finally`, after the same-folder
  /// reload, so every exit path resumes and reads start on the new list.
  final VoidCallback _resumeFileReads;

  /// Moves each photo's payload, thumbnail and state from its old id to its
  /// new id in the image pipeline, so the same-folder reload keeps them and
  /// never shows old content under a reused name (A<->B swap). Called with
  /// landed renames only, before the reload; no decode.
  final void Function(Map<String, String> oldToNew) _remapIds;

  final FileStatProbe _stat;

  bool _isRenaming = false;
  bool _renameCancelled = false;

  bool get isRenaming => _isRenaming;

  /// Latest progress of the running (or last finished) rename/undo batch.
  /// Null until the first batch starts; `completed` is never reset to null.
  final ValueNotifier<RenameProgress?> _progress = ValueNotifier(null);
  ValueListenable<RenameProgress?> get progress => _progress;

  void cancelRename() {
    _renameCancelled = true;
  }

  Future<String?> loadSavedRenameRule() async {
    final dir = _dirOf();
    if (dir == null) return null;
    return _statusStore.loadRenameRule(dir);
  }

  /// Renames every photo in the current folder from [rule]. [isCustom] is
  /// true when the rule came from the editor rather than a built-in preset;
  /// only custom rules are remembered for the folder.
  Future<void> renameByExif(RenameRule rule, {required bool isCustom}) async {
    final dir = _dirOf();
    final items = _itemsOf();
    // A batch already running owns the notifier; this call must not
    // overwrite its progress.
    if (_isRenaming) return;
    if (dir == null) {
      _complete(const RenameResult(error: kNoFolderOpenError));
      return;
    }
    if (items.isEmpty) {
      _complete(const RenameResult(nothingToRename: true));
      return;
    }

    _isRenaming = true;
    _renameCancelled = false;
    _notify();

    // Built up as the batch goes; `finally` publishes it as `completed`.
    var result = const RenameResult();
    RenameOutcome? outcome;
    try {
      final readable = items.where((i) => i.bestFileToLoad != null).length;
      _progress.value = RenameProgress(
        phase: RenamePhase.readingMetadata,
        total: readable,
        cancellable: true,
      );
      final metadata = await _readMetadata(
        items,
        onProgress: (done, total) {
          _progress.value = RenameProgress(
            phase: RenamePhase.readingMetadata,
            done: done,
            total: total,
            cancellable: true,
          );
          _showStatus(StatusMessage('讀取 EXIF *$done/$total*…'));
        },
        isCancelled: () => _renameCancelled,
      );
      if (_renameCancelled) {
        result = const RenameResult(cancelled: true);
        _showStatus(const StatusMessage(kRenameCancelledMessage));
        return;
      }

      _progress.value = const RenameProgress(
        phase: RenamePhase.planning,
        cancellable: true,
      );
      final existingNames = <String>{};
      await for (final entity in dir.list()) {
        existingNames.add(p.basename(entity.path));
      }
      // A capture date wins over the file time in `render`, so only photos
      // without one need a stat.
      final needStat = [
        for (final item in items)
          if (metadata[item.id]?.captureDate == null &&
              item.bestFileToLoad != null)
            item,
      ];
      final stats = await Future.wait([
        for (final item in needStat) _stat(item.bestFileToLoad!),
      ]);
      final fileModified = <String, DateTime>{
        for (var i = 0; i < needStat.length; i++)
          needStat[i].id: stats[i].modified,
      };

      final plans = planRenames(
        items: items,
        metadata: metadata,
        fileModified: fileModified,
        rule: rule,
        existingNames: existingNames,
      );

      if (_renameCancelled) {
        result = const RenameResult(cancelled: true);
        _showStatus(const StatusMessage(kRenameCancelledMessage));
        return;
      }
      if (plans.isEmpty) {
        result = const RenameResult(nothingToRename: true);
        _showStatus(const StatusMessage('沒有檔案需要重新命名'));
        return;
      }

      // Only now: the read and planning phases above leave browsing live.
      await _pauseFileReads();
      _progress.value = RenameProgress(
        phase: RenamePhase.renaming,
        total: plans.length,
        cancellable: true,
      );
      var failedSoFar = 0;
      final applied = await applyRenames(
        plans,
        dir,
        onFailure: (_) => failedSoFar++,
        onProgress: (done, total) {
          final plan = plans[done - 1];
          _progress.value = RenameProgress(
            phase: RenamePhase.renaming,
            done: done,
            total: total,
            currentName: p.basename(plan.moves.first.from),
            newName: plan.newId,
            failedSoFar: failedSoFar,
            cancellable: true,
          );
          _showStatus(
            StatusMessage(
              '重新命名 *$done/$total*…',
              actionLabel: '取消',
              onAction: cancelRename,
            ),
          );
        },
        isCancelled: () => _renameCancelled,
      );
      outcome = applied;
      _progress.value = const RenameProgress(phase: RenamePhase.finishing);

      // The status file is keyed by item id (the basename), so without this
      // every star, trash mark and the last-viewed pointer would be orphaned.
      //
      // Driven by the OUTCOME, never by `plans`: a cancelled batch, or one
      // where some renames threw, leaves those files under their original
      // names, and remapping their marks to a name that does not exist
      // orphans them -- after which the next scan's stale-key cleanup deletes
      // them. Half-applied plans exist under BOTH names, so they keep both
      // keys rather than betting on either (F1).
      await _statusStore.remapKeys(
        dir,
        {...applied.idMap, ...applied.partialIdMap},
        keepOriginal: applied.partialIdMap.keys.toSet(),
      );
      await _statusStore.saveRenameRule(dir, isCustom ? rule.template : null);
      // Only fully landed plans: a half-applied plan still has files under
      // the old id, so its pipeline content stays there.
      _remapIds(applied.idMap);

      // A partial plan landed at least one file under the new id, so the
      // reload finds it there; the old id may be gone.
      final selectedId = _selectedIdOf();
      // Reloaded while reads are still paused: resuming first would replay
      // the preload on the pre-rename list and decode the old names again.
      // `finally` resumes once, on the reloaded list.
      await _reloadFolder(
        dir,
        targetSelectionId:
            applied.idMap[selectedId] ??
            applied.partialIdMap[selectedId] ??
            selectedId,
      );

      result = _resultOf(applied);
      var message = '已重新命名 *${applied.renamedCount}* 個項目';
      if (applied.cancelled) message += '（已取消）';
      message += _failureSuffix(applied.failures, 'Rename failure');
      _showStatus(
        StatusMessage(
          message,
          actionLabel: '還原',
          onAction: undoRename,
          isFailure: applied.failures.isNotEmpty,
        ),
      );
    } catch (e) {
      // Files that already moved stay counted: the error does not undo them.
      result = _resultOf(outcome, error: '$e');
      _showStatus(StatusMessage('重新命名失敗：$e', isFailure: true));
    } finally {
      _resumeFileReads();
      _isRenaming = false;
      _complete(result);
      _notify();
    }
  }

  void _complete(RenameResult result) {
    _progress.value = RenameProgress(
      phase: RenamePhase.completed,
      result: result,
    );
  }

  /// [outcome] is null when the batch failed before any file moved.
  RenameResult _resultOf(RenameOutcome? outcome, {String? error}) =>
      RenameResult(
        renamedCount: outcome?.renamedCount ?? 0,
        failures: outcome?.failures ?? const [],
        cancelled: outcome?.cancelled ?? false,
        error: error,
      );

  /// Replays the folder's rename journal backwards. No-op when there is none.
  Future<void> undoRename() async {
    final dir = _dirOf();
    if (_isRenaming) return;
    if (dir == null) {
      _complete(const RenameResult(error: kNoFolderOpenError));
      return;
    }

    // Set before the first await, so a second undo or a rename started
    // meanwhile is refused instead of interleaving with this one.
    _isRenaming = true;
    _notify();
    RenameOutcome? outcome;
    String? error;
    try {
      final logExists = await File(p.join(dir.path, kRenameLogName)).exists();
      if (!logExists) {
        _showStatus(const StatusMessage(kNoUndoJournalMessage));
        error = kNoUndoJournalMessage;
        return;
      }
      _progress.value = const RenameProgress(phase: RenamePhase.renaming);
      outcome = await _undoRename(dir);
    } catch (e) {
      error = '$e';
      _showStatus(StatusMessage('還原失敗：$e', isFailure: true));
    } finally {
      _resumeFileReads();
      _isRenaming = false;
      _complete(_resultOf(outcome, error: error));
      _notify();
    }
  }

  Future<RenameOutcome> _undoRename(Directory dir) async {
    await _pauseFileReads();
    // Journal lines, not photo groups: undo replays one file move per line.
    var failedSoFar = 0;
    final outcome = await undoLastRename(
      dir,
      onFailure: (_) => failedSoFar++,
      onProgress: (done, total) {
        _progress.value = RenameProgress(
          phase: RenamePhase.renaming,
          done: done,
          total: total,
          failedSoFar: failedSoFar,
        );
      },
    );
    _progress.value = const RenameProgress(phase: RenamePhase.finishing);

    // Sourced from the on-disk journal that `undoLastRename` just replayed,
    // NOT from anything this object remembered: undo's whole point is to be
    // available after the app has been closed and reopened, and an in-memory
    // map is empty then -- the files went back to their old names while every
    // mark stayed keyed to the abandoned new ones (F2).
    //
    // No `partialIdMap` handling here (unlike the apply path's remapKeys
    // call): `undoLastRename` always constructs its `RenameOutcome` with
    // `partialIdMap` at its `const {}` default and never populates it. Undo
    // replays the journal one FILE MOVE per line, each independently succeeding into
    // `idMap` or failing into `failures` -- there is no per-plan grouping of
    // multiple moves the way `applyRenames` groups a RAW+JPG pair, so no
    // "some moves of a group landed, one didn't" split can occur at undo
    // scope. `idMap` alone is therefore the complete OUTCOME for undo.
    await _statusStore.remapKeys(dir, outcome.idMap);
    _remapIds(outcome.idMap);

    // Still paused, as in [renameByExif]; the caller's `finally` resumes.
    // The selection follows its photo back to the restored name.
    final selectedId = _selectedIdOf();
    await _reloadFolder(
      dir,
      targetSelectionId: outcome.idMap[selectedId] ?? selectedId,
    );

    // A partially-refused undo (e.g. an original name now occupied by an
    // unrelated file, see 26db896) must be visible, not plain success.
    final message =
        '已還原 *${outcome.renamedCount}* 個檔案的原始檔名'
        '${_failureSuffix(outcome.failures, 'Undo rename failure')}';
    _showStatus(
      StatusMessage(message, isFailure: outcome.failures.isNotEmpty),
    );
    return outcome;
  }

  /// Empty when [failures] is empty. Otherwise names up to three failed
  /// files -- a bare count leaves the user unable to tell WHICH photos kept
  /// their old names -- and adds the first failure in full
  /// (`<file>: <OS message> (errno N)`), so the cause is on screen rather
  /// than only in a debug log, the gap that left the "second rename pass
  /// fixes it" report without a root cause.
  String _failureSuffix(
    List<RenameFailure> failures,
    String logTag,
  ) {
    if (failures.isEmpty) return '';
    for (final failure in failures) {
      debugPrint('$logTag: ${failure.name}: ${failure.reason}');
    }
    final named = failures.take(3).map((failure) => failure.name).join('、');
    final more = failures.length > 3 ? ' …' : '';
    final first = failures.first;
    return '，*${failures.length}* 個失敗：$named$more\n'
        '${first.name}: ${first.reason}';
  }
}

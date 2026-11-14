/// Progress of an EXIF rename or undo batch, pushed by the code that did the
/// work (never by a timer). `AppState.renameProgress` exposes the latest
/// value; null means no batch has run yet, and `completed` stays until the
/// next batch starts.
enum RenamePhase { readingMetadata, planning, renaming, finishing, completed }

class RenameProgress {
  const RenameProgress({
    required this.phase,
    this.done = 0,
    this.total,
    this.currentName,
    this.newName,
    this.failedSoFar = 0,
    this.cancellable = false,
    this.result,
  });

  final RenamePhase phase;

  /// Monotonic within a phase; restarts at 0 on a phase change.
  final int done;

  /// Null means indeterminate.
  final int? total;

  /// Renaming only: source basename of the group just processed.
  final String? currentName;

  /// Renaming only: its new base name (the plan's new id).
  final String? newName;

  /// Renaming only: failures so far.
  final int failedSoFar;

  final bool cancellable;

  /// Non-null only when [phase] is [RenamePhase.completed].
  final RenameResult? result;
}

class RenameResult {
  const RenameResult({
    this.renamedCount = 0,
    this.failures = const [],
    this.cancelled = false,
    this.nothingToRename = false,
    this.error,
  });

  final int renamedCount;
  final List<({String name, String reason})> failures;
  final bool cancelled;

  /// True when planning produced no renames.
  final bool nothingToRename;

  /// Set when the batch was aborted by a thrown error.
  final String? error;
}

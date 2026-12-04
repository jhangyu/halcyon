import 'package:material_ui/material_ui.dart';

import '../../services/rename/rename_progress.dart';
import '../theme_tokens.dart';
import 'rename_progress_pane.dart' show formatRenameCount;
import 'section_label.dart';

const String _kMono = 'monospace';

/// Shown when a batch returned without publishing a fresh `completed`
/// progress value; never silently reuse the previous batch's result.
const String kRenameNoResultText = 'No result was reported for this run.';

/// The outcome a finished batch is summarised as, chosen from its result
/// (design §7: error → failed, nothing → nothing, cancelled with no rename →
/// stoppedEarly, cancelled → stopped, any failure → partial, else done).
enum RenameSummaryKind { done, partial, stopped, stoppedEarly, nothing, failed }

RenameSummaryKind renameSummaryKindOf(RenameResult? r) {
  if (r == null || r.error != null) return RenameSummaryKind.failed;
  if (r.nothingToRename) return RenameSummaryKind.nothing;
  if (r.cancelled && r.renamedCount == 0) {
    return RenameSummaryKind.stoppedEarly;
  }
  if (r.cancelled) return RenameSummaryKind.stopped;
  if (r.failures.isNotEmpty) return RenameSummaryKind.partial;
  return RenameSummaryKind.done;
}

/// Whether the summary offers Undo: only after a rename (not an undo) that
/// moved at least one file.
bool renameSummaryOffersUndo(RenameSummaryKind kind, {required bool undo}) =>
    !undo &&
    (kind == RenameSummaryKind.done ||
        kind == RenameSummaryKind.partial ||
        kind == RenameSummaryKind.stopped);

/// Text of the header status pill, and its colour (null = neutral).
({String text, Color? color}) renameSummaryPill(
  HalcyonTokens t,
  RenameSummaryKind kind,
  RenameResult? r,
) => switch (kind) {
  RenameSummaryKind.done => (text: 'Done', color: t.success),
  RenameSummaryKind.partial => (
    text: '${formatRenameCount(r!.failures.length)} failed',
    color: t.danger,
  ),
  RenameSummaryKind.stopped ||
  RenameSummaryKind.stoppedEarly => (text: 'Stopped', color: null),
  RenameSummaryKind.nothing => (text: 'No changes', color: null),
  RenameSummaryKind.failed => (text: 'Failed', color: t.danger),
};

/// Section label, title and body text of a summary. Also the text a screen
/// reader announces when the summary appears.
({String label, String title, String body}) renameSummaryText(
  RenameSummaryKind kind,
  RenameResult? r, {
  required bool undo,
}) {
  final n = r?.renamedCount ?? 0;
  final f = r?.failures.length ?? 0;
  final renamed = formatRenameCount(n);
  final failed = formatRenameCount(f);
  final attempted = formatRenameCount(n + f);
  if (undo) {
    return switch (kind) {
      RenameSummaryKind.failed => (
        label: 'Not completed',
        title: 'Undo failed',
        body: r?.error ?? kRenameNoResultText,
      ),
      RenameSummaryKind.partial => (
        label: 'Finished with errors',
        title: 'Restored $renamed of $attempted files',
        body: '$failed files could not be restored.',
      ),
      _ => (
        label: 'Finished',
        title: 'Restored $renamed files',
        body:
            'The names from the last batch are back. Marks moved with the '
            'files.',
      ),
    };
  }
  return switch (kind) {
    RenameSummaryKind.done => (
      label: 'Finished',
      title: 'Renamed $renamed photos',
      body:
          'Stars, delete marks and your place in the folder moved with the '
          'files.',
    ),
    RenameSummaryKind.partial => (
      label: 'Finished with errors',
      title: 'Renamed $renamed of $attempted photos',
      body:
          '$failed photos kept their original names. Their marks were not '
          'changed.',
    ),
    RenameSummaryKind.stopped => (
      label: 'Stopped',
      title: 'Stopped after $renamed photos',
      body:
          '$renamed photos have new names. The others kept their original '
          'names.',
    ),
    RenameSummaryKind.stoppedEarly => (
      label: 'Stopped',
      title: 'Stopped — no files were renamed',
      body:
          'The rename stopped before any file moved. The folder is '
          'unchanged.',
    ),
    RenameSummaryKind.nothing => (
      label: 'Finished',
      title: 'Nothing to rename',
      body: 'Every photo already has the name this rule produces.',
    ),
    RenameSummaryKind.failed => (
      label: 'Not completed',
      title: 'Rename failed',
      body: r?.error ?? kRenameNoResultText,
    ),
  };
}

/// Right pane after a batch: outcome title, counts, failure list and a note.
class RenameSummaryPane extends StatelessWidget {
  const RenameSummaryPane({
    super.key,
    required this.result,
    required this.undo,
    required this.folderCount,
  });

  /// Null when the batch published no fresh result ([kRenameNoResultText]).
  final RenameResult? result;
  final bool undo;

  /// Photos in the folder when the batch started; "unchanged" is the rest.
  final int folderCount;

  @override
  Widget build(BuildContext context) {
    final t = HalcyonTokens.of(context);
    final r = result;
    final kind = renameSummaryKindOf(r);
    final text = renameSummaryText(kind, r, undo: undo);
    final failures = r?.failures ?? const [];
    final showStats =
        kind == RenameSummaryKind.done ||
        kind == RenameSummaryKind.partial ||
        kind == RenameSummaryKind.stopped;
    final n = r?.renamedCount ?? 0;

    final (IconData icon, Color iconColor) = switch (kind) {
      RenameSummaryKind.done => (Icons.check, t.success),
      RenameSummaryKind.partial ||
      RenameSummaryKind.failed => (Icons.error_outline, t.danger),
      RenameSummaryKind.stopped ||
      RenameSummaryKind.stoppedEarly => (Icons.stop_circle_outlined, t.textDim),
      RenameSummaryKind.nothing => (Icons.info_outline, t.accent),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          renameSectionLabel(t, text.label),
          const SizedBox(height: 12),
          Row(
            children: [
              Icon(icon, size: 16, color: iconColor),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  text.title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            text.body,
            style: TextStyle(fontSize: 11.5, height: 1.5, color: t.textDim),
          ),
          if (showStats) ...[
            const SizedBox(height: 14),
            Row(
              children: [
                _stat(t, n, undo ? 'files restored' : 'renamed', t.success),
                const SizedBox(width: 8),
                _stat(
                  t,
                  failures.length,
                  'failed',
                  failures.isEmpty ? null : t.danger,
                ),
                if (!undo) ...[
                  const SizedBox(width: 8),
                  _stat(
                    t,
                    folderCount - n - failures.length,
                    'unchanged',
                    null,
                  ),
                ],
              ],
            ),
          ],
          const SizedBox(height: 12),
          Expanded(
            child: ListView.separated(
              itemCount: failures.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (context, i) => _failureRow(t, failures[i]),
            ),
          ),
          if (_note(kind, n) case final note?) ...[
            const SizedBox(height: 10),
            Text(
              note,
              style: TextStyle(fontSize: 11, height: 1.5, color: t.textFaint),
            ),
          ],
        ],
      ),
    );
  }

  String? _note(RenameSummaryKind kind, int n) {
    if (undo) return null;
    return switch (kind) {
      RenameSummaryKind.done =>
        'Undo is also available from the status line after you close this '
            'dialog.',
      RenameSummaryKind.partial =>
        'Fix the cause shown for each photo, then run the rename again for '
            'the rest.',
      RenameSummaryKind.stopped =>
        'Undo restores the ${formatRenameCount(n)} renamed photos. Run again '
            'to rename the rest.',
      _ => null,
    };
  }

  Widget _stat(HalcyonTokens t, int value, String key, Color? color) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: t.input,
          border: Border.all(color: t.borderSoft),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              formatRenameCount(value),
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: color ?? t.text,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            Text(key, style: TextStyle(fontSize: 11, color: t.textDim)),
          ],
        ),
      ),
    );
  }

  Widget _failureRow(HalcyonTokens t, ({String name, String reason}) f) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: t.input,
        border: Border.all(color: t.borderSoft),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            f.name,
            style: TextStyle(fontFamily: _kMono, fontSize: 11.5, color: t.text),
          ),
          const SizedBox(height: 2),
          Text(f.reason, style: TextStyle(fontSize: 11, color: t.danger)),
        ],
      ),
    );
  }
}

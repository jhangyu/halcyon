import 'package:material_ui/material_ui.dart';

import '../../services/rename/rename_progress.dart';
import '../theme_tokens.dart';
import 'actions.dart';
import 'section_label.dart';

const String _kMono = 'monospace';

/// Height and corner radius of the progress bar. New values: the app had no
/// progress bar before this pane.
const double kRenameBarHeight = 4;
const double kRenameBarRadius = 2;

/// Reduced motion: the indeterminate bar becomes a static full track at this
/// opacity instead of the moving Material animation.
const double kRenameStaticBarOpacity = 0.35;

/// Longest file name shown in the "old → new" row before the middle of the
/// name is replaced with an ellipsis.
const int kRenameNameMaxChars = 30;

/// Step rows of a rename batch, in [RenamePhase] order. Undo shows no list.
const List<({String label, String live})> kRenameSteps = [
  (label: 'Read EXIF', live: 'Reading EXIF'),
  (label: 'Plan new names', live: 'Planning new names'),
  (label: 'Rename files', live: 'Renaming files'),
  (label: 'Update marks and reload folder', live: 'Updating marks'),
];

/// Row index of [phase] in [kRenameSteps]; `completed` shares the last row,
/// because the pane can see it for one frame before the summary replaces it.
int renameStepIndex(RenamePhase phase) => switch (phase) {
  RenamePhase.readingMetadata => 0,
  RenamePhase.planning => 1,
  RenamePhase.renaming => 2,
  RenamePhase.finishing || RenamePhase.completed => 3,
};

/// `1240` → `1,240`.
String formatRenameCount(int n) =>
    n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

/// Flutter has no middle-ellipsis overflow; long camera names keep both the
/// prefix and the extension this way.
String middleEllipsis(String s, [int max = kRenameNameMaxChars]) {
  if (s.length <= max) return s;
  final half = max ~/ 2 - 1;
  return '${s.substring(0, half)}…${s.substring(s.length - half)}';
}

/// Right pane while a rename or undo batch runs: phase label, count, bar,
/// current file, step list and a note on what Stop does now.
class RenameProgressPane extends StatelessWidget {
  const RenameProgressPane({
    super.key,
    required this.progress,
    required this.undo,
  });

  final RenameProgress progress;
  final bool undo;

  @override
  Widget build(BuildContext context) {
    final t = HalcyonTokens.of(context);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final p = progress;
    final step = renameStepIndex(p.phase);
    final total = p.total;
    final determinate = total != null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Only this label is a live region: it changes once per phase, so
          // a screen reader is not flooded with every count.
          Semantics(
            liveRegion: true,
            child: renameSectionLabel(
              t,
              undo
                  ? 'Undo · Restoring original names'
                  : 'Step ${step + 1} of ${kRenameSteps.length} · '
                        '${kRenameSteps[step].live}',
            ),
          ),
          const SizedBox(height: 12),
          _count(t, p, step),
          const SizedBox(height: 10),
          _bar(t, p, reduceMotion),
          const SizedBox(height: 8),
          _currentFile(t, p, determinate, reduceMotion),
          const SizedBox(height: 16),
          if (!undo)
            for (var i = 0; i < kRenameSteps.length; i++)
              _stepRow(t, i, step, p, reduceMotion),
          const Spacer(),
          Text(
            _note(step),
            style: TextStyle(fontSize: 11, height: 1.5, color: t.textFaint),
          ),
        ],
      ),
    );
  }

  Widget _count(HalcyonTokens t, RenameProgress p, int step) {
    const tabular = [FontFeature.tabularFigures()];
    final total = p.total;
    if (total == null) {
      return Text(
        step == 1 ? 'Planning…' : 'Finishing…',
        style: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w600,
          color: t.text,
        ),
      );
    }
    final noun = step == 0
        ? 'photos read'
        : undo
        ? 'files restored'
        : 'photos renamed';
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: formatRenameCount(p.done),
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: t.text,
            ),
          ),
          TextSpan(
            text: ' of ${formatRenameCount(total)} $noun',
            style: TextStyle(fontSize: 11.5, color: t.textDim),
          ),
          if (p.failedSoFar > 0)
            TextSpan(
              text: ' · ${formatRenameCount(p.failedSoFar)} failed',
              style: TextStyle(fontSize: 11.5, color: t.danger),
            ),
        ],
      ),
      style: const TextStyle(fontFeatures: tabular),
    );
  }

  Widget _bar(HalcyonTokens t, RenameProgress p, bool reduceMotion) {
    final total = p.total;
    final value = total == null || total == 0 ? null : p.done / total;
    // No semanticsValue: Flutter 3.44.6 validates it as a number for the
    // progress-bar role and derives the percentage from [value] itself; the
    // "N of M" text sits in the count line above.
    if (value == null && reduceMotion) {
      return LinearProgressIndicator(
        value: 1,
        minHeight: kRenameBarHeight,
        borderRadius: BorderRadius.circular(kRenameBarRadius),
        color: t.accent.withValues(alpha: kRenameStaticBarOpacity),
        backgroundColor: t.surface,
        semanticsLabel: 'Rename progress',
      );
    }
    return LinearProgressIndicator(
      value: value,
      minHeight: kRenameBarHeight,
      borderRadius: BorderRadius.circular(kRenameBarRadius),
      color: t.accent,
      backgroundColor: t.surface,
      semanticsLabel: 'Rename progress',
    );
  }

  Widget _currentFile(
    HalcyonTokens t,
    RenameProgress p,
    bool determinate,
    bool reduceMotion,
  ) {
    final current = p.currentName;
    if (current == null) {
      // Reduced motion has no moving bar, so the text says it instead.
      return Text(
        !determinate && reduceMotion ? 'Working…' : '',
        style: TextStyle(fontSize: 11.5, color: t.textDim),
      );
    }
    return Text.rich(
      TextSpan(
        style: TextStyle(fontFamily: _kMono, fontSize: 11.5, color: t.text),
        children: [
          TextSpan(text: middleEllipsis(current)),
          TextSpan(
            text: ' → ',
            style: TextStyle(color: t.textDim),
          ),
          TextSpan(
            text: middleEllipsis(p.newName ?? ''),
            style: TextStyle(color: t.success),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _stepRow(
    HalcyonTokens t,
    int i,
    int step,
    RenameProgress p,
    bool reduceMotion,
  ) {
    final done = i < step;
    final active = i == step;
    final label = kRenameSteps[i].label;
    final total = p.total;
    final Widget icon;
    if (done) {
      icon = Icon(Icons.check, size: 13, color: t.success);
    } else if (active && reduceMotion) {
      icon = Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: t.accent, shape: BoxShape.circle),
      );
    } else if (active) {
      icon = SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2, color: t.accent),
      );
    } else {
      icon = Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: t.textFaint),
        ),
      );
    }

    return Semantics(
      container: true,
      selected: active,
      label: done ? '$label, done' : label,
      excludeSemantics: true,
      child: Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: active ? t.input : Colors.transparent,
          border: Border.all(color: active ? t.borderSoft : Colors.transparent),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Row(
          children: [
            SizedBox(width: 16, child: Center(child: icon)),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  color: done || active ? t.text : t.textFaint,
                ),
              ),
            ),
            if (active && total != null)
              Text(
                '${formatRenameCount(p.done)} / ${formatRenameCount(total)}',
                style: TextStyle(
                  fontSize: 11,
                  color: t.textDim,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _note(int step) {
    if (undo) {
      return 'Undo cannot be stopped; it restores every name from the last '
          'batch.';
    }
    if (step >= 3) {
      return 'Saving marks to the new names. This step cannot be stopped.';
    }
    if (step <= 1) {
      return 'No file has been renamed yet. Stopping now leaves the folder '
          'unchanged.';
    }
    return 'Files already renamed keep their new names if you stop. Undo '
        'restores every name from this batch.';
  }
}

/// Footer while a batch runs: one Stop button, enabled exactly when the
/// coordinator says the current step can be cancelled (never during undo).
class RenameProgressFooter extends StatelessWidget {
  const RenameProgressFooter({
    super.key,
    required this.progress,
    required this.undo,
    required this.onStop,
  });

  final RenameProgress progress;
  final bool undo;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final t = HalcyonTokens.of(context);
    final canStop = progress.cancellable && !undo;
    final String hint;
    if (undo) {
      hint = 'Restoring names';
    } else if (!canStop) {
      hint = 'Almost done';
    } else if (progress.phase == RenamePhase.renaming) {
      hint =
          'Stop finishes the current photo (with its RAW/JPG pair), then stops';
    } else {
      hint = 'Stop leaves every file unchanged';
    }
    return renameFooter(
      t,
      hint: hint,
      buttons: [
        renameSecondaryButton(
          t,
          'Stop',
          canStop ? onStop : null,
          foreground: t.danger,
        ),
      ],
    );
  }
}

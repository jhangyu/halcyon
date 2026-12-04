import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:provider/provider.dart';

import '../../models/photo_item.dart';
import '../../providers/app_state.dart';
import '../../models/rename_rule.dart';
import '../../services/rename/rename_progress.dart';
import 'actions.dart';
import 'preview_list.dart';
import 'rename_progress_pane.dart';
import 'rename_summary_pane.dart';
import 'rule_editor.dart';
import '../theme_tokens.dart';

/// Menu value for the sidebar action menu. Shared by the widget and its test
/// so a typo cannot make the entry silently dead (see the gotcha on menu
/// value / onSelected string mismatch bugs).
const String kRenameMenuValue = 'rename';

/// Label of the pseudo-preset that means "the rule below is hand-written".
/// Exported so the test cannot drift from the widget.
const String kCustomPresetLabel = 'Custom...';

/// A batch that finishes within this window goes straight to the summary, so
/// a short job never flashes the progress view (ux guideline
/// `loading-states`). The only timer in the rename UI.
const Duration kRenameProgressGrace = Duration(milliseconds: 300);

/// Right-pane cross-fade: enter matches the app's 200 ms easeInOut; exit is
/// 70% of it (exit faster than enter).
const Duration kRenamePaneEnter = Duration(milliseconds: 200);
const Duration kRenamePaneExit = Duration(milliseconds: 140);

/// Rule pane opacity while a batch runs or its summary shows (ux guideline
/// `disabled-states`: 0.38-0.5).
const double kRenameLockedOpacity = 0.5;

/// Which surface the dialog shows. `grace` = Run was pressed but the
/// progress view is held back for [kRenameProgressGrace].
enum RenameRunView { editing, grace, running, summary }

/// Two-pane rename dialog: presets + rule editor on the left, live preview on
/// the right (docs/mockups/exif-rename/variant-2-twopane.html).
///
/// Run keeps the dialog open: the right pane cross-fades to live progress and
/// then to a summary with Undo. Escape and barrier taps do nothing while a
/// batch runs; Stop is the only way out.
class RenameDialog extends StatefulWidget {
  const RenameDialog({super.key, this.createTimer = Timer.new});

  /// Arms the [kRenameProgressGrace] timer. Injectable so tests drive it with
  /// a fake clock.
  final Timer Function(Duration duration, void Function() callback) createTimer;

  @override
  State<RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<RenameDialog> {
  final TextEditingController _controller = TextEditingController(
    text: RenameRule.kDefaultTemplate,
  );
  String _selectedLabel = RenameRule.presets.first.label;
  List<PhotoItem> _sample = const [];
  Map<String, ExifMetadata?> _sampleMeta = const {};
  Map<String, DateTime> _fileModified = const {};

  RenameRunView _view = RenameRunView.editing;

  /// The view grace started from (editing for Run, summary for Undo); the
  /// pane and footer stay on it until the progress view is due.
  RenameRunView _graceFrom = RenameRunView.editing;

  /// The running or summarised batch is an undo, not a rename.
  bool _undo = false;

  /// Folder size when Run was pressed; the summary's "unchanged" count.
  int _folderCount = 0;

  /// Result of the last batch; null if it published no fresh result.
  RenameResult? _result;

  final FocusNode _summaryPrimaryFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onRuleChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restoreSavedRule();
      _reroll();
    });
  }

  @override
  void dispose() {
    _controller.removeListener(_onRuleChanged);
    _controller.dispose();
    _summaryPrimaryFocus.dispose();
    super.dispose();
  }

  void _onRuleChanged() {
    if (mounted) setState(() {});
  }

  /// A folder that was renamed with a hand-written rule reopens on that rule,
  /// which is the only way the "Custom..." row can start selected.
  Future<void> _restoreSavedRule() async {
    final saved = await context.read<AppState>().loadSavedRenameRule();
    if (!mounted || saved == null) return;
    setState(() {
      _controller.text = saved;
      _selectedLabel = kCustomPresetLabel;
    });
  }

  /// Five random items, with their EXIF read once so the preview shows real
  /// values rather than a guess.
  Future<void> _reroll() async {
    final state = context.read<AppState>();
    final items = [...state.items]..shuffle(Random());
    final sample = items.take(5).toList();
    final meta = await state.readMetadataFor(sample);
    final modified = <String, DateTime>{};
    for (final item in sample) {
      final file = item.bestFileToLoad;
      if (file == null) continue;
      final stat = await file.stat();
      modified[item.id] = stat.modified;
    }
    if (!mounted) return;
    setState(() {
      _sample = sample;
      _sampleMeta = meta;
      _fileModified = modified;
    });
  }

  RenameRule get _rule => RenameRule(_controller.text);

  bool get _isCustom => _selectedLabel == kCustomPresetLabel;

  void _selectLabel(String? label) {
    if (label == null) return;
    final preset = RenameRule.presets
        .where((p) => p.label == label)
        .firstOrNull;
    setState(() {
      _selectedLabel = label;
      if (preset != null) _controller.text = preset.template;
    });
  }

  void _insertToken(String token) {
    final selection = _controller.selection;
    final text = _controller.text;
    final at = selection.isValid ? selection.baseOffset : text.length;
    final end = selection.isValid ? selection.extentOffset : at;
    setState(() {
      _selectedLabel = kCustomPresetLabel;
      _controller.value = TextEditingValue(
        text: text.replaceRange(at, end, token),
        selection: TextSelection.collapsed(offset: at + token.length),
      );
    });
  }

  bool get _busy =>
      _view == RenameRunView.grace || _view == RenameRunView.running;

  /// Runs [job] (a rename or an undo) with the dialog open. Progress comes
  /// from `AppState.renameProgress`; the result is the fresh `completed`
  /// value the job published before its Future completed.
  Future<void> _runBatch(
    Future<void> Function() job, {
    required bool undo,
  }) async {
    final progress = context.read<AppState>().renameProgress;
    final before = progress.value;
    setState(() {
      _graceFrom = _view;
      _view = RenameRunView.grace;
    });
    final grace = widget.createTimer(kRenameProgressGrace, () {
      if (mounted && _view == RenameRunView.grace) {
        setState(() {
          _view = RenameRunView.running;
          _undo = undo;
        });
      }
    });
    try {
      await job();
    } finally {
      grace.cancel();
      if (mounted) {
        final after = progress.value;
        setState(() {
          _result =
              !identical(after, before) && after?.phase == RenamePhase.completed
              ? after!.result
              : null;
          _view = RenameRunView.summary;
          _undo = undo;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => _summaryShown());
      }
    }
  }

  /// Focus moves to the primary button and a screen reader announces the
  /// outcome once.
  void _summaryShown() {
    if (!mounted) return;
    _summaryPrimaryFocus.requestFocus();
    if (!MediaQuery.supportsAnnounceOf(context)) return;
    final kind = renameSummaryKindOf(_result);
    final text = renameSummaryText(kind, _result, undo: _undo);
    SemanticsService.sendAnnouncement(
      View.of(context),
      '${text.title}. ${text.body}',
      Directionality.of(context),
    );
  }

  void _run() {
    final state = context.read<AppState>();
    final rule = _rule;
    final isCustom = _isCustom;
    _folderCount = state.items.length;
    _runBatch(() => state.renameByExif(rule, isCustom: isCustom), undo: false);
  }

  void _runUndo() {
    final state = context.read<AppState>();
    _runBatch(state.undoRename, undo: true);
  }

  @override
  Widget build(BuildContext context) {
    final t = HalcyonTokens.of(context);
    final error = _rule.error;
    final itemCount = context.watch<AppState>().items.length;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final fade = reduceMotion ? Duration.zero : kRenamePaneEnter;
    final locked = _view != RenameRunView.editing;

    return PopScope(
      // Blocks Escape and barrier taps (both go through Navigator.maybePop)
      // while a batch runs.
      canPop: !_busy,
      child: Dialog(
        backgroundColor: t.dialog,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: 880,
          height: 540,
          child: Column(
            children: [
              _header(t, itemCount),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: 360,
                      child: Semantics(
                        enabled: !locked,
                        child: IgnorePointer(
                          ignoring: locked,
                          child: AnimatedOpacity(
                            opacity: locked ? kRenameLockedOpacity : 1,
                            duration: fade,
                            curve: Curves.easeInOut,
                            child: RuleEditor(
                              selectedLabel: _selectedLabel,
                              customLabel: kCustomPresetLabel,
                              controller: _controller,
                              error: error,
                              onSelectLabel: _selectLabel,
                              onInsertToken: _insertToken,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Container(width: 1, color: t.borderSoft),
                    Expanded(
                      child: AnimatedSwitcher(
                        duration: fade,
                        reverseDuration: reduceMotion
                            ? Duration.zero
                            : kRenamePaneExit,
                        switchInCurve: Curves.easeInOut,
                        switchOutCurve: Curves.easeInOut,
                        layoutBuilder: (current, previous) => Stack(
                          fit: StackFit.expand,
                          children: [...previous, ?current],
                        ),
                        child: KeyedSubtree(
                          key: ValueKey(_paneKey),
                          child: _rightPane(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Container(height: 1, color: t.borderSoft),
              _footer(t, itemCount, error),
            ],
          ),
        ),
      ),
    );
  }

  /// Grace keeps the pane it started from, so the pane only switches once
  /// the progress view is due.
  RenameRunView get _paneKey =>
      _view == RenameRunView.grace ? _graceFrom : _view;

  Widget _rightPane() {
    final state = context.read<AppState>();
    return switch (_paneKey) {
      RenameRunView.editing || RenameRunView.grace => RenamePreviewList(
        rule: _rule,
        sample: _sample,
        sampleMeta: _sampleMeta,
        fileModified: _fileModified,
        onReroll: _reroll,
      ),
      RenameRunView.running => ValueListenableBuilder<RenameProgress?>(
        valueListenable: state.renameProgress,
        builder: (context, p, _) => p == null
            ? const SizedBox.shrink()
            : RenameProgressPane(progress: p, undo: _undo),
      ),
      RenameRunView.summary => RenameSummaryPane(
        result: _result,
        undo: _undo,
        folderCount: _folderCount,
      ),
    };
  }

  Widget _footer(HalcyonTokens t, int itemCount, String? error) {
    final starting = _view == RenameRunView.grace;
    switch (_paneKey) {
      case RenameRunView.editing || RenameRunView.grace:
        return RenameActions(
          itemCount: itemCount,
          error: error,
          starting: starting,
          onCancel: () => Navigator.of(context).pop(),
          onRun: _run,
        );
      case RenameRunView.running:
        final state = context.read<AppState>();
        return ValueListenableBuilder<RenameProgress?>(
          valueListenable: state.renameProgress,
          builder: (context, p, _) => p == null
              ? renameFooter(t, hint: '', buttons: const [])
              : RenameProgressFooter(
                  progress: p,
                  undo: _undo,
                  onStop: state.cancelRename,
                ),
        );
      case RenameRunView.summary:
        final kind = renameSummaryKindOf(_result);
        final offersUndo = renameSummaryOffersUndo(kind, undo: _undo);
        void close() => Navigator.of(context).pop();
        return renameFooter(
          t,
          hint: starting
              ? 'Starting…'
              : offersUndo
              ? 'Undo restores every name from this batch'
              : '',
          buttons: [
            if (offersUndo)
              renameSecondaryButton(t, 'Undo', starting ? null : _runUndo),
            renamePrimaryButton(
              t,
              offersUndo || (_undo && kind != RenameSummaryKind.failed)
                  ? 'Done'
                  : 'Close',
              starting ? null : close,
              focusNode: _summaryPrimaryFocus,
            ),
          ],
        );
    }
  }

  /// File reads pause only once files move (renaming and finishing); while
  /// EXIF is read and names are planned, browsing still works. Undo pauses
  /// for its whole run.
  String _runningSubtitle(RenameProgress? p) {
    if (_undo) {
      return 'Restoring original names · browsing is paused until this '
          'finishes';
    }
    final paused =
        p?.phase == RenamePhase.renaming || p?.phase == RenamePhase.finishing;
    return 'Renaming ${formatRenameCount(_folderCount)} photos · '
        '${paused ? 'browsing is paused until this finishes' : 'you can keep browsing until files start to move'}';
  }

  Widget _header(HalcyonTokens t, int itemCount) {
    final String subtitle;
    final String pill;
    Color? pillColor;
    switch (_paneKey) {
      case RenameRunView.editing || RenameRunView.grace:
        subtitle =
            'Applies to all $itemCount photos in this folder · reversible via Undo';
        pill = 'Whole folder';
      case RenameRunView.running:
        // Filled per phase by the live subtitle below.
        subtitle = '';
        pill = 'Running';
        pillColor = t.accent;
      case RenameRunView.summary:
        subtitle = '${formatRenameCount(_folderCount)} photos in this folder';
        final p = renameSummaryPill(t, renameSummaryKindOf(_result), _result);
        pill = p.text;
        pillColor = p.color;
    }
    return Container(
      padding: const EdgeInsets.fromLTRB(22, 16, 22, 14),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: t.borderSoft)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Rename by EXIF',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
                const SizedBox(height: 3),
                if (_paneKey == RenameRunView.running)
                  ValueListenableBuilder<RenameProgress?>(
                    valueListenable: context.read<AppState>().renameProgress,
                    builder: (context, p, _) => Text(
                      _runningSubtitle(p),
                      style: TextStyle(fontSize: 11.5, color: t.textDim),
                    ),
                  )
                else
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 11.5, color: t.textDim),
                  ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
            decoration: BoxDecoration(
              color: t.surface,
              border: Border.all(
                color: pillColor?.withValues(alpha: 0.6) ?? t.borderSoft,
              ),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              pill,
              style: TextStyle(fontSize: 11, color: pillColor ?? t.textDim),
            ),
          ),
        ],
      ),
    );
  }
}

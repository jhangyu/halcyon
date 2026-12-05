import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../providers/app_state.dart';
import '../models/status_message.dart';

/// The transient status toast, replacing SnackBar. It fills the layout's
/// `statusToast` region (top centre of the viewport): the surface places it
/// in that rectangle and the toast keeps no margins of its own.
///
/// SnackBar was swapped out for two reasons: its fade-out is hardcoded to
/// 250ms (the design calls for 500ms), and its default M3 colours sat too
/// close to the app's own surfaces. Timing here is explicit: 2.5s at full
/// opacity, 0.5s fade, gone at 3.0s. A failure message
/// ([StatusMessage.isFailure]) stays at full opacity for 5s so its reason can
/// be read. A newer message replaces either one at once.
///
/// Colours are inverse-contrast (variant B): a light bar in dark mode, a dark
/// bar in light mode, with an amber emphasis span (variant A's accent) whose
/// shade flips with the bar so it stays readable either way.
class StatusLine extends StatefulWidget {
  const StatusLine({
    super.key,
    this.revealInFinder,
    this.createTimer = Timer.new,
  });

  /// Injection point for tests; defaults to [revealInFileManager].
  final Future<String?> Function(String path)? revealInFinder;

  /// Arms the hide timer. Injectable so tests drive the visible duration
  /// with a fake clock.
  final Timer Function(Duration duration, void Function() callback)
  createTimer;

  static const visibleDuration = Duration(milliseconds: 2500);

  /// How long a failure message stays fully visible: long enough to read a
  /// file name plus an OS error such as `No such file or directory (errno 2)`.
  static const failureVisibleDuration = Duration(seconds: 5);
  static const fadeDuration = Duration(milliseconds: 500);

  /// The `statusToast` region height at chrome scale 1 (the layout module's
  /// toast height). The toast reads its scale as region height / this.
  static const double barBaseHeight = 32;

  /// Lengths at chrome scale 1, multiplied by the scale.
  static const double textBaseSize = 13;
  static const double horizontalPaddingBase = 16;
  static const double gapBase = 12;
  static const double buttonPaddingBase = 8;
  static const double cornerRadiusBase = 8;
  static const double shadowBlurBase = 20;
  static const double shadowOffsetBase = 6;

  @override
  State<StatusLine> createState() => _StatusLineState();
}

class _StatusLineState extends State<StatusLine> {
  StatusMessage? _message;
  bool _visible = false;
  Timer? _timer;
  AppState? _appState;

  @override
  void initState() {
    super.initState();
    _appState = context.read<AppState>();
    _appState!.statusEvents.addListener(_onStatusEvent);
    // The notifier retains the latest event; show it only if no line has yet.
    final pending = _appState!.statusEvents.value;
    if (pending != null && pending.seq > _appState!.lastDisplayedStatusSeq) {
      _show(pending);
    }
  }

  @override
  void dispose() {
    _appState?.statusEvents.removeListener(_onStatusEvent);
    _timer?.cancel();
    super.dispose();
  }

  void _onStatusEvent() {
    final event = _appState?.statusEvents.value;
    if (event != null) setState(() => _show(event));
  }

  void _show(StatusEvent event) {
    _appState!.lastDisplayedStatusSeq = event.seq;
    _message = event.message;
    _visible = true;
    _timer?.cancel();
    final visibleFor = event.message.isFailure
        ? StatusLine.failureVisibleDuration
        : StatusLine.visibleDuration;
    _timer = widget.createTimer(visibleFor, () {
      if (mounted) setState(() => _visible = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final message = _message;
    if (message == null) return const SizedBox.shrink();

    final dark = Theme.of(context).brightness == Brightness.dark;
    final barColor = dark ? const Color(0xFFECECEE) : const Color(0xFF26262A);
    final textColor = dark ? const Color(0xFF17171A) : Colors.white;
    final accentColor = dark
        ? const Color(0xFFA85D00) // amber dark enough to read on a light bar
        : const Color(0xFFFFD34D);

    return LayoutBuilder(
      builder: (context, constraints) {
        final barWidth = constraints.maxWidth;
        final barHeight = constraints.maxHeight;
        assert(
          barWidth.isFinite && barHeight.isFinite,
          'StatusLine: expected the statusToast region rectangle, got '
          'unbounded constraints $constraints',
        );
        // Every length is its s = 1 value times the layout's chrome scale,
        // which is the region height over its s = 1 height.
        final scale = barHeight / StatusLine.barBaseHeight;
        final fontSize = StatusLine.textBaseSize * scale;
        final gap = StatusLine.gapBase * scale;
        final buttonStyle = TextButton.styleFrom(
          foregroundColor: accentColor,
          textStyle: TextStyle(fontSize: fontSize),
          padding: EdgeInsets.symmetric(
            horizontal: StatusLine.buttonPaddingBase * scale,
          ),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        );
        // The bar is the region: its width, at least its height. A message
        // that wraps grows the bar downward instead of being cut, so a
        // failure reason stays readable.
        return OverflowBox(
          alignment: Alignment.topCenter,
          minWidth: barWidth,
          maxWidth: barWidth,
          minHeight: barHeight,
          maxHeight: double.infinity,
          child: IgnorePointer(
            ignoring: !_visible,
            child: AnimatedOpacity(
              opacity: _visible ? 1 : 0,
              duration: StatusLine.fadeDuration,
              // Drop the widget once faded out so it can't swallow hit tests.
              onEnd: () {
                if (!_visible && mounted) setState(() => _message = null);
              },
              child: Container(
                // No vertical padding: the bar's minimum height is the
                // region's, and the row is centred in it.
                padding: EdgeInsets.symmetric(
                  horizontal: StatusLine.horizontalPaddingBase * scale,
                ),
                decoration: BoxDecoration(
                  color: barColor,
                  borderRadius: BorderRadius.circular(
                    StatusLine.cornerRadiusBase * scale,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0x4D000000),
                      blurRadius: StatusLine.shadowBlurBase * scale,
                      offset: Offset(0, StatusLine.shadowOffsetBase * scale),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Flexible(
                      child: Text.rich(
                        TextSpan(
                          children: emphasisSpans(message.text, accentColor),
                        ),
                        style: TextStyle(color: textColor, fontSize: fontSize),
                      ),
                    ),
                    if (message.revealPath != null) ...[
                      SizedBox(width: gap),
                      TextButton(
                        onPressed: () async {
                          final reveal =
                              widget.revealInFinder ?? revealInFileManager;
                          final path = message.revealPath!;
                          final capturedContext = context;
                          final failure = await reveal(path);
                          if (failure != null && capturedContext.mounted) {
                            capturedContext.read<AppState>().showStatus(
                                  StatusMessage(failure),
                                );
                          }
                        },
                        style: buttonStyle,
                        child: const Text('顯示'),
                      ),
                    ],
                    if (message.actionLabel != null) ...[
                      SizedBox(width: gap),
                      TextButton(
                        onPressed: message.onAction,
                        style: buttonStyle,
                        child: Text(message.actionLabel!),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Splits `a*b*c` into plain/emphasised runs; odd segments get [accent].
List<TextSpan> emphasisSpans(String text, Color accent) {
  final parts = text.split('*');
  return [
    for (var i = 0; i < parts.length; i++)
      if (parts[i].isNotEmpty)
        TextSpan(
          text: parts[i],
          style: i.isOdd
              ? TextStyle(color: accent, fontWeight: FontWeight.w600)
              : null,
        ),
  ];
}

/// M6 F-19. The single C-3 enumerated exception: per-platform commands via
/// Process.run, awaited, errors surfaced (the old fire-and-forget discarded
/// the Future AND the failure). Returns null on success, else a message for
/// the status line.
Future<String?> revealInFileManager(
  String path, {
  String? os,
  Future<ProcessResult> Function(String, List<String>)? runProcess,
}) async {
  final system = os ?? Platform.operatingSystem;
  final run = runProcess ?? (c, a) => Process.run(c, a);
  final isWindows = system == 'windows';
  final (cmd, args) = switch (system) {
    'macos' => ('open', ['-R', path]), // selects the file
    // Single-argument '/select,<path>' form (no space after the comma) is
    // the form that reliably selects the file in Explorer; trust-on-first-
    // use, no Windows host available here to verify against a real binary.
    'windows' => ('explorer', ['/select,$path']),
    _ => ('xdg-open', [File(path).parent.path]), // folder only (ruling)
  };
  try {
    final result = await run(cmd, args);
    // explorer.exe exits nonzero (commonly 1) even on success — a known
    // quirk, not a failure signal. Only a thrown ProcessException (binary
    // missing, spawn failure) counts as failure on Windows.
    if (isWindows) return null;
    return result.exitCode == 0
        ? null
        : 'Reveal failed: $cmd exited ${result.exitCode}';
  } on ProcessException catch (e) {
    return 'Reveal failed: ${e.message}';
  }
}

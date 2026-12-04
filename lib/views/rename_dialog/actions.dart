import 'package:material_ui/material_ui.dart';

import '../theme_tokens.dart';

/// Bottom action row of the rename dialog: file count / hint text plus
/// Cancel and Run Rename buttons. While [starting] (the no-flash grace after
/// Run), the hint reads "Starting…" and both buttons are disabled.
class RenameActions extends StatelessWidget {
  const RenameActions({
    super.key,
    required this.itemCount,
    required this.error,
    required this.starting,
    required this.onCancel,
    required this.onRun,
  });

  final int itemCount;
  final String? error;
  final bool starting;
  final VoidCallback onCancel;
  final VoidCallback onRun;

  @override
  Widget build(BuildContext context) {
    final t = HalcyonTokens.of(context);
    return renameFooter(
      t,
      hint: starting
          ? 'Starting…'
          : '$itemCount files · non-writable folders cannot reach this dialog',
      buttons: [
        renameSecondaryButton(t, 'Cancel', starting ? null : onCancel),
        renamePrimaryButton(
          t,
          'Run Rename',
          starting || error != null ? null : onRun,
        ),
      ],
    );
  }
}

/// Footer layout shared by every dialog state: hint on the left, buttons on
/// the right, 8 px apart.
Widget renameFooter(
  HalcyonTokens t, {
  required String hint,
  required List<Widget> buttons,
}) {
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
    child: Row(
      children: [
        Flexible(
          child: Text(
            hint,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: t.textFaint),
          ),
        ),
        const SizedBox(width: 12),
        const Spacer(),
        for (final (i, button) in buttons.indexed) ...[
          if (i > 0) const SizedBox(width: 8),
          button,
        ],
      ],
    ),
  );
}

/// Outlined `surface` button (Cancel, Stop, Undo). [foreground] defaults to
/// `text`; Stop passes `danger`.
Widget renameSecondaryButton(
  HalcyonTokens t,
  String label,
  VoidCallback? onPressed, {
  Color? foreground,
}) {
  return TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: foreground ?? t.text,
      backgroundColor: t.surface,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(6),
        side: BorderSide(color: t.border),
      ),
    ),
    child: Text(label, style: const TextStyle(fontSize: 12.5)),
  );
}

/// Filled `accent` button (Run Rename, Done, Close).
Widget renamePrimaryButton(
  HalcyonTokens t,
  String label,
  VoidCallback? onPressed, {
  FocusNode? focusNode,
}) {
  return FilledButton(
    onPressed: onPressed,
    focusNode: focusNode,
    style: FilledButton.styleFrom(
      backgroundColor: t.accent,
      foregroundColor: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
    ),
    child: Text(
      label,
      style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
    ),
  );
}

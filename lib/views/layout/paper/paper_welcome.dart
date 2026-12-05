import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import '../common/adaptive_geometry.dart';
import 'paper_geometry.dart';
import 'paper_palette.dart';

/// Open Folder label size at chrome scale 1 (Material label large).
const double _buttonLabelFontSize = 14.0;

/// The `paper` theme's welcome screen — the state the app opens in (mockup
/// frame 8, `docs/logs/2026-09-01/mockup/paper/c1-desktop-light.html:469-471`,
/// NOTES.md "Frame 8 — welcome, no folder open").
///
/// WIRED: `lib/views/layout/common/photo_viewport.dart` switches the empty
/// state on the selected layout theme and returns this widget for the `paper`
/// case. Round 4 changed that switch from the `activeLayoutTheme` constant to
/// `AppState.layoutThemeId`, so the welcome screen now follows the user's
/// persisted theme. The switch is exhaustive: a new theme cannot compile
/// until it declares a welcome screen.
///
/// Structural rule carried from the mockup verbatim: NOTHING shares a row
/// with the Open Folder button. A centred row centres the row, not the
/// button inside it, which would push the button off the axis by half the
/// width of whatever shares its line — the exact defect the mockup's own
/// NOTES.md records being caught and fixed in the `gallery` theme's first
/// version of this screen. The keyboard-shortcut hint therefore lives on its
/// own centred line below the button, not beside it.
class PaperEmptyState extends StatelessWidget {
  const PaperEmptyState({super.key});

  static const Key mountKey = Key('paperEmptyMount');
  static const Key buttonKey = Key('paperEmptyOpenFolder');
  static const Key hintKey = Key('paperEmptyDropHint');

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final palette = PaperPalette.of(context);
    final windowSize = MediaQuery.sizeOf(context);
    // The chrome scale does not depend on the input kind.
    final scale = sizeClassFor(
      windowSize.width,
      windowSize.height,
      InputKind.pointer,
    ).chromeScale;

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Empty mount at the photo's own 3:2 (mockup `.mount`, 432x288).
          Container(
            key: mountKey,
            width: PaperGeometryTokens.welcomeMountWidth * scale,
            height: PaperGeometryTokens.welcomeMountHeight * scale,
            decoration: BoxDecoration(
              color: colors.surface,
              boxShadow: [
                BoxShadow(
                  color: const Color(0x38000000),
                  blurRadius: 34 * scale,
                  offset: Offset(0, 12 * scale),
                ),
              ],
            ),
            child: Padding(
              padding: EdgeInsets.all(
                PaperGeometryTokens.welcomeMountInnerPadding * scale,
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.all(
                    color: colors.outlineVariant,
                    style: BorderStyle.solid,
                  ),
                ),
              ),
            ),
          ),
          SizedBox(height: PaperGeometryTokens.welcomeTitleTopGap * scale),
          Text(
            'No folder open',
            style: TextStyle(
              fontFamily: 'serif',
              fontSize: PaperGeometryTokens.welcomeTitleFontSize * scale,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
            ),
          ),
          SizedBox(height: PaperGeometryTokens.welcomeBodyTopGap * scale),
          SizedBox(
            width: PaperGeometryTokens.welcomeBodyWidth * scale,
            child: Text(
              'Open a folder of RAW or JPEG files to browse it, star the '
              'keepers, mark the rejects, then copy or move what you kept.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: PaperGeometryTokens.welcomeBodyFontSize * scale,
                height: PaperGeometryTokens.welcomeBodyLineHeight,
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
          Container(
            width: PaperGeometryTokens.welcomeRuleWidth * scale,
            height: PaperGeometryTokens.ruleHeight * scale,
            margin: EdgeInsets.symmetric(
              vertical: PaperGeometryTokens.welcomeRuleVerticalMargin * scale,
            ),
            color: colors.outlineVariant,
          ),
          // Alone on its own row — the structural rule above.
          FilledButton.icon(
            key: buttonKey,
            onPressed: () => context.read<AppState>().openFolder(),
            style: FilledButton.styleFrom(
              backgroundColor: colors.primary,
              foregroundColor: palette.accentInk,
            ),
            icon: Icon(Icons.folder_open, size: 16 * scale),
            label: Text(
              'Open Folder',
              style: TextStyle(fontSize: _buttonLabelFontSize * scale),
            ),
          ),
          SizedBox(height: PaperGeometryTokens.welcomeHintTopGap * scale),
          // The keyboard shortcut, on its own centred line — never sharing a
          // row with the button (see class doc).
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '⌘O',
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
                TextSpan(
                  text: ' or drop a folder onto the window',
                  style: TextStyle(color: palette.textFaint),
                ),
              ],
            ),
            key: hintKey,
            style: TextStyle(
              fontSize: PaperGeometryTokens.welcomeHintFontSize * scale,
              letterSpacing: 0.5 * scale,
            ),
          ),
        ],
      ),
    );
  }
}

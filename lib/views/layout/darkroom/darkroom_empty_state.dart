import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import '../common/adaptive_geometry.dart';
import 'darkroom_geometry.dart';
import 'darkroom_palette.dart';

/// The Material button label size the welcome button keeps at scale 1.
const double _buttonLabelFontSize = 14.0;

/// The `darkroom` theme's welcome screen (mockup frame 6, NOTES.md "Frame 6 —
/// welcome / no folder open"): an empty mount at the photo's own 3:2, kicker /
/// headline / sentence / hairline / Open Folder button / drop hint all on one
/// centred vertical axis.
///
/// Wired into `PhotoViewport`'s empty-state branch
/// (`lib/views/layout/common/photo_viewport.dart:100`) for
/// `LayoutThemeId.darkroom`.
class DarkroomEmptyState extends StatelessWidget {
  const DarkroomEmptyState({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = DarkroomPalette.of(context);
    final colors = Theme.of(context).colorScheme;
    final windowSize = MediaQuery.sizeOf(context);
    // The chrome scale does not depend on the input kind.
    final scale = sizeClassFor(
      windowSize.width,
      windowSize.height,
      InputKind.pointer,
    ).chromeScale;
    return Center(
      child: Column(
        key: const ValueKey<String>('darkroom-welcome'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Empty mount at the photo's own 3:2 (432x288 in the mockup).
          Container(
            key: const ValueKey<String>('darkroom-welcome-mount'),
            width: DarkroomGeometryTokens.welcomeMountWidth * scale,
            height: DarkroomGeometryTokens.welcomeMountHeight * scale,
            decoration: BoxDecoration(
              color: palette.stage,
              border: Border.all(color: colors.outline, width: scale),
            ),
          ),
          SizedBox(
            height: DarkroomGeometryTokens.welcomeMountToKickerGap * scale,
          ),
          Text(
            'DARKROOM',
            style: TextStyle(
              fontSize: 11 * scale,
              letterSpacing: 0.14 * 11 * scale,
              fontWeight: FontWeight.w600,
              color: palette.textFaint,
            ),
          ),
          SizedBox(
            height: DarkroomGeometryTokens.welcomeKickerToHeadlineGap * scale,
          ),
          Text(
            'Open a folder to begin',
            style: TextStyle(
              fontSize: 20 * scale,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
            ),
          ),
          SizedBox(
            height: DarkroomGeometryTokens.welcomeHeadlineToSentenceGap * scale,
          ),
          Text(
            'Your photos, one at a time, nothing else on screen.',
            style: TextStyle(fontSize: 13 * scale, color: colors.onSurfaceVariant),
          ),
          SizedBox(
            height: DarkroomGeometryTokens.welcomeSentenceToDividerGap * scale,
          ),
          SizedBox(
            width: DarkroomGeometryTokens.welcomeDividerWidth * scale,
            child: Divider(color: colors.outlineVariant),
          ),
          SizedBox(
            height: DarkroomGeometryTokens.welcomeDividerToButtonGap * scale,
          ),
          // Single-child row: the button must never share a Row with the
          // shortcut hint (the gallery off-axis defect NOTES.md warns
          // against — "centring a row centres the ROW").
          ElevatedButton(
            key: const ValueKey<String>('darkroom-welcome-open'),
            onPressed: () => context.read<AppState>().openFolder(),
            style: ElevatedButton.styleFrom(
              backgroundColor: colors.primary,
              foregroundColor: palette.onAccent,
            ),
            child: Text(
              'Open Folder',
              style: TextStyle(fontSize: _buttonLabelFontSize * scale),
            ),
          ),
          SizedBox(height: DarkroomGeometryTokens.welcomeButtonToHintGap * scale),
          Text(
            'or drop a folder onto the window',
            style: TextStyle(fontSize: 11 * scale, color: palette.textFaint),
          ),
        ],
      ),
    );
  }
}

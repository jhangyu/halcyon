import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import '../common/adaptive_geometry.dart';
import 'darkroom_geometry.dart';
import 'darkroom_palette.dart';

/// The `darkroom` theme's mobile welcome frame (`.mwel`), the
/// user-approved-2026-09-02 redesign referenced in the round-3 contract —
/// NOT the earlier rejected `.mempty` solid-accent button.
///
/// Per `c2-mobile-{light,dark}.html:249-268` and its own changelog comment
/// (lines ~210-245): mount at the photo's 3:2 (300x200 on a 390 phone),
/// kicker / headline / sentence / hairline / button on one centred axis, and
/// the button takes its GEOMETRY from `.vb` (44px tall, 8px radius, 8px gap,
/// 18px icon) and its COLOUR from the "this one is live" idiom
/// (`--accent-wash` fill, 1px `--accent` border) — never a solid accent fill.
/// Copy drops the desktop's "or drop a folder onto the window" line: a phone
/// has no window and no folder drag-and-drop.
class DarkroomMobileEmptyState extends StatelessWidget {
  const DarkroomMobileEmptyState({super.key});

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
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: DarkroomGeometryTokens.mobileWelcomePaddingHorizontal * scale,
        ),
        child: Column(
          key: const ValueKey<String>('darkroom-mobile-welcome'),
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              key: const ValueKey<String>('darkroom-mobile-welcome-mount'),
              width: DarkroomGeometryTokens.mobileWelcomeMountWidth * scale,
              height: DarkroomGeometryTokens.mobileWelcomeMountHeight * scale,
              decoration: BoxDecoration(
                color: palette.stage,
                border: Border.all(color: colors.outline, width: scale),
              ),
            ),
            SizedBox(
              height: DarkroomGeometryTokens.mobileWelcomeMountToKickerGap * scale,
            ),
            Text(
              'Halcyon',
              style: TextStyle(
                fontSize: 9 * scale,
                letterSpacing: 0.22 * 9 * scale,
                color: palette.textFaint,
              ),
            ),
            SizedBox(
              height: DarkroomGeometryTokens.mobileWelcomeKickerToHeadlineGap * scale,
            ),
            Text(
              'No folder open',
              style: TextStyle(
                fontSize: 18 * scale,
                fontWeight: FontWeight.w500,
                color: colors.onSurface,
              ),
            ),
            SizedBox(
              height: DarkroomGeometryTokens.mobileWelcomeHeadlineToSentenceGap * scale,
            ),
            Text(
              'Open a folder of RAW or JPEG files to browse it, star the '
              'keepers, mark the rejects, then copy or move what you kept.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12 * scale,
                height: 1.6,
                color: colors.onSurfaceVariant,
              ),
            ),
            SizedBox(
              height: DarkroomGeometryTokens.mobileWelcomeSentenceToDividerGap * scale,
            ),
            SizedBox(
              width: DarkroomGeometryTokens.mobileWelcomeDividerWidth * scale,
              child: Divider(color: colors.outlineVariant),
            ),
            SizedBox(
              height: DarkroomGeometryTokens.mobileWelcomeDividerToButtonGap * scale,
            ),
            // Single-child act row — never shares a row with a shortcut hint.
            ElevatedButton(
              key: const ValueKey<String>('darkroom-mobile-welcome-open'),
              onPressed: () => context.read<AppState>().openFolder(),
              style: ElevatedButton.styleFrom(
                backgroundColor: palette.accentWash,
                foregroundColor: colors.onSurface,
                side: BorderSide(color: colors.primary),
                elevation: 0,
                minimumSize: Size(
                  0,
                  DarkroomGeometryTokens.mobileWelcomeButtonMinimumHeight * scale,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(
                    DarkroomGeometryTokens.mobileWelcomeButtonRadius * scale,
                  ),
                ),
              ),
              child: Text(
                'Open Folder',
                style: TextStyle(
                  fontSize: 12.5 * scale,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

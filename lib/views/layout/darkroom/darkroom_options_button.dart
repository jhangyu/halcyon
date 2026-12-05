import 'package:material_ui/material_ui.dart';

import '../../settings_dialog.dart';
import 'darkroom_column.dart';

/// The mockup's column-footer gear (`c2-desktop-dark.html:443-445`).
///
/// It is a SECOND entry point to the same dialog the actions menu's `Options…`
/// row already opens (`app_actions_menu.dart:79-81`) — no new state, no new
/// behaviour. It fills a square of [size], the layout's button size
/// (`columnFooter.options` region).
///
/// [onPressed] exists so widget tests can drive the button without a
/// `Provider` scope; production builds pass nothing and get [openSettings].
class DarkroomOptionsButton extends StatelessWidget {
  const DarkroomOptionsButton({super.key, required this.size, this.onPressed});

  final double size;
  final VoidCallback? onPressed;

  static void openSettings(BuildContext context) {
    showDialog<void>(context: context, builder: (ctx) => SettingsDialog());
  }

  @override
  Widget build(BuildContext context) {
    return DarkroomRailButton(
      key: const ValueKey<String>('darkroom-rail-options'),
      icon: Icons.settings_outlined,
      tooltip: 'Options',
      onPressed: onPressed ?? () => openSettings(context),
      size: size,
    );
  }
}

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../../services/platform/gpu_choice_channel.dart';
import '../theme_tokens.dart';
import 'settings_primitives.dart';
import 'settings_section_label.dart';

/// GPU switch (Windows and Linux). The engine GPU is fixed when the app
/// starts, so picking another GPU saves it and relaunches the app.
class GpuChoiceSection extends StatefulWidget {
  const GpuChoiceSection({super.key});

  @override
  State<GpuChoiceSection> createState() => _GpuChoiceSectionState();
}

class _GpuChoiceSectionState extends State<GpuChoiceSection> {
  final Future<GpuChoiceState> _state = GpuChoiceChannel.loadState();
  String? _relaunchError;

  static const int _bytesPerGibibyte = 1024 * 1024 * 1024;

  @override
  Widget build(BuildContext context) {
    final t = HalcyonTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        settingsSectionLabel(t, 'GPU'),
        settingsBlock(
          t,
          FutureBuilder<GpuChoiceState>(
            future: _state,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return settingsCaption(t, 'GPU list unavailable: ${snapshot.error}');
              }
              final state = snapshot.data;
              if (state == null) return settingsCaption(t, 'Reading GPUs…');
              return _choices(context, t, state);
            },
          ),
        ),
      ],
    );
  }

  Widget _choices(BuildContext context, HalcyonTokens t, GpuChoiceState state) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final adapter in state.adapters) ...[
          settingsSelectable(
            t,
            key: Key('gpuChoice.${adapter.id}'),
            selected: adapter.id == state.chosenId,
            onTap: adapter.id == state.chosenId
                ? () {}
                : () => _confirmRelaunch(context, adapter),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Text(
                '${adapter.name} · ${_memoryText(adapter)}',
                style: TextStyle(fontSize: 12, color: t.text),
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
        settingsCaption(
          t,
          state.chosenId == null
              ? 'Using the system default GPU. Picking a GPU restarts Halcyon.'
              : 'Picking another GPU restarts Halcyon.',
        ),
        for (final warning in state.warnings) settingsCaption(t, warning),
        if (_relaunchError != null) settingsCaption(t, _relaunchError!),
      ],
    );
  }

  String _memoryText(GpuAdapterInfo adapter) {
    final bytes = adapter.dedicatedVideoMemoryBytes;
    if (bytes == null) return 'video memory not reported';
    return '${(bytes / _bytesPerGibibyte).toStringAsFixed(1)} GiB video memory';
  }

  Future<void> _confirmRelaunch(BuildContext context, GpuAdapterInfo adapter) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text('Restart Halcyon now to use ${adapter.name}?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const Key('gpuChoice.restart'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Restart'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await GpuChoiceChannel.relaunchWithGpu(adapter.id);
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _relaunchError = 'Restart failed: ${error.message}');
      }
    }
  }
}

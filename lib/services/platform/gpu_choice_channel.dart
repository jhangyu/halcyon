import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// One GPU the runner can start the Flutter engine on.
class GpuAdapterInfo {
  const GpuAdapterInfo({
    required this.id,
    required this.name,
    required this.dedicatedVideoMemoryBytes,
  });

  /// Windows: adapter LUID (16 hex digits). Linux: PCI slot.
  final String id;
  final String name;

  /// Null when the driver does not report it (Linux, non-amdgpu drivers).
  final int? dedicatedVideoMemoryBytes;
}

/// The runner's GPU choice and the GPU the engine actually runs on.
///
/// Wire shape: windows/runner/halcyon_channels.cpp GpuStateValue and
/// linux/runner/halcyon_channels.cc gpu_state_value.
class GpuChoiceState {
  const GpuChoiceState({
    required this.adapters,
    required this.chosenId,
    required this.engineId,
    required this.engineName,
    required this.savedMissingName,
    required this.error,
  });

  factory GpuChoiceState.fromWire(Map<Object?, Object?> wire) {
    return GpuChoiceState(
      adapters: [
        for (final adapter
            in (wire['adapters']! as List<Object?>)
                .cast<Map<Object?, Object?>>())
          GpuAdapterInfo(
            id: adapter['id']! as String,
            name: adapter['name']! as String,
            dedicatedVideoMemoryBytes:
                adapter['dedicatedVideoMemoryBytes'] as int?,
          ),
      ],
      chosenId: wire['chosenId'] as String?,
      engineId: wire['engineId'] as String?,
      engineName: wire['engineName'] as String?,
      savedMissingName: wire['savedMissingName'] as String?,
      error: wire['error'] as String?,
    );
  }

  final List<GpuAdapterInfo> adapters;

  /// Null on Linux when no GPU was saved: the system default GPU is used.
  final String? chosenId;

  /// Null where the engine cannot report its adapter (Linux).
  final String? engineId;
  final String? engineName;
  final String? savedMissingName;
  final String? error;

  String? nameOf(String? id) {
    for (final adapter in adapters) {
      if (adapter.id == id) return adapter.name;
    }
    return null;
  }

  /// Warnings to show the user; empty when the engine is on the chosen GPU.
  /// The decoder always follows the engine's GPU, so decoding continues in
  /// every case listed here.
  List<String> get warnings {
    final chosenName = nameOf(chosenId);
    return [
      if (error != null) 'GPU 選擇失敗：$error',
      if (savedMissingName != null)
        '已儲存的 GPU「$savedMissingName」不存在，'
            '改用「${chosenName ?? '系統預設 GPU'}」',
      if (engineId != null && chosenId != null && engineId != chosenId)
        '所選 GPU「$chosenName」無法供 Flutter 引擎使用；'
            '引擎與解碼改在「${engineName ?? engineId}」上執行',
    ];
  }
}

/// `halcyon/gpu`: GPU list, choice and relaunch. Windows and Linux only;
/// macOS and Android have one GPU, so the switch is hidden there.
class GpuChoiceChannel {
  static const MethodChannel _channel = MethodChannel('halcyon/gpu');

  static bool get supported => Platform.isWindows || Platform.isLinux;

  static Future<GpuChoiceState> loadState() async {
    final wire = await _channel.invokeMethod<Map<Object?, Object?>>('gpuState');
    return GpuChoiceState.fromWire(wire!);
  }

  /// Saves [id] and starts a new app instance on it; this instance quits.
  static Future<void> relaunchWithGpu(String id) =>
      _channel.invokeMethod<void>('relaunchWithGpu', {'id': id});
}

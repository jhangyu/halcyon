#ifndef RUNNER_HALCYON_CHANNELS_H_
#define RUNNER_HALCYON_CHANNELS_H_

#include <flutter_linux/flutter_linux.h>

#include "gpu_choice.h"

G_BEGIN_DECLS

// Halcyon's Linux native bridges. Mirrors macos/Runner/AppDelegate.swift and
// windows/runner/halcyon_channels.cpp: the channels are owned by the runner,
// not registered as a Flutter plugin.
//
// COMPILE/RUNTIME STATUS: compiled by the `linux` leg of
// .github/workflows/ci.yml on every change. Runtime behaviour (Trash,
// and "Open With") is verified manually; see
// docs/logs/2026-09-12/wi1-linux-runbook.md.
typedef struct _HalcyonChannels HalcyonChannels;

// Registers halcyon/trash (handler) and halcyon/open_with (push-only) on
// `messenger`.
// halcyon/gpu (gpu_choice_channel.dart) reads `gpu_choice`, which the caller
// keeps alive longer than the channels.
// halcyon/window (window_geometry_service.dart) reads and sets `window`'s
// frame and shows it; `window` must outlive the channels.
HalcyonChannels* halcyon_channels_new(FlBinaryMessenger* messenger,
                                      const HalcyonGpuChoice* gpu_choice,
                                      GtkWindow* window);

// Pushes `path` to Dart on halcyon/open_with as method `openFile` with a bare
// String argument (open_with_channel.dart:36-38).
void halcyon_channels_push_open_file(HalcyonChannels* self,
                                     const gchar* path);

void halcyon_channels_free(HalcyonChannels* self);

G_END_DECLS

#endif  // RUNNER_HALCYON_CHANNELS_H_

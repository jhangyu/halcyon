#ifndef RUNNER_GPU_CHOICE_H_
#define RUNNER_GPU_CHOICE_H_

#include <glib.h>

G_BEGIN_DECLS

// GPU choice for the Flutter engine on Linux (Windows counterpart:
// windows/runner/gpu_choice.h).
//
// The Linux embedder has no GPU selection API, so a saved choice is applied
// through the driver environment before GTK/EGL start: Mesa reads DRI_PRIME,
// the NVIDIA driver reads __NV_PRIME_RENDER_OFFLOAD and
// __GLX_VENDOR_LIBRARY_NAME. They act only at process start, so switching
// relaunches the app. Runtime effect on the engine is unverified (no
// multi-GPU Linux machine tested).
//
// No saved choice = the system default GPU: dedicated video memory is not
// readable for every driver from sysfs (amdgpu exposes mem_info_vram_total;
// NVIDIA and i915 do not), so "largest dedicated memory" cannot be ranked.

typedef struct {
  gchar* identifier;  // PCI slot, e.g. "0000:01:00.0"
  gchar* name;        // vendor name and PCI device id
  guint vendor_identifier;
  // amdgpu's mem_info_vram_total; -1 when the driver does not report it.
  gint64 dedicated_video_memory_bytes;
} HalcyonGpu;

typedef struct {
  GPtrArray* gpus;  // HalcyonGpu*, from /sys/class/drm/card*/device
  gint chosen_index;  // into |gpus|; -1 = system default
  gchar* saved_missing_name;  // saved GPU no longer present, else NULL
} HalcyonGpuChoice;

// Enumerates GPUs, reads the saved choice and exports the matching driver
// environment variables. Must run before GTK initialises.
HalcyonGpuChoice* halcyon_gpu_choice_resolve_and_apply(void);

// Persists |gpu| and starts a new instance of this executable with the same
// arguments. Returns NULL on success, else a newly allocated reason.
gchar* halcyon_gpu_choice_save_and_relaunch(const HalcyonGpu* gpu);

void halcyon_gpu_choice_free(HalcyonGpuChoice* choice);

G_END_DECLS

#endif  // RUNNER_GPU_CHOICE_H_

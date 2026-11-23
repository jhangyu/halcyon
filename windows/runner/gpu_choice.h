// GPU choice for the Flutter engine (and so for the Ceyx decoder, which
// follows the engine's adapter LUID).
//
// The engine GPU is fixed when the engine starts, and Flutter's only control
// is a power preference (DartProject::set_gpu_preference). Flutter resolves
// that preference to the adapter at index 0 of
// IDXGIFactory6::EnumAdapterByGpuPreference (flutter 3.50.1
// shell/platform/windows/egl/manager.cc:449-487); this file computes the same
// two adapters and picks the preference that lands on the chosen GPU.
//
// Default ("auto") = the hardware adapter with the largest
// DXGI_ADAPTER_DESC1.DedicatedVideoMemory (user ruling 2026-11-24). A saved
// choice is one file under %LOCALAPPDATA%\Halcyon, written by the settings UI
// through the halcyon/gpu channel; the app relaunches to apply it.

#ifndef RUNNER_GPU_CHOICE_H_
#define RUNNER_GPU_CHOICE_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_engine.h>

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace halcyon {

struct GpuAdapter {
  std::string name;  // UTF-8 DXGI_ADAPTER_DESC1.Description
  std::string identifier;  // adapter LUID as 16 hex digits (HighPart, LowPart)
  uint64_t dedicated_video_memory_bytes = 0;
  uint32_t vendor_identifier = 0;
  uint32_t device_identifier = 0;
};

struct GpuChoice {
  std::vector<GpuAdapter> adapters;  // hardware adapters only
  std::optional<size_t> chosen_index;  // into |adapters|; empty = none found
  flutter::GpuPreference preference = flutter::GpuPreference::NoPreference;
  std::string high_performance_first_identifier;  // Flutter's HighPerformance
  std::string minimum_power_first_identifier;     // Flutter's LowPower
  std::string saved_missing_name;  // saved GPU no longer present, else empty
  std::string error;  // enumeration failure, else empty
  // Adapter the engine actually renders with (RecordEngineAdapter).
  std::string engine_identifier;
  std::string engine_name;
  std::string engine_error;  // engine adapter unreadable, else empty
};

// Enumerates adapters, applies the saved choice (or auto) and maps it onto a
// Flutter GPU preference. Never throws; failures land in GpuChoice::error.
GpuChoice ResolveGpuChoice();

// Fills the engine_* fields of |choice| from the running |engine|.
void RecordEngineAdapter(flutter::FlutterEngine& engine, GpuChoice& choice);

// Persists |adapter| as the saved choice. Returns an empty string on success,
// else the reason.
std::string SaveGpuChoice(const GpuAdapter& adapter);

// Starts a new instance of this executable with the same command line.
// Returns an empty string on success, else the reason.
std::string RelaunchSelf();

// Writes |choice| as text to |utf8_path| (the --list-gpus console check).
// Returns false when the file cannot be written.
bool WriteGpuChoiceReport(const GpuChoice& choice, const std::string& utf8_path);

}  // namespace halcyon

#endif  // RUNNER_GPU_CHOICE_H_

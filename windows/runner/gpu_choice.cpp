#include "gpu_choice.h"

// windows.h after the Flutter headers; see halcyon_channels.cpp.
#include <windows.h>
#include <dxgi1_6.h>
#include <shlobj.h>
#include <wrl/client.h>

#include <cstdio>
#include <fstream>
#include <sstream>

#include "utils.h"

namespace halcyon {
namespace {

using Microsoft::WRL::ComPtr;

// Folder and file of the saved choice, under %LOCALAPPDATA%.
constexpr wchar_t kChoiceFolderName[] = L"Halcyon";
constexpr wchar_t kChoiceFileName[] = L"gpu_choice.txt";

std::string HexText(uint64_t value, int digits) {
  char text[17] = {};
  std::snprintf(text, sizeof(text), "%0*llx", digits,
                static_cast<unsigned long long>(value));
  return text;
}

std::string LuidIdentifier(const LUID& luid) {
  return HexText((static_cast<uint64_t>(static_cast<uint32_t>(luid.HighPart))
                  << 32) |
                     luid.LowPart,
                 16);
}

std::wstring Utf16FromUtf8(const std::string& text) {
  const int length = ::MultiByteToWideChar(
      CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
  if (length <= 0) {
    return std::wstring();
  }
  std::wstring wide(static_cast<size_t>(length), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                        wide.data(), length);
  return wide;
}

// Empty when %LOCALAPPDATA% cannot be resolved.
std::wstring ChoiceFolderPath() {
  PWSTR local_application_data = nullptr;
  if (FAILED(::SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr,
                                    &local_application_data))) {
    return std::wstring();
  }
  std::wstring folder =
      std::wstring(local_application_data) + L"\\" + kChoiceFolderName;
  ::CoTaskMemFree(local_application_data);
  return folder;
}

// Identifier of the adapter at index 0 for |preference|, the adapter Flutter
// asks ANGLE for. Empty on failure.
std::string FirstAdapterIdentifier(IDXGIFactory6* factory,
                                   DXGI_GPU_PREFERENCE preference) {
  ComPtr<IDXGIAdapter1> adapter;
  if (FAILED(factory->EnumAdapterByGpuPreference(0, preference,
                                                 IID_PPV_ARGS(&adapter)))) {
    return std::string();
  }
  DXGI_ADAPTER_DESC1 description = {};
  if (FAILED(adapter->GetDesc1(&description))) {
    return std::string();
  }
  return LuidIdentifier(description.AdapterLuid);
}

struct SavedChoice {
  std::string identifier;
  uint32_t vendor_identifier = 0;
  uint32_t device_identifier = 0;
  std::string name;
};

// File format: line 1 "<luid hex> <vendor hex> <device hex>", line 2 the name.
std::optional<SavedChoice> ReadSavedChoice() {
  const std::wstring folder = ChoiceFolderPath();
  if (folder.empty()) {
    return std::nullopt;
  }
  std::ifstream file(folder + L"\\" + kChoiceFileName);
  if (!file) {
    return std::nullopt;
  }
  SavedChoice saved;
  std::string first_line;
  std::getline(file, first_line);
  std::istringstream fields(first_line);
  fields >> saved.identifier >> std::hex >> saved.vendor_identifier >>
      saved.device_identifier;
  if (!fields || saved.identifier.empty()) {
    return std::nullopt;
  }
  std::getline(file, saved.name);
  return saved;
}

}  // namespace

GpuChoice ResolveGpuChoice() {
  GpuChoice choice;
  ComPtr<IDXGIFactory6> factory;
  if (FAILED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) {
    choice.error = "IDXGIFactory6 is not available (Windows 10 1803 or later "
                   "is required to choose a GPU)";
    return choice;
  }
  ComPtr<IDXGIAdapter1> adapter;
  for (UINT index = 0;
       factory->EnumAdapters1(index, &adapter) != DXGI_ERROR_NOT_FOUND;
       ++index) {
    DXGI_ADAPTER_DESC1 description = {};
    if (FAILED(adapter->GetDesc1(&description)) ||
        (description.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0) {
      continue;
    }
    GpuAdapter entry;
    entry.name = Utf8FromUtf16(description.Description);
    entry.identifier = LuidIdentifier(description.AdapterLuid);
    entry.dedicated_video_memory_bytes = description.DedicatedVideoMemory;
    entry.vendor_identifier = description.VendorId;
    entry.device_identifier = description.DeviceId;
    choice.adapters.push_back(entry);
  }
  choice.high_performance_first_identifier =
      FirstAdapterIdentifier(factory.Get(), DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE);
  choice.minimum_power_first_identifier =
      FirstAdapterIdentifier(factory.Get(), DXGI_GPU_PREFERENCE_MINIMUM_POWER);
  if (choice.adapters.empty()) {
    choice.error = "DXGI reports no hardware GPU";
    return choice;
  }

  if (const std::optional<SavedChoice> saved = ReadSavedChoice()) {
    // LUIDs can change across reboots, so a stale LUID falls back to the
    // same vendor and device.
    for (size_t index = 0; index < choice.adapters.size(); ++index) {
      if (choice.adapters[index].identifier == saved->identifier) {
        choice.chosen_index = index;
      }
    }
    for (size_t index = 0;
         !choice.chosen_index && index < choice.adapters.size(); ++index) {
      const GpuAdapter& candidate = choice.adapters[index];
      if (candidate.vendor_identifier == saved->vendor_identifier &&
          candidate.device_identifier == saved->device_identifier) {
        choice.chosen_index = index;
      }
    }
    if (!choice.chosen_index) {
      choice.saved_missing_name = saved->name;
    }
  }
  if (!choice.chosen_index) {
    size_t largest = 0;
    for (size_t index = 1; index < choice.adapters.size(); ++index) {
      if (choice.adapters[index].dedicated_video_memory_bytes >
          choice.adapters[largest].dedicated_video_memory_bytes) {
        largest = index;
      }
    }
    choice.chosen_index = largest;
  }

  // Neither preference reaching the chosen GPU (three or more GPUs, or an OS
  // override) keeps HighPerformance; the engine adapter check in
  // halcyon_channels.cpp then reports the mismatch by name.
  const std::string& chosen = choice.adapters[*choice.chosen_index].identifier;
  choice.preference = chosen == choice.minimum_power_first_identifier &&
                              chosen != choice.high_performance_first_identifier
                          ? flutter::GpuPreference::LowPowerPreference
                          : flutter::GpuPreference::HighPerformancePreference;
  return choice;
}

void RecordEngineAdapter(flutter::FlutterEngine& engine, GpuChoice& choice) {
  ComPtr<IDXGIAdapter> adapter;
  if (!engine.GetGraphicsAdapter(adapter.GetAddressOf())) {
    choice.engine_error = "the Flutter engine did not report its adapter";
    return;
  }
  DXGI_ADAPTER_DESC description = {};
  if (FAILED(adapter->GetDesc(&description))) {
    choice.engine_error = "IDXGIAdapter::GetDesc failed for the engine adapter";
    return;
  }
  choice.engine_identifier = LuidIdentifier(description.AdapterLuid);
  choice.engine_name = Utf8FromUtf16(description.Description);
}

std::string SaveGpuChoice(const GpuAdapter& adapter) {
  const std::wstring folder = ChoiceFolderPath();
  if (folder.empty()) {
    return "cannot resolve %LOCALAPPDATA%";
  }
  ::CreateDirectoryW(folder.c_str(), nullptr);
  const std::wstring path = folder + L"\\" + kChoiceFileName;
  std::ofstream file(path, std::ios::trunc);
  file << adapter.identifier << ' ' << HexText(adapter.vendor_identifier, 4)
       << ' ' << HexText(adapter.device_identifier, 4) << '\n'
       << adapter.name << '\n';
  file.close();
  if (!file) {
    return "cannot write " + Utf8FromUtf16(path.c_str());
  }
  return std::string();
}

std::string RelaunchSelf() {
  wchar_t executable_path[MAX_PATH] = {};
  const DWORD length =
      ::GetModuleFileNameW(nullptr, executable_path, MAX_PATH);
  if (length == 0 || length == MAX_PATH) {
    return "cannot read the executable path";
  }
  // CreateProcessW may modify the command-line buffer, so it gets a copy.
  std::wstring command_line = ::GetCommandLineW();
  STARTUPINFOW startup_information = {};
  startup_information.cb = sizeof(startup_information);
  PROCESS_INFORMATION process_information = {};
  if (!::CreateProcessW(executable_path, command_line.data(), nullptr, nullptr,
                        FALSE, 0, nullptr, nullptr, &startup_information,
                        &process_information)) {
    return "CreateProcessW failed with error " +
           std::to_string(::GetLastError());
  }
  ::CloseHandle(process_information.hThread);
  ::CloseHandle(process_information.hProcess);
  return std::string();
}

bool WriteGpuChoiceReport(const GpuChoice& choice,
                          const std::string& utf8_path) {
  std::ofstream file(Utf16FromUtf8(utf8_path), std::ios::trunc);
  for (const GpuAdapter& adapter : choice.adapters) {
    file << "adapter luid=" << adapter.identifier
         << " dedicated_video_memory_bytes="
         << adapter.dedicated_video_memory_bytes
         << " vendor=" << HexText(adapter.vendor_identifier, 4)
         << " device=" << HexText(adapter.device_identifier, 4)
         << " name=" << adapter.name << '\n';
  }
  file << "high_performance_first luid="
       << choice.high_performance_first_identifier << '\n'
       << "minimum_power_first luid=" << choice.minimum_power_first_identifier
       << '\n'
       << "chosen luid="
       << (choice.chosen_index ? choice.adapters[*choice.chosen_index].identifier
                               : std::string("none"))
       << '\n'
       << "preference="
       << (choice.preference == flutter::GpuPreference::LowPowerPreference
               ? "low_power"
               : choice.preference ==
                         flutter::GpuPreference::HighPerformancePreference
                     ? "high_performance"
                     : "none")
       << '\n'
       << "saved_missing_name=" << choice.saved_missing_name << '\n'
       << "error=" << choice.error << '\n';
  file.close();
  return static_cast<bool>(file);
}

}  // namespace halcyon

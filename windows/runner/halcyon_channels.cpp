// MethodChannel registration for Halcyon's Windows native bridges.
//
// COMPILE STATUS: compiled by the `windows` leg of .github/workflows/ci.yml on
// every change (and by .github/workflows/release.yml at release tags). Last
// verified green: run 34673442889, 2026-09-12 -- see
// docs/logs/2026-09-12/wi3-windows-compile-history.md.
//
// RUNTIME STATUS: NEVER RUN ON WINDOWS. CI is compile-only by project decree,
// so nothing here has executed. Runtime behaviour is proved manually; see
// docs/logs/2026-08-21/windows-verification-runbook.md. Do not report these
// bridges as working on the strength of a green build.
//
// Channel names, method names, argument keys and result shapes here must match
// the Dart side byte for byte. A mismatched string does not raise an error --
// it silently makes the feature dead -- so each one is cited against its Dart
// definition below.

#include "halcyon_native.h"

#include <flutter/standard_method_codec.h>

// windows.h is included after the Flutter headers on purpose: it defines a
// pile of unprefixed macros (CreateFile, GetObject, ...) that can rewrite
// identifiers inside any header parsed after it.
#include <windows.h>

#include <utility>
#include <variant>

namespace halcyon {
namespace {

using flutter::EncodableMap;
using flutter::EncodableValue;

const EncodableValue* ValueFor(const EncodableMap& map, const char* key) {
  const auto entry = map.find(EncodableValue(std::string(key)));
  return entry == map.end() ? nullptr : &entry->second;
}

std::string StringArgument(const EncodableMap& map,
                           const char* key,
                           const std::string& fallback) {
  if (const EncodableValue* value = ValueFor(map, key)) {
    if (const auto* text = std::get_if<std::string>(value)) {
      return *text;
    }
  }
  return fallback;
}

// gpu_choice_channel.dart GpuChoiceState.fromWire reads these keys.
EncodableValue GpuStateValue(const GpuChoice& choice) {
  flutter::EncodableList adapters;
  for (const GpuAdapter& adapter : choice.adapters) {
    adapters.push_back(EncodableValue(EncodableMap{
        {EncodableValue("id"), EncodableValue(adapter.identifier)},
        {EncodableValue("name"), EncodableValue(adapter.name)},
        {EncodableValue("dedicatedVideoMemoryBytes"),
         EncodableValue(
             static_cast<int64_t>(adapter.dedicated_video_memory_bytes))},
    }));
  }
  const auto text_or_null = [](const std::string& text) {
    return text.empty() ? EncodableValue() : EncodableValue(text);
  };
  return EncodableValue(EncodableMap{
      {EncodableValue("adapters"), EncodableValue(adapters)},
      {EncodableValue("chosenId"),
       choice.chosen_index
           ? EncodableValue(choice.adapters[*choice.chosen_index].identifier)
           : EncodableValue()},
      {EncodableValue("engineId"), text_or_null(choice.engine_identifier)},
      {EncodableValue("engineName"), text_or_null(choice.engine_name)},
      {EncodableValue("savedMissingName"),
       text_or_null(choice.saved_missing_name)},
      {EncodableValue("error"),
       text_or_null(choice.error.empty() ? choice.engine_error
                                         : choice.error)},
  });
}

}  // namespace

Channels::Channels(flutter::BinaryMessenger* messenger,
                   const GpuChoice* gpu_choice) {
  const auto& codec = flutter::StandardMethodCodec::GetInstance();

  // trash_service.dart:7 (channel), :11 (method `trashFile` and key `path`).
  trash_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "halcyon/trash", &codec);
  trash_->SetMethodCallHandler(
      [](const flutter::MethodCall<EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        if (call.method_name() != "trashFile") {
          result->NotImplemented();
          return;
        }
        const auto* arguments = std::get_if<EncodableMap>(call.arguments());
        if (arguments == nullptr) {
          result->Error("INVALID_ARGS", "Missing path");
          return;
        }
        const std::string path = StringArgument(*arguments, "path", "");
        if (path.empty()) {
          result->Error("INVALID_ARGS", "Missing path");
          return;
        }
        // Runs inline on the platform thread by requirement, not by accident:
        // IFileOperation is STA-only and the platform thread is the app's STA.
        const TrashResult outcome = TrashFile(path);
        if (!outcome.ok) {
          result->Error(outcome.error_code, outcome.error_message,
                        EncodableValue(path));
          return;
        }
        // trash_service.dart:11 awaits invokeMethod<void>, so a null result.
        result->Success();
      });

  // gpu_choice_channel.dart (channel `halcyon/gpu`, methods `gpuState` and
  // `relaunchWithGpu` with key `id`).
  gpu_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "halcyon/gpu", &codec);
  gpu_->SetMethodCallHandler(
      [gpu_choice](
          const flutter::MethodCall<EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        if (call.method_name() == "gpuState") {
          result->Success(GpuStateValue(*gpu_choice));
          return;
        }
        if (call.method_name() != "relaunchWithGpu") {
          result->NotImplemented();
          return;
        }
        const auto* arguments = std::get_if<EncodableMap>(call.arguments());
        const std::string identifier =
            arguments == nullptr ? std::string()
                                 : StringArgument(*arguments, "id", "");
        const GpuAdapter* adapter = nullptr;
        for (const GpuAdapter& candidate : gpu_choice->adapters) {
          if (candidate.identifier == identifier) {
            adapter = &candidate;
          }
        }
        if (adapter == nullptr) {
          result->Error("UNKNOWN_GPU", "No GPU with id '" + identifier + "'");
          return;
        }
        std::string failure = SaveGpuChoice(*adapter);
        if (failure.empty()) {
          failure = RelaunchSelf();
        }
        if (!failure.empty()) {
          result->Error("RELAUNCH_FAILED", failure);
          return;
        }
        result->Success();
        // The new instance is running; this one ends through the normal
        // message-loop exit in main.cpp.
        ::PostQuitMessage(0);
      });

  // open_with_channel.dart:22 (channel), :28 (method `openFile`). Deliberately
  // has NO method call handler: this channel is push-only, native -> Dart,
  // exactly as on macOS (AppDelegate.swift:80-86).
  open_with_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "halcyon/open_with", &codec);
}

Channels::~Channels() {
  // Handlers are owned by the binary messenger and outlive the channel
  // objects, so they are unregistered explicitly here (see the note on
  // MethodChannel::SetMethodCallHandler). The gpu handler captures the
  // GpuChoice pointer, which dies with FlutterWindow, so leaving it bound
  // would be a use-after-free.
  if (trash_) {
    trash_->SetMethodCallHandler(nullptr);
  }
  if (gpu_) {
    gpu_->SetMethodCallHandler(nullptr);
  }
}

void Channels::PushOpenFile(const std::string& utf8_path) {
  if (utf8_path.empty() || !open_with_) {
    return;
  }
  // open_with_channel.dart:29-30 reads call.arguments as a bare String, not a
  // map, so the argument is sent as a bare string.
  open_with_->InvokeMethod("openFile",
                           std::make_unique<EncodableValue>(utf8_path));
}

std::string FirstExistingFileArgument(
    const std::vector<std::string>& arguments) {
  for (const std::string& argument : arguments) {
    if (argument.empty() || argument.front() == '-') {
      continue;
    }
    const int length = ::MultiByteToWideChar(CP_UTF8, 0, argument.data(),
                                             static_cast<int>(argument.size()),
                                             nullptr, 0);
    if (length <= 0) {
      continue;
    }
    std::wstring wide(static_cast<size_t>(length), L'\0');
    if (::MultiByteToWideChar(CP_UTF8, 0, argument.data(),
                              static_cast<int>(argument.size()), wide.data(),
                              length) <= 0) {
      continue;
    }
    const DWORD attributes = ::GetFileAttributesW(wide.c_str());
    if (attributes != INVALID_FILE_ATTRIBUTES &&
        (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
      return argument;
    }
  }
  return std::string();
}

}  // namespace halcyon

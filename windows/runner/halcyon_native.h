// Halcyon Windows native bridges.
//
// Declares the Recycle Bin bridge and the MethodChannel registration used by
// the Windows runner. The native image pipeline was deleted in M6 (F-04/06/07
// moved to a pure-Dart producer); only Trash and Open With remain native. The
// Dart contracts these must satisfy live in:
//   lib/services/trash_service.dart             (halcyon/trash)
//   lib/services/open_with_channel.dart         (halcyon/open_with)
//
// COMPILE STATUS: this header is compiled into the runner target by way of
// its two includers, halcyon_channels.cpp and halcyon_trash.cpp, both listed
// as sources in windows/runner/CMakeLists.txt and built by the `windows` leg
// of .github/workflows/ci.yml and .github/workflows/release.yml. Last
// verified green: run 34673442889, 2026-09-12 -- see
// docs/logs/2026-09-12/wi3-windows-compile-history.md.
//
// RUNTIME STATUS: NEVER RUN ON WINDOWS. It was written on a macOS host; CI is
// compile-only by project decree, so nothing here has executed. See
// docs/logs/2026-08-21/windows-verification-runbook.md before trusting it.

#ifndef RUNNER_HALCYON_NATIVE_H_
#define RUNNER_HALCYON_NATIVE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "gpu_choice.h"

namespace halcyon {

// Outcome of a Recycle Bin request. Dart only distinguishes success from
// failure (trash_service.dart:9-19), but the code is kept for log fidelity.
struct TrashResult {
  bool ok = false;
  std::string error_code;
  std::string error_message;
};

// Moves |utf8_path| to the Recycle Bin.
//
// MUST be called on a single-threaded-apartment thread: the IFileOperation
// reference page states the interface "can only be applied in a single-threaded
// apartment (STA) situation. It cannot be used for a multithreaded apartment."
// main.cpp initialises the platform thread with COINIT_APARTMENTTHREADED, so
// the platform thread qualifies and this is deliberately not moved to a worker.
TrashResult TrashFile(const std::string& utf8_path);

// Returns the first entry of |arguments| that names an existing file, or an
// empty string. Used to recover the "Open With" / shell-association path that
// Windows appends to the command line.
std::string FirstExistingFileArgument(const std::vector<std::string>& arguments);

// Owns Halcyon's Windows MethodChannels for the lifetime of the engine.
class Channels {
 public:
  // Registers `halcyon/trash`'s handler immediately. `halcyon/open_with` is created but gets
  // NO handler: like macOS (AppDelegate.swift) it is push-only, native -> Dart.
  // `halcyon/gpu` (gpu_choice_channel.dart) reads |gpu_choice|, which the
  // caller owns and keeps alive longer than this object.
  // `halcyon/window` (window_geometry_service.dart) reads and sets |window|'s
  // frame; it must outlive this object.
  Channels(flutter::BinaryMessenger* messenger, const GpuChoice* gpu_choice,
           void* window /* HWND */);
  ~Channels();

  Channels(const Channels&) = delete;
  Channels& operator=(const Channels&) = delete;

  // Sends |utf8_path| to Dart as `openFile`. Safe to call before Dart has
  // registered its handler: Flutter's channel buffers hold a platform -> Dart
  // message until a handler appears, which is the entire reason this channel
  // is push-only (open_with_channel.dart:6-11).
  void PushOpenFile(const std::string& utf8_path);

  // Sends `frameChanged` on `halcyon/window` after a move, resize or state
  // change. Called from the window procedure, i.e. the platform thread.
  void PushWindowFrameChanged();

  // Fills the minimum track size of a WM_GETMINMAXINFO |info| (MINMAXINFO*)
  // from the logical minimum Dart set, in the window's current DPI.
  void ApplyMinimumWindowSize(void* info) const;

 private:
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> trash_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> gpu_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> open_with_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_;

  void* window_handle_ = nullptr;  // HWND
  double minimum_logical_width_ = 0;
  double minimum_logical_height_ = 0;
};

}  // namespace halcyon

#endif  // RUNNER_HALCYON_NATIVE_H_

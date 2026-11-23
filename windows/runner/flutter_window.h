#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>
#include <string>

#include "gpu_choice.h"
#include "halcyon_native.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  // |gpu_choice| is the GPU the engine was asked for (main.cpp).
  FlutterWindow(const flutter::DartProject& project,
                halcyon::GpuChoice gpu_choice);
  virtual ~FlutterWindow();

  // Records the file Windows handed the app on the command line (shell
  // association / "Open with"). Must be called before Create(): the path is
  // pushed to Dart from OnCreate, as soon as the channel exists.
  void SetLaunchFile(const std::string& utf8_path);

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Halcyon's platform channels. Created in OnCreate once the engine exists,
  // and destroyed in OnDestroy BEFORE |flutter_controller_|, since the
  // channels hold a messenger borrowed from the engine.
  std::unique_ptr<halcyon::Channels> channels_;

  // The GPU choice; the engine adapter is added in OnCreate. Outlives
  // |channels_|, which reads it.
  halcyon::GpuChoice gpu_choice_;

  // File passed on the command line at launch, pending delivery to Dart.
  std::string launch_file_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_

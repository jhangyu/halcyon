#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "gpu_choice.h"
#include "halcyon_native.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  EnsureStdOutputHandles();

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  // The engine GPU is fixed when the engine starts, so it is chosen here.
  halcyon::GpuChoice gpu_choice = halcyon::ResolveGpuChoice();

  // Console check: `Halcyon.exe --list-gpus <file>` writes the adapter list
  // and the choice to <file> and exits before any window or engine exists.
  for (size_t index = 0; index + 1 < command_line_arguments.size(); ++index) {
    if (command_line_arguments[index] == "--list-gpus") {
      ::CoUninitialize();
      return halcyon::WriteGpuChoiceReport(gpu_choice,
                                            command_line_arguments[index + 1])
                 ? EXIT_SUCCESS
                 : EXIT_FAILURE;
    }
  }

  flutter::DartProject project(L"data");
  project.set_gpu_preference(gpu_choice.preference);

  // A shell association ("Open with" / double-clicking a photo) appends the
  // file path to the command line. Resolve it BEFORE the vector is moved into
  // the Dart entrypoint arguments.
  const std::string launch_file =
      halcyon::FirstExistingFileArgument(command_line_arguments);

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, std::move(gpu_choice));
  // Must precede Create(): Create() runs OnCreate(), which is where the
  // channel is built and the pending path is pushed.
  window.SetLaunchFile(launch_file);
  // The window is created hidden; Dart sets its restored bounds and shows it
  // (lib/services/window/window_geometry_service.dart). This size, the
  // minimum window, is never seen.
  Win32Window::Point origin(0, 0);
  Win32Window::Size size(480, 420);
  if (!window.Create(L"Halcyon", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}

#include <algorithm>
#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

// One client per signed-in Windows session. The handle is held for the whole
// process lifetime and released by the OS even after a crash.
constexpr wchar_t kSingleInstanceMutex[] =
    L"Local\\YunxianClient.SingleInstance.v1";
void ActivateExistingWindow() {
  const HWND existing = ::FindWindowW(kYunxianWindowClass, nullptr);
  if (existing == nullptr) return;
  ::ShowWindowAsync(existing, ::IsIconic(existing) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(existing);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // A second launch focuses the running window instead of creating a second
  // tray icon, session and kernel. The mutex name is scoped to the current
  // Windows session so separate user sessions do not block each other.
  const auto arguments = GetCommandLineArguments();
  const bool start_hidden =
      std::find(arguments.begin(), arguments.end(), "--autostart") !=
      arguments.end();
  HANDLE mutex = ::CreateMutexExW(nullptr, kSingleInstanceMutex, 0, SYNCHRONIZE);
  const DWORD mutex_error = ::GetLastError();
  if (mutex_error == ERROR_ALREADY_EXISTS || mutex_error == ERROR_ACCESS_DENIED) {
    if (!start_hidden) {
      ActivateExistingWindow();
    }
    if (mutex != nullptr) ::CloseHandle(mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(arguments);

  FlutterWindow window(project, start_hidden);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(850, 650);
  if (!window.Create(L"\u4E91\u5F26", origin, size)) {
    if (mutex != nullptr) ::CloseHandle(mutex);
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (mutex != nullptr) ::CloseHandle(mutex);
  return EXIT_SUCCESS;
}

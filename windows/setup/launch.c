// pear-launch.exe: /SUBSYSTEM:WINDOWS launcher for Pearmium Updater & Notifier.
//
// Avoids the Windows console-flash caused by launching console-subsystem
// powershell.exe with -WindowStyle Hidden from Task Scheduler or the
// pearmium-update: protocol handler. Only permits invoking the hardcoded
// scripts alongside this binary inside Program Files\Pearmium\Updater.
#include <windows.h>
#include <shellapi.h>
#include <wchar.h>

static int is_safe_protocol_url(const wchar_t* s) {
  static const wchar_t prefix[] = L"pearmium-update:";
  const size_t prefix_len = (sizeof(prefix) / sizeof(prefix[0])) - 1;
  if (!s || wcsncmp(s, prefix, prefix_len) != 0)
    return 0;
  size_t len = 0;
  for (const wchar_t* p = s; *p; ++p, ++len) {
    wchar_t c = *p;
    int ok = (c >= L'a' && c <= L'z') || (c >= L'A' && c <= L'Z') ||
             (c >= L'0' && c <= L'9') || c == L':' || c == L'?' ||
             c == L'=' || c == L'&' || c == L'-' || c == L'_' ||
             c == L'.' || c == L'/';
    if (!ok || len > 256)
      return 0;
  }
  return len > prefix_len;
}

int WINAPI wWinMain(HINSTANCE hInstance,
                    HINSTANCE hPrevInstance,
                    PWSTR pCmdLine,
                    int nCmdShow) {
  (void)hInstance;
  (void)hPrevInstance;
  (void)pCmdLine;
  (void)nCmdShow;

  int argc = 0;
  LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  if (!argv || argc != 2) {
    if (argv)
      LocalFree(argv);
    return 2;
  }

  wchar_t self_dir[MAX_PATH];
  DWORD dir_len = GetModuleFileNameW(NULL, self_dir, MAX_PATH);
  if (dir_len == 0 || dir_len >= MAX_PATH) {
    LocalFree(argv);
    return 1;
  }
  wchar_t* slash = wcsrchr(self_dir, L'\\');
  if (!slash) {
    LocalFree(argv);
    return 1;
  }
  *slash = L'\0';

  wchar_t ps[MAX_PATH];
  UINT sys_len = GetSystemDirectoryW(ps, MAX_PATH);
  if (sys_len == 0 || sys_len > MAX_PATH - 64) {
    LocalFree(argv);
    return 1;
  }
  wcscat_s(ps, MAX_PATH, L"\\WindowsPowerShell\\v1.0\\powershell.exe");

  const size_t cmd_cap = 2048;
  wchar_t* cmd = (wchar_t*)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY,
                                     cmd_cap * sizeof(wchar_t));
  if (!cmd) {
    LocalFree(argv);
    return 1;
  }

  if (wcscmp(argv[1], L"updater") == 0) {
    swprintf_s(cmd, cmd_cap,
               L"\"%ls\" -NoProfile -NonInteractive -WindowStyle Hidden "
               L"-ExecutionPolicy Bypass -File \"%ls\\pear-updater.ps1\"",
               ps, self_dir);
  } else if (wcscmp(argv[1], L"check") == 0) {
    swprintf_s(cmd, cmd_cap,
               L"\"%ls\" -NoProfile -NonInteractive -WindowStyle Hidden "
               L"-ExecutionPolicy Bypass -File \"%ls\\pear-notify.ps1\" -Action check",
               ps, self_dir);
  } else if (is_safe_protocol_url(argv[1])) {
    swprintf_s(cmd, cmd_cap,
               L"\"%ls\" -NoProfile -NonInteractive -WindowStyle Hidden "
               L"-ExecutionPolicy Bypass -File \"%ls\\pear-notify.ps1\" -Action \"%ls\"",
               ps, self_dir, argv[1]);
  } else {
    HeapFree(GetProcessHeap(), 0, cmd);
    LocalFree(argv);
    return 2;
  }

  LocalFree(argv);

  STARTUPINFOW si = {sizeof(si)};
  PROCESS_INFORMATION pi = {0};
  if (!CreateProcessW(ps, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL,
                      self_dir, &si, &pi)) {
    HeapFree(GetProcessHeap(), 0, cmd);
    return 1;
  }
  HeapFree(GetProcessHeap(), 0, cmd);

  WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD rc = 1;
  GetExitCodeProcess(pi.hProcess, &rc);
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  return (int)rc;
}

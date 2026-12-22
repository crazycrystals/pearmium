// PearmiumSetup.exe: runs windows/bootstrap.ps1, which is compiled in.
//
// The script is embedded rather than downloaded, so the exe's own Authenticode
// signature covers the code that verifies everything after it. It is passed to
// Windows PowerShell as -EncodedCommand (UTF-16LE, base64), so nothing is
// written to disk first. The manifest (setup.rc) asks for administrator rights
// up front. Built by 21-package-win.py with Chromium's clang-cl and lld-link.
#include <windows.h>
#include <wchar.h>

#include "bootstrap_encoded.h"  // kPearScript: generated, base64 of UTF-16LE

int wmain(void) {
  SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);

  wchar_t sys_dir[MAX_PATH];
  UINT n = GetSystemDirectoryW(sys_dir, MAX_PATH);
  if (n == 0 || n > MAX_PATH - 64)
    return 1;
  wchar_t ps[MAX_PATH];
  if (swprintf_s(ps, MAX_PATH, L"%ls\\WindowsPowerShell\\v1.0\\powershell.exe",
                 sys_dir) <= 0)
    return 1;

  size_t len = wcslen(ps) + wcslen(kPearScript) + 96;
  wchar_t* cmd = (wchar_t*)HeapAlloc(GetProcessHeap(), 0, len * sizeof(wchar_t));
  if (!cmd)
    return 1;
  int written = swprintf_s(
      cmd, len,
      L"\"%ls\" -NoProfile -ExecutionPolicy Bypass -EncodedCommand %ls",
      ps, kPearScript);
  if (written <= 0) {
    HeapFree(GetProcessHeap(), 0, cmd);
    return 1;
  }

  STARTUPINFOW si = {sizeof(si)};
  PROCESS_INFORMATION pi = {0};
  if (!CreateProcessW(ps, cmd, NULL, NULL, FALSE, 0, NULL, sys_dir, &si, &pi)) {
    DWORD err = GetLastError();
    HeapFree(GetProcessHeap(), 0, cmd);
    fwprintf(stderr, L"PearmiumSetup: cannot start PowerShell (error %lu)\n", err);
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

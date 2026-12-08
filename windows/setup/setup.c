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
  wchar_t ps[MAX_PATH];
  UINT n = GetSystemDirectoryW(ps, MAX_PATH);
  if (n == 0 || n > MAX_PATH - 64)
    return 1;
  wcscat_s(ps, MAX_PATH, L"\\WindowsPowerShell\\v1.0\\powershell.exe");

  size_t len = wcslen(ps) + wcslen(kPearScript) + 96;
  wchar_t* cmd = (wchar_t*)HeapAlloc(GetProcessHeap(), 0, len * sizeof(wchar_t));
  if (!cmd)
    return 1;
  swprintf_s(cmd, len, L"\"%ls\" -NoProfile -ExecutionPolicy Bypass -EncodedCommand %ls",
             ps, kPearScript);

  STARTUPINFOW si = {sizeof(si)};
  PROCESS_INFORMATION pi;
  if (!CreateProcessW(ps, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) {
    fwprintf(stderr, L"PearmiumSetup: cannot start PowerShell (error %lu)\n", GetLastError());
    return 1;
  }
  WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD rc = 1;
  GetExitCodeProcess(pi.hProcess, &rc);
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  return (int)rc;
}

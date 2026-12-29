// PearmiumSetup.exe: runs the embedded, Authenticode-signed bootstrap.ps1.
//
// The script is embedded as a standard Win32 RCDATA resource (signed with the
// same Authenticode certificate as this executable during packaging), so the
// exe signature covers everything it executes. At launch (already elevated via
// requireAdministrator), setup.exe extracts install.ps1 into a private
// SYSTEM/Administrators-only directory under %SystemRoot%\Temp, runs it with
// powershell.exe -NoProfile -ExecutionPolicy Bypass -File (avoiding
// -EncodedCommand, stdin piping, or runtime compression/deobfuscation), and
// removes the temporary directory as soon as PowerShell exits.
// Built by 21-package-win.py with Chromium's clang-cl, lld-link, and rc.py.
#include <windows.h>
#include <sddl.h>
#include <wchar.h>

#define PEAR_SCRIPT_RES_ID 101

static BOOL WINAPI ignore_ctrl(DWORD type) {
  // Let the child PowerShell handle Ctrl+C/Break so setup.exe waits and cleans
  // up the temporary directory before exiting.
  return (type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT) ? TRUE : FALSE;
}

typedef LONG(WINAPI* PFN_BCryptGenRandom)(PVOID, PUCHAR, ULONG, ULONG);
#define PEAR_BCRYPT_USE_SYSTEM_PREFERRED_RNG 0x00000002UL

static int fill_system_random(unsigned char* buf, ULONG len) {
  // Dynamically load bcrypt.dll from System32 only (avoiding static import
  // sideloading before wmain() calls SetDefaultDllDirectories).
  HMODULE h = LoadLibraryExW(L"bcrypt.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!h) {
    return 0;
  }
  PFN_BCryptGenRandom fn =
      (PFN_BCryptGenRandom)GetProcAddress(h, "BCryptGenRandom");
  int ok = (fn != NULL &&
            fn(NULL, buf, len, PEAR_BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0);
  FreeLibrary(h);
  return ok;
}

static int make_secure_temp_dir(const wchar_t* win_dir,
                                PSECURITY_DESCRIPTOR sd,
                                wchar_t* out_dir,
                                size_t out_cap) {
  SECURITY_ATTRIBUTES sa = {sizeof(sa), sd, FALSE};
  for (int attempt = 0; attempt < 16; ++attempt) {
    unsigned char rnd[16];
    if (!fill_system_random(rnd, (ULONG)sizeof(rnd))) {
      return 0;
    }
    wchar_t hex[33];
    static const wchar_t kHex[] = L"0123456789abcdef";
    for (int i = 0; i < 16; ++i) {
      hex[i * 2] = kHex[(rnd[i] >> 4) & 0xf];
      hex[i * 2 + 1] = kHex[rnd[i] & 0xf];
    }
    hex[32] = L'\0';
    if (swprintf_s(out_dir, out_cap, L"%ls\\Temp\\PearmiumSetup-%ls",
                   win_dir, hex) <= 0) {
      return 0;
    }
    if (CreateDirectoryW(out_dir, &sa)) {
      DWORD attrs = GetFileAttributesW(out_dir);
      if (attrs != INVALID_FILE_ATTRIBUTES &&
          (attrs & FILE_ATTRIBUTE_REPARSE_POINT) == 0) {
        return 1;
      }
      RemoveDirectoryW(out_dir);
      return 0;
    }
    if (GetLastError() != ERROR_ALREADY_EXISTS) {
      return 0;
    }
  }
  return 0;
}

int wmain(void) {
  SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);

  wchar_t win_dir[MAX_PATH];
  UINT wn = GetWindowsDirectoryW(win_dir, MAX_PATH);
  if (wn == 0 || wn > MAX_PATH - 80)
    return 1;
  wchar_t sys_dir[MAX_PATH];
  UINT sn = GetSystemDirectoryW(sys_dir, MAX_PATH);
  if (sn == 0 || sn > MAX_PATH - 64)
    return 1;
  wchar_t ps[MAX_PATH];
  if (swprintf_s(ps, MAX_PATH, L"%ls\\WindowsPowerShell\\v1.0\\powershell.exe",
                 sys_dir) <= 0)
    return 1;

  HRSRC res = FindResourceW(NULL, MAKEINTRESOURCEW(PEAR_SCRIPT_RES_ID),
                            MAKEINTRESOURCEW(10) /* RT_RCDATA */);
  if (!res) {
    fwprintf(stderr, L"PearmiumSetup: missing embedded installer script\n");
    return 1;
  }
  DWORD res_size = SizeofResource(NULL, res);
  HGLOBAL loaded = LoadResource(NULL, res);
  const BYTE* res_data = loaded ? (const BYTE*)LockResource(loaded) : NULL;
  if (!res_data || res_size == 0) {
    fwprintf(stderr, L"PearmiumSetup: cannot load embedded installer script\n");
    return 1;
  }

  // Ensure %SystemRoot%\Temp exists and is not a reparse point.
  wchar_t temp_root[MAX_PATH];
  if (swprintf_s(temp_root, MAX_PATH, L"%ls\\Temp", win_dir) <= 0)
    return 1;
  DWORD root_attrs = GetFileAttributesW(temp_root);
  if (root_attrs == INVALID_FILE_ATTRIBUTES) {
    CreateDirectoryW(temp_root, NULL);
    root_attrs = GetFileAttributesW(temp_root);
  }
  if (root_attrs == INVALID_FILE_ATTRIBUTES ||
      (root_attrs & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
      (root_attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    fwprintf(stderr, L"PearmiumSetup: unsafe or missing system temp folder\n");
    return 1;
  }

  PSECURITY_DESCRIPTOR sd = NULL;
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)", SDDL_REVISION_1, &sd, NULL)) {
    fwprintf(stderr, L"PearmiumSetup: cannot construct security descriptor\n");
    return 1;
  }

  wchar_t work_dir[MAX_PATH];
  if (!make_secure_temp_dir(win_dir, sd, work_dir, MAX_PATH)) {
    LocalFree(sd);
    fwprintf(stderr, L"PearmiumSetup: cannot create private temp folder\n");
    return 1;
  }

  wchar_t script_path[MAX_PATH];
  if (swprintf_s(script_path, MAX_PATH, L"%ls\\install.ps1", work_dir) <= 0) {
    RemoveDirectoryW(work_dir);
    LocalFree(sd);
    return 1;
  }

  SECURITY_ATTRIBUTES sa = {sizeof(sa), sd, FALSE};
  HANDLE hf = CreateFileW(script_path, GENERIC_WRITE, 0, &sa, CREATE_NEW,
                          FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
                          NULL);
  LocalFree(sd);
  sd = NULL;
  if (hf == INVALID_HANDLE_VALUE) {
    RemoveDirectoryW(work_dir);
    fwprintf(stderr, L"PearmiumSetup: cannot write installer script (error %lu)\n",
             GetLastError());
    return 1;
  }

  DWORD off = 0;
  int write_ok = 1;
  while (off < res_size) {
    DWORD chunk = 0;
    if (!WriteFile(hf, res_data + off, res_size - off, &chunk, NULL) ||
        chunk == 0) {
      write_ok = 0;
      break;
    }
    off += chunk;
  }
  if (write_ok && !FlushFileBuffers(hf))
    write_ok = 0;
  CloseHandle(hf);
  if (!write_ok) {
    DeleteFileW(script_path);
    RemoveDirectoryW(work_dir);
    fwprintf(stderr, L"PearmiumSetup: failed writing installer script\n");
    return 1;
  }

  wchar_t cmd[MAX_PATH * 2 + 96];
  if (swprintf_s(cmd, sizeof(cmd) / sizeof(cmd[0]),
                 L"\"%ls\" -NoProfile -ExecutionPolicy Bypass -File \"%ls\"",
                 ps, script_path) <= 0) {
    DeleteFileW(script_path);
    RemoveDirectoryW(work_dir);
    return 1;
  }

  SetConsoleCtrlHandler(ignore_ctrl, TRUE);

  STARTUPINFOW si = {sizeof(si)};
  PROCESS_INFORMATION pi = {0};
  if (!CreateProcessW(ps, cmd, NULL, NULL, FALSE, 0, NULL, work_dir, &si,
                      &pi)) {
    DWORD err = GetLastError();
    SetConsoleCtrlHandler(ignore_ctrl, FALSE);
    DeleteFileW(script_path);
    RemoveDirectoryW(work_dir);
    fwprintf(stderr, L"PearmiumSetup: cannot start PowerShell (error %lu)\n",
             err);
    return 1;
  }
  WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD rc = 1;
  GetExitCodeProcess(pi.hProcess, &rc);
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  SetConsoleCtrlHandler(ignore_ctrl, FALSE);

  DeleteFileW(script_path);
  RemoveDirectoryW(work_dir);
  return (int)rc;
}

# Paranoid Windows Security Plan

Goal: Prevent a **non-admin local process running as the same interactive user** from extracting Pearmium session data (cookies, tokens, passwords, session storage, TLS traffic, process memory, or elevated broker capabilities).

## Threat Model Reality Check

On Windows NT, **same user = same security principal**. Anything stored in `%LOCALAPPDATA%` or `HKCU` owned by the user is readable/writable by any process running as that user unless protected by:
1. A privileged broker (`elevation_service.exe` running as `SYSTEM`) + kernel isolation (`CHROMIUM://ISOLATION`),
2. Encryption bound to that isolated broker (`v20` App-Bound + `PROTECTION_PATH_VALIDATION_WITH_ISOLATION`), or
3. A **different Windows security principal** (Tier 2) and/or **separate session / VM / WDAC** (Tier 3).

---

## Already Implemented & Verified Live (Windows 11 25H2 `x64`)

- **Isolated Browser (`patches/pearmium-win-isolated-browser.patch`):**
  - `ProcessIsolationEnabled = 1` enforced from `HKLM\SOFTWARE\Policies\Chromium` at stub startup.
  - `elevation_service.exe` attaches inheritable `CHROMIUM://ISOLATION(0x20)` claim and locks `DefaultDacl`, process, initial thread, and token DACLs with conditional ACEs.
  - Verified live: same-user medium-IL `OpenProcess(VM_READ|VM_WRITE|VM_OP|DUP_HANDLE|ALL_ACCESS)` and `OpenProcessToken(TOKEN_DUPLICATE)` are all `DENIED(err=5)` across `isolated-browser`, `crashpad`, `network`, and `--jitless,--wasm_jitless` renderers.
- **Process mitigations:**
  - `isolated-browser`: `DEP=ON ASLR_High=ON CFG=ON DynCode=ON DynOptOut=ON`.
  - `--jitless,--wasm_jitless` renderers: `DEP=ON ASLR_High=ON CFG=ON StrictH=ON Win32k=ON CIG_MS=ON ExtPt=ON Child=ON`.
- **Machine-locked policy & startup hardening:**
  - `C:\Program Files\Pearmium\Application` and `C:\ProgramData\Pearmium` ACL'd to `Users:(RX)`, `Administrators:(F)`, `SYSTEM:(F)`.
  - 12/12 `HKLM` policies `Status: OK` (`ApplicationBoundEncryptionEnabled=1`, `BlockExternalExtensions=1`, `BrowserLegacyExtensionPointsBlocked=1`, `DynamicCodeSettings=1`, `ProcessIsolationEnabled=1`, extension blocklist `["*"]`, anti-`HKCU`-merge empty lists).
  - Elevated launch refused; browser CLI flags filtered to an explicit allowlist.

---

## Tier 1 — Close Software & Policy Gaps Inside Current Architecture

### Tier 1 Quick Wins (this pass)

- [x] **1.1 Stop plaintext `Sessions\` writes (`patches/pearmium-win-encrypt-session-storage.patch`)**
  - Switch `kEncryptSessionStorageStageParam` default on Windows (`#if BUILDFLAG(IS_WIN)`) in `components/sessions/core/command_storage_features.cc` from `"write_both_read_only_clear"` to `"write_encrypted_read_prefer_encrypted"`.
  - Stops writing plaintext `Sessions\` alongside `Sessions_Encrypted\`; older plaintext files are deleted automatically by Chromium (`DeleteLastSessionFiles`).
- [x] **1.3a Block `CURRENT_USER` root & intermediate CAs (`patches/pearmium-win-no-user-roots.patch`)**
  - Remove `CERT_SYSTEM_STORE_CURRENT_USER` and `CERT_SYSTEM_STORE_CURRENT_USER_GROUP_POLICY` for `ROOT` and `CA` in `net/cert/internal/trust_store_win.cc`.
  - Keeps `LOCAL_MACHINE`, `LOCAL_MACHINE_GROUP_POLICY`, `LOCAL_MACHINE_ENTERPRISE` (and keeps `CURRENT_USER` `Disallowed` so users can still distrust certs without being able to trust a rogue MITM root).
- [x] **1.3b Lock `ProxyMode` via `HKLM` (`windows/install.ps1`, `windows/pear-updater.ps1`)**
  - Default `HKLM\SOFTWARE\Policies\Chromium\ProxyMode = "direct"` (since `"system"` reads `HKCU\...\Internet Settings`, allowing same-user proxy hijack).
  - Admin override flags: `-AllowSystemProxy` / `-LockProxy` (recorded in `HKLM\SOFTWARE\Pearmium\ProxyMode` and preserved across upgrades).
- [x] **1.4a Disable `RunRecoveryCRXElevated` (`patches/pearmium-win-disable-recovery-crx.patch`)**
  - Stub `Elevator::RunRecoveryCRXElevated` in `chrome/elevation_service/elevator.cc` to set `*proc_handle = 0` and return `E_NOTIMPL` (Pearmium does not ship Google Recovery CRX, eliminating unused `SYSTEM` attack surface).
- [x] **1.4b Audit `Cookies` `v10`/`v20` & Windows child-spawn `GetUnisolatedAccessToken()` callers** (see audit tables below).

### Tier 1 Follow-Ups

- [x] **1.2 Encrypt `Local Storage` + `IndexedDB` at rest with `v20` App-Bound key** *(verified live on Windows 11 25H2 `x64`, build `bcc9cb9b`)*
  - `patches/pearmium-win-encrypt-leveldb.patch`: wraps `leveldb_env::ChromiumEnv` with transparent AES-256-GCM encryption for `.ldb`/`.sst` (`PEARBLK1` 4 KiB random-access blocks, per-block random 12-byte nonce, block-index AAD, logical `GetFileSize`) and `.log`/`MANIFEST-*` (`PEARSEQ1` framed sequential records), keeping legacy plaintext files readable for zero-crash upgrades.
  - Generates/unwraps a random 32-byte key stored in `Local State` (`pearmium.leveldb_key`) encrypted via `os_crypt_async` (`v20` App-Bound only on Windows when `kSupported`), pushed to the out-of-process `StorageService` via Mojo. `StorageServiceImpl` defers `BindLocalStorageControl`/`BindSessionStorageControl` until `SetEncryptionKey` arrives (all-zero 32-byte key signals unavailable/disabled) to eliminate startup races.
  - **Live check:** `Local State` contains `pearmium.leveldb_key` (`84` base64 chars) with `os_crypt` containing only `app_bound_encrypted_key`. Canary round-trip across restart returned `READ_REPORT=ok=read_ok` with **`plaintext_canary_hits=0`** across both `Local Storage\leveldb` (`PEARBLK1`: `000104.ldb`, `000107.ldb`; `PEARSEQ1`: `000105.log`, `000108.log`, `MANIFEST-000106`) and `IndexedDB` (`PEARBLK1`: `000005.ldb`; `PEARSEQ1`: `000009.log`, `MANIFEST-000007`). *(Note: pre-existing legacy `.ldb` files created before Tier 1.2 remain readable and are replaced with `PEARBLK1` on compaction.)*
- [x] **1.4c Disable `v10` DPAPI fallback & purge `os_crypt.encrypted_key` from `Local State`** *(verified live on Windows 11 25H2 `x64`, build `3f3b93e`)*
  - `patches/pearmium-win-disable-v10-dpapi.patch`: when `os_crypt::GetAppBoundEncryptionSupportLevel(local_state) == kSupported`, skips `os_crypt_async::Init()` and `DPAPIKeyProvider` registration and clears `os_crypt.encrypted_key` and `os_crypt.audit_enabled` (keeps DPAPI only when App-Bound is unavailable, e.g., non-default `--user-data-dir`).
  - **Live check:** `Local State` `os_crypt` contains only `app_bound_encrypted_key` (`APPB`, `554` bytes) across restarts; `Web Data` kept `v20_hits=3`; visiting `google.com` wrote `v10_hits=0, v20_hits=4` to `Network\Cookies`. *Upgrade note:* because `sqlite_persistent_cookie_store.cc:948-963` drops an entire eTLD group if any row hits `kDecryptFailed`, pre-existing mixed `v10`+`v20` cookie groups are cleared once on first launch after cutover (one-time re-login).
- [x] **1.4d Drop `CHROMIUM://ISOLATION` on external child launches** *(verified live on Windows 11 25H2 `x64`, build `3f3b93e`)*
  - `patches/pearmium-win-unisolated-shell-launch.patch`: adds `ui::win::ShellExecuteViaExplorer()` (`IShellWindows` -> `IShellDispatch2::ShellExecute` via desktop `explorer.exe`), fails closed when `CHROMIUM://ISOLATION` is present, and updates `ui/base/win/shell.cc`, `chrome/browser/platform_util_win.cc`, `settings_utils_win.cc`, `printer_manager_dialog_win.cc`, `caption_settings_dialog_win.cc`, `chrome_browser_main_win.cc`, and the 4 `base::LaunchProcess` sites (`install_product_component_win.cc`, `installer_win.cc`, `first_run_internal_win.cc`, `upgrade_util_win.cc`) to use Explorer COM or `chrome::GetUnisolatedAccessToken()`.
  - **Live check:** Clicking `Open Windows PowerShell 5.1` from a local HTML page inside the running `--isolated` browser spawned the custom `HKCU` protocol handler (`peartest-iso:`) with `PARENT=18080 (explorer.exe)` and **`HAS_ISOLATION=False`**, while Medium-IL non-admin `OpenProcess` checks against all 8 isolated Pearmium processes remained `DENIED(5)`.
- [x] **1.4e Harden unisolated `stub` & `isolated-browser` startup mitigations** *(verified live on Windows 11 25H2 `x64`, build `66f000f`)*
  - `patches/pearmium-win-stub-hardening.patch`: applies `ProcessExtensionPointDisablePolicy` (`DisableExtensionPoints=1`) and `ProcessImageLoadPolicy` (`NoRemoteImages`, `NoLowMandatoryLabelImages`, `PreferSystem32Images`) on browser/stub startup (`process_type.empty()`), plus `ProcessDynamicCodePolicy` (`ProhibitDynamicCode=1`, `AllowThreadOptOut=0`) on the unisolated `stub` (`!HasSwitch("isolated")`).
  - **Live check:** `stub` (`DynCode=ON(OptOut=OFF) ExtPt=ON ImgLoad=[NoRem=ON NoLow=ON Sys32=ON]`); `isolated-browser` (`DynCode=ON(OptOut=ON) ExtPt=ON ImgLoad=[NoRem=ON NoLow=ON Sys32=ON]`); `storage` (`DynCode=ON(OptOut=OFF) ExtPt=ON ImgLoad=[NoRem=ON NoLow=ON Sys32=ON] CIG_MS=ON`). *(Note: `CIG_MS` on `stub`/`isolated-browser` still requires WDAC/AppLocker custom-signer rules for Pearmium's self-signed DLLs.)*
- [ ] **1.5 Hardware-backed cookie binding (DBSC)**
  - Already enabled by default in Chromium 159 (`kDeviceBoundSessions`, `kEnableBoundSessionCredentials`, `kUnexportableKeyProviderWinRequiresTpm`), but requires TPM 2.0 (`<windows-test-host>` reports `TpmPresent=False`).

---

## Tier 2 — True Trivalent-on-NT Boundary (Dedicated Windows Identity)

Run the isolated browser under a **separate non-admin local Windows account** (e.g., `PearmiumBrowser`) instead of the user's interactive account:
- `elevation_service.exe` (`SYSTEM`) spawns `chrome.exe --isolated` with that account's token inside the user's interactive desktop session (explicit `WinSta0\Default` ACL grant).
- Move `User Data\` to `C:\ProgramData\Pearmium\Profiles\<user-sid>\` with NTFS ACLs:
  - `SYSTEM:(F)`, `Administrators:(F)`, `PearmiumBrowser:(F)`
  - **Zero access** for the user's normal account.
- **Eliminates in one shot:** `Local Storage`, `IndexedDB`, `Sessions`, `Cookies`, `Login Data`, `Web Data`, `History`, `Bookmarks`, `Local State`, `v10` keys, `HKCU` proxy/cert store/tampering.
- **Engineering trade-offs to solve:**
  - Brokered file upload/download or a controlled `Downloads\` dropbox folder.
  - Windows Hello / passkey SID binding (brokered WebAuthn or per-identity enrollment).
  - Audio, GPU, clipboard, and `WinSta0\Default` handle plumbing.

---

## Tier 3 — OS / Desktop Session Physics (Out of Reach for Any In-Session Browser)

Even under Tier 2, any non-admin process sharing the interactive desktop (`WinSta0\Default`) can still:
- Capture pixels (`BitBlt`, DXGI Desktop Duplication) — `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)` blocks standard capture APIs, not UIA or input hooks.
- Scrape UI text/controls via UI Automation / MSAA.
- Log keystrokes (`SetWindowsHookEx`, `GetAsyncKeyState`, Raw Input).

Only **WDAC/AppLocker allowlisting** (preventing untrusted user code from running) or a **separate session / VM** (Hyper-V, Windows Sandbox, remote browser) closes these.

---

## Audit Findings

### 1. Cookie & Storage Encryption (`v10` vs `v20`)

Source check (`chrome/browser/os_crypt/`, `components/os_crypt/async/browser/`):
- `kEncryptWithIsolatedState` is `ENABLED_BY_DEFAULT` -> `PROTECTION_PATH_VALIDATION_WITH_ISOLATION`.
- `caller_validation.cc:270-272` rejects unisolated callers (`kIsolationStateInvalid`) trying to decrypt `was_isolated=true` keys.
- `components/os_crypt/async/browser/dpapi_key_provider.cc` & `os_crypt_win.cc` are skipped (and `os_crypt.encrypted_key` / `os_crypt.audit_enabled` purged) when `os_crypt::GetAppBoundEncryptionSupportLevel() == kSupported` (Tier 1.4c, verified live).

Live profile check on `<windows-test-host>`:
- `Web Data`: `v10_hits=0`, `v20_hits=3` (`163,840` bytes).
- `Login Data`: `v10_hits=0`, `v20_hits=0` (`40,960` bytes; empty).
- `Local State` (after Tier 1.4c cutover): `os_crypt` contains **only** `app_bound_encrypted_key` (`APPB`, `554` bytes); `encrypted_key` and `audit_enabled` are absent.
- `Network\Cookies` (offline scan after Tier 1.4c cutover): `32,768` bytes, **`v10_hits=0`**, **`v20_hits=4`** after visiting `google.com` (previously `v10_hits=18, v20_hits=10`; dropping `DPAPIKeyProvider` cleared the legacy mixed eTLD groups once on first launch via `sqlite_persistent_cookie_store.cc:948-963`, and all new cookies are `v20` App-Bound only).
- `Local Storage\leveldb` (`9` files, `349,701` bytes) and `IndexedDB` (`57` files, `34,095,807` bytes): plaintext on disk (tracked in Tier 1.2 / Tier 2).
- `Sessions\` vs `Sessions_Encrypted\` (verified live): `Sessions\` is empty; all `Session_*`, `Tabs_*`, and `Apps_*` files are written exclusively to `Sessions_Encrypted\`.

### 2. Windows Child-Spawn `GetUnisolatedAccessToken()` Audit

Because `CHROMIUM://ISOLATION` is `/*inherit=*/true` (required so `crashpad-handler`'s `FallbackCrashHandlerLauncher::Initialize` self-`OpenProcess` and unsandboxed `NetworkService` work with locked `DefaultDacl`), every external helper launched directly from `isolated-browser` should drop the claim via `chrome::GetUnisolatedAccessToken()` or delegate to Explorer COM:

| Location | Mechanism | Drops `CHROMIUM://ISOLATION`? | Risk / Action |
|---|---|---|---|
| `chrome/browser/browser_switcher/alternative_browser_driver_win.cc:283,291` | `base::LaunchProcess` | **Yes** (`GetUnisolatedAccessToken()`) | Safe. |
| `chrome/browser/extensions/api/messaging/launch_context_win.cc:132,146,165,174` | `base::LaunchProcess` | **Yes** (`GetUnisolatedAccessToken()`) | Safe. |
| `chrome/browser/platform_util_win.cc:75` | `SHOpenFolderAndSelectItems` | Delegates to Explorer (COM) | Safe on primary path. |
| `chrome/browser/platform_util_win.cc:81` | `ShellExecute("open", dir)` | **Yes** (`ShellExecuteViaExplorer()`) | Fixed in Tier 1.4d (fails closed if isolated). |
| `chrome/browser/platform_util_win.cc:114` | `ShellExecuteA("open", escaped_url)` | **Yes** (`ShellExecuteViaExplorer()`) | Fixed in Tier 1.4d; **verified live** (`PARENT=explorer.exe`, `HAS_ISOLATION=False`). |
| `chrome/browser/platform_util_win.cc:142` | `SHOpenWithDialog(OAIF_EXEC)` | **Yes** (`ShellExecuteViaExplorer(L"openas")`) | Fixed in Tier 1.4d (fails closed if isolated). |
| `chrome/browser/platform_util_win.cc:176,180` | `ui::win::OpenFileViaShell` / `OpenFolderViaShell` | **Yes** (`ShellExecuteViaExplorer()` inside `ui/base/win/shell.cc`) | Fixed in Tier 1.4d (fails closed if isolated). |
| `chrome/browser/ui/webui/settings/settings_utils_win.cc:101` | `ShellExecute("open", rundll32)` | **Yes** (`ShellExecuteViaExplorer()`) | Fixed in Tier 1.4d. |
| `chrome/browser/printing/printer_manager_dialog_win.cc:31` | `ShellExecute("open", rundll32)` | **Yes** (`ShellExecuteViaExplorer()`) | Fixed in Tier 1.4d. |
| `chrome/browser/accessibility/caption_settings_dialog_win.cc:18` | `ShellExecute("open", ms-settings:...)` | **Yes** (`ShellExecuteViaExplorer()`) | Fixed in Tier 1.4d. |
| `chrome/browser/chrome_browser_main_win.cc:930,978` | `ShellExecute(appwiz.cpl)` / `ShellExecuteEx(setup_exe)` | **Yes** (`ShellExecuteViaExplorer()`) | Fixed in Tier 1.4d. |
| `chrome/browser/component_updater/install_product_component_win.cc:50` | `base::LaunchProcess` | **Yes** (`GetUnisolatedAccessToken()`) | Fixed in Tier 1.4d. |
| `chrome/browser/platform_experience/installer/installer_win.cc:99` | `base::LaunchProcess` | **Yes** (`GetUnisolatedAccessToken()`) | Fixed in Tier 1.4d. |
| `chrome/browser/first_run/first_run_internal_win.cc:62` | `base::LaunchProcess(setup_path)` | **Yes** (`GetUnisolatedAccessToken()`) | Fixed in Tier 1.4d. |
| `chrome/browser/first_run/upgrade_util_win.cc:465,502` | `base::LaunchProcess(chrome.exe / rename)` | `465`: Pearmium itself; `502`: **Yes** (`GetUnisolatedAccessToken()`) | Fixed in Tier 1.4d. |

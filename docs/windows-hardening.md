# Windows Hardening & Host Setup

Pearmium on Windows layers Trivalent/Chromium hardening, installer-managed machine policies, and self-signed Authenticode verification (`signing/pearmium-win.crt`).

## Signing Certificate & Thumbprints

- Certificate: `signing/pearmium-win.crt` (`CN=Pearmium Windows Signing`, self-signed RSA-3072, Code Signing EKU)
- SHA-1 thumbprint (Windows cert store display): `EDC493AC93DD17FB071D33667BB4C6C3FBA6A6AC`
- SHA-256 fingerprint: `ca42a8921df28d9ee2daee488869f6db55eb93f28a397c34fa363a3ff163a962`

To trust the self-signed publisher locally on Windows (elevated PowerShell):

```powershell
# Import into LocalMachine Trusted Root & Trusted Publishers for Authenticode / WDAC / AppLocker
Import-Certificate -FilePath .\pearmium-win.crt -CertStoreLocation Cert:\LocalMachine\Root
Import-Certificate -FilePath .\pearmium-win.crt -CertStoreLocation Cert:\LocalMachine\TrustedPublisher
```

To verify Authenticode signatures on an installed or extracted binary (`x64` or `arm64`):

```powershell
$sig = Get-AuthenticodeSignature 'C:\Program Files\Pearmium\Application\chrome.exe'
$sig.SignerCertificate.Thumbprint  # Expect: EDC493AC93DD17FB071D33667BB4C6C3FBA6A6AC
```

## In-Browser Startup & Process Mitigations

### Implemented in Browser & Updater
- **Elevated launch refusal (`patches/pearmium-startup-hardening.patch`):** Exits immediately at startup when the browser process (`!HasSwitch("type")`) runs as Administrator / SYSTEM (`TokenIsElevated`, `WinBuiltinAdministratorsSid`, `LocalSystem`/`LocalService`/`NetworkService`) on Windows or uid/euid `0` on POSIX.
- **CLI flag allowlist (`patches/pearmium-startup-hardening.patch`):** Filters browser-process command-line switches at startup (`chrome_exe_main_win.cc` and `chrome_main.cc`) to an explicit allowlist covering `--version`, `--product-version`, `--restart`, `--restore-last-session`, `--user-data-dir`, `--profile-directory`, `--wait-for-parent-handle`, `/prefetch:5`, PWA/notification/jumplist launch flags, and `--guest`/`--incognito`, while preserving URLs/file arguments after `--`.
  - Admin override (bypass allowlist for debugging): set `HKLM\SOFTWARE\Pearmium\AllowUnsafeFlags` (`DWORD = 1`), `HKLM\SOFTWARE\Policies\Chromium\PearmiumAllowUnsafeFlags` (`DWORD = 1`), or create an Admin/SYSTEM-owned file at `%ProgramFiles%\Pearmium\allow-unsafe-flags` or `%ProgramData%\Pearmium\allow-unsafe-flags`.
  - Helper command (elevated via UAC): `& "$env:ProgramFiles\Pearmium\Updater\install.ps1" -AllowUnsafeFlags` / `-DenyUnsafeFlags`.
- **Machine-policy extension & host-policy lock (`HKLM\SOFTWARE\Policies\Chromium`):** `windows/install.ps1` locks extension installs and critical browser security settings at machine scope by default (`ExtensionSettings` = `{"*":{"installation_mode":"blocked"}}`, `ExtensionInstallBlocklist\1 = "*"`, `BlockExternalExtensions = 1`, `BrowserLegacyExtensionPointsBlocked = 1`, `ApplicationBoundEncryptionEnabled = 1`, `DynamicCodeSettings = 1` for opt-out browser ACG, `ProcessIsolationEnabled = 1` for Isolated Browser startup, plus empty `HKLM` keys for `ExtensionInstallAllowlist`, `ExtensionInstallForcelist`, `ExtensionInstallSources`, `PolicyListMultipleSourceMergeList`, and `PolicyDictionaryMultipleSourceMergeList` so same-user `HKCU` policy writes cannot bypass extension locks or downgrade App-Bound Encryption / dynamic code blocking / process isolation).
  - Manage allowed extensions, process isolation, or toggle locks via UAC:
    - Add allowlisted extension IDs: `& "$env:ProgramFiles\Pearmium\Updater\install.ps1" -AllowExtensions cjpalhdlnbpafiamejdnhcphjbkeiagm`
    - Remove IDs: `& "$env:ProgramFiles\Pearmium\Updater\install.ps1" -RemoveAllowedExtensions <id>`
    - Allow user `Block Extensions` toggle in `chrome://settings/security`: `& "$env:ProgramFiles\Pearmium\Updater\install.ps1" -UnlockExtensions`
    - Re-lock: `& "$env:ProgramFiles\Pearmium\Updater\install.ps1" -LockExtensions`
    - Disable/re-enable Isolated Browser (if AV/accessibility tooling conflicts): `& "$env:ProgramFiles\Pearmium\Updater\install.ps1" -DisableProcessIsolation` / `-EnableProcessIsolation`
    - Inspect status (no elevation required): `& "$env:ProgramFiles\Pearmium\Updater\install.ps1" -ShowPolicy`
- **Windows Isolated Browser & NT token confinement (`patches/pearmium-win-isolated-browser.patch`):** `ChromiumElevationService` (`LocalSystem`) launches the isolated browser (`chrome.exe --isolated`) with an inheritable cryptographic `CHROMIUM://ISOLATION` token security attribute, locks the primary token `DefaultDacl` plus launched process, initial thread, and process token DACLs with an NT conditional ACE (`CHROMIUM://ISOLATION` + `OWNER_RIGHTS = READ_CONTROL`) so same-user unisolated processes only obtain `PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE` and `TOKEN_QUERY | READ_CONTROL`, sanitizes the child environment block (`Path`, `SystemRoot`, `ComSpec`, `ProgramFiles*`, allowlisted user vars), and binds `Local State` secrets via `PROTECTION_PATH_VALIDATION_WITH_ISOLATION`. Note: `CHROMIUM://ISOLATION` is inheritable so `crashpad-handler` and `NetworkService` can access objects created under the locked `DefaultDacl`; external helpers opt out via `chrome::GetUnisolatedAccessToken()` (external shell/child launches opt out via `ui::win::ShellExecuteViaExplorer()` or `chrome::GetUnisolatedAccessToken()` in `patches/pearmium-win-unisolated-shell-launch.patch`).
  - CLI allowlist trade-off: `--user-data-dir` and `--log-file` remain allowlisted in `patches/pearmium-startup-hardening.patch` for UX/debugging; note that same-user shortcuts can still point `--user-data-dir` at an alternate profile (though `PROTECTION_PATH_VALIDATION_WITH_ISOLATION` rejects unisolated decryption of isolated `v20` keys).
  - Platform note (macOS): macOS builds enable Hardened Runtime (`--code-signature-flags runtime`), which strips `DYLD_INSERT_LIBRARIES` and blocks debugger attach; self-signed builds (no Apple Team ID) pair it with `com.apple.security.cs.disable-library-validation` so `Pearmium Framework` loads cleanly (full library validation requires an Apple Developer ID certificate).
  - Admin hosts running third-party compatibility software can toggle via `-DisableProcessIsolation` while the browser is running so `SetIsolationState` cleanly re-encrypts keys before disabling isolation.
- **JIT / Wasm & ACG / CET (`patches/pearmium-drumbrake-default.patch`):** `JAVASCRIPT_OPTIMIZER` stays blocked by default while `features::kJITMitigation` enables the DrumBrake Wasm interpreter (`--jitless,--wasm_jitless`). Upstream `RendererSandboxedProcessLauncherDelegateWin` enables ACG (`MITIGATION_DYNAMIC_CODE_DISABLE`) and CET (`CetCompatible()`) on every `--jitless` renderer. Users can opt specific sites into full JIT via per-site `JavaScript optimization` settings.
- **Quiet background updater & live install console (`windows/setup/launch.c`, `windows/pear-notify.ps1`):** `Pearmium Updater`, `Pearmium Notifier`, and the `pearmium-update:` handler invoke Authenticode-signed GUI-subsystem `C:\Program Files\Pearmium\Updater\pear-launch.exe` (`CREATE_NO_WINDOW`) so scheduled checks never flash PowerShell windows; clicking `Restart & Update` after nonce validation opens an interactive console streaming `C:\ProgramData\Pearmium\updater.log` live until relaunch.
- **Secrets at rest & Windows Hello:**
  - **App-Bound Encryption (`elevation_service.exe`):** Built in non-branded Chromium (`out/PearWin_<cpu>/elevation_service.exe`), packaged and Authenticode-signed by `21-package-win.py`, and registered/upgraded as `ChromiumElevationService` + COM (`CLSID {D133B120-6DB4-4D6B-8BFE-83BF8CA1B1B0}`, `IID {BB19A0E5-00C6-4966-94B2-5AFEC6FED93A}`) by `windows/pear-updater.ps1` using caller path + isolation validation (`MaybeTrimProcessPath` binds to `C:\Program Files\Pearmium`).
  - **TPM-bound keys & DBSC:** Upstream `kUnexportableKeyProviderWinRequiresTpm` (`PCPKsp` TPM 2.0) and `kDeviceBoundSessions` are enabled by default in Chromium 159.
  - **Windows Hello autofill re-auth (`patches/pearmium-win-hello-biometric-default.patch`):** `kBiometricAuthenticationBeforeFilling` defaults to `true` on Windows/macOS and is gated at runtime on `kHadBiometricsAvailable`.
- **Binary hardening (checked statically via `llvm-readobj`):** `chrome.exe`, `chrome.dll`, `chrome_elf.dll` carry `DYNAMIC_BASE`, `HIGH_ENTROPY_VA`, `NX_COMPAT`, `GUARD_CF`, `CF_INSTRUMENTED`, `CF_FUNCTION_TABLE_PRESENT`, `CF_LONGJUMP_TABLE_PRESENT`, and `x64` debug directory `IMAGE_DLL_CHARACTERISTICS_EX_CET_COMPAT`.

## Out-of-Browser Host Controls (Admin / User Setup)

Browser-side flags cannot prevent kernel/OS-level execution of untrusted binaries or local injection on a compromised account. Configure these at the Windows host level as desired:

### 1. AppLocker / Application Control for Business (WDAC)
- Create a custom signer rule trusting `signing/pearmium-win.crt` (`CN=Pearmium Windows Signing`, thumbprint `EDC493AC93DD17FB071D33667BB4C6C3FBA6A6AC`) or restricting `C:\Program Files\Pearmium\*` (`Application\` and `Updater\pear-launch.exe`) to publisher `CN=Pearmium Windows Signing`:
  - **AppLocker:** Create an Executable/DLL Publisher condition referencing the signed `C:\Program Files\Pearmium\Application\chrome.exe` (or `*.dll`) with scope `Publisher = CN=Pearmium Windows Signing` alongside default Windows rules (`%WINDIR%\*`, `%PROGRAMFILES%\*`). Note `C:\Program Files\Pearmium` is already ACL-restricted to Administrators/SYSTEM.
  - **WDAC (`ConfigCI`):** Generate a supplemental policy with `New-CIPolicyRule -DriverFilePath 'C:\Program Files\Pearmium\Application\chrome.exe' -Level Publisher` (plus `New-CIPolicy -MultiplePolicyFormat`) after importing `pearmium-win.crt` into the local store, merge with your base policy, test first with `Audit Mode`, then enforce.

### 2. Core Isolation, HVCI, Credential Guard, and Exploit Protection
- **Memory Integrity (HVCI) & Credential Guard:** Enable in Windows Security -> Device security -> Core isolation (or Group Policy / MDM) to harden LSA secrets and kernel code integrity.
- **Per-app Exploit Protection:** Under Windows Security -> App & browser control -> Exploit protection -> Program settings -> Add `C:\Program Files\Pearmium\Application\chrome.exe` (and versioned helper exes only if needed — avoid overriding Chromium's own per-process CIG/ACG policies in a way that breaks JIT opt-in tabs or Widevine CDM; Chromium already enables DEP, CFG, high-entropy ASLR, CET, and Win32k/CIG/ACG per sandbox type).
- **Smart App Control / SmartScreen:** Because binaries use a self-signed certificate without paid EV/Trusted Signing reputation, SmartScreen may warn on `PearmiumSetup.exe` / `chrome.exe` and Smart App Control (if enabled in strict Enforcement mode) may block self-signed binaries even after local store import.

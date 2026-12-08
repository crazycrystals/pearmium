# Windows TODO

Remaining implementation and real-Windows verification work for Pearmium on Windows.

## Implementation
- [ ] **In-browser CLI flag allowlist:** Filter browser-process (`!HasSwitch("type")`) argv at startup to an explicit allowlist, keeping `--restart`, relaunch flags, `--restore-last-session`, `--user-data-dir`, `--profile-directory`, and `--version`, with an admin-writable override (`HKLM` or `Program Files`/`ProgramData`).
- [ ] **Refuse elevated launch:** Exit at startup if running as Administrator/SYSTEM (or root on POSIX).
- [ ] **Machine-policy extension lock:** Lock extension installs via `HKLM` policy rather than user-writable `Secure Preferences`/`HKCU`.
- [ ] **Secrets at rest & Windows Hello:** Evaluate App-Bound Encryption (`elevation_service` without `is_chrome_branded`), TPM-bound keys/DBSC, Windows Hello autofill re-auth, and Windows Hello WebAuthn passkeys.
- [ ] **JIT / Wasm UX defaults:** Tune per-site / unfamiliar-site `--jitless` + `JITMitigation` (Drumbrake) behavior.
- [ ] **Optional AVX-512 `x64` variant:** Decide whether to ship a separate AVX-512 build alongside the `-msse3` baseline and add CPU dispatch to `windows/pear-updater.ps1`.

## Real-Windows Verification
- [ ] **Installer & SYSTEM updater (`windows/`):** Verify `PearmiumSetup.exe` / `win/install.ps1` / `windows/install.ps1` admin install, `icacls` permissions on `C:\ProgramData\Pearmium`, `\Pearmium\Pearmium Updater` (SYSTEM) & `\Pearmium\Pearmium Notifier` scheduled tasks, toast + `pearmium-update:` Restart & Update handoff, atomic `Application\` rename swap, and `--version` rollback.
- [ ] **Signing & host policy:** Check SmartScreen, Smart App Control, Defender behavior, and document cert import + WDAC/AppLocker custom-signer setup.
- [ ] **Process mitigations at runtime:** Verify CIG (`MITIGATION_FORCE_MS_SIGNED_BINS` + `AllowExtraDll`) allows self-signed `chrome.dll`/`chrome_elf.dll` while blocking unsigned injected DLLs, plus AppContainer, `MITIGATION_WIN32K_DISABLE`, CFG, ACG (`--jitless`), and CET on live processes.
- [ ] **Widevine DRM & `arm64` runtime:** Verify `WidevineCdm` L3 playback and native launch on real Windows `x64` and `arm64`.

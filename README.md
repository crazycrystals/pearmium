# Pearmium

A Horrible chromium fork that serves my purposes. [pearmium.blobfox.org](https://pearmium.blobfox.org)

## Layout

- `01-fetch-source.sh` – `07-package.sh`: macOS source fetch, Widevine CDM extraction, Xcode SDK / LLVM toolchain setup, Trivalent + Pearmium patch application, GN configure, Ninja build, and `.tar.zst` + `.app.zip` packaging.
- `10-autobuild.sh`, `11-install-timer.sh`, `17-publish-status.sh`: automated build timer, backoff/health tracking, and `status.json` publishing.
- `15-sign-bundle.sh`, `12-create-signing-cert.sh`, `pear-codesign.sh`: Linux-side `rcodesign` signing and macOS verification against a pinned designated requirement (`signing/pearmium-designated.csreq`).
- `pear-updater.sh`, `09-setup-autoupdate.sh`, `updater-app/`: macOS auto-updater and Swift helper app.
- `18-setup-nginx.sh`, `19-setup-channel-watchdog.sh`, `site/`: nginx read-only bind mounts, `302` artifact redirects, landing page, and standalone stock-macOS installer (`site/install.sh`).
- `20-setup-win-toolchain.sh` – `24-fetch-win-widevine.sh`, `windows/`: Windows `xwin` SDK setup, Authenticode signing, `osslsigncode` packaging, Windows Widevine CDM extraction, PowerShell/EXE bootstrapper + updater (`windows/`), and Windows hardening/host policy docs ([docs/windows-hardening.md](docs/windows-hardening.md)).
- `patches/`: Pearmium patches (MV2 support, `chrome://pearmium-faq`, bundled Widevine flag, macOS update relaunch integration, startup CLI allowlist & elevated-launch refusal, DrumBrake Wasm default, Windows Hello biometric autofill default, Windows Isolated Browser token/DACL lockdown + env sanitization, cross-compile fixes) plus `trivalent-known-patches.txt`.

If you fork or self-host this pipeline:
1. Copy `pear.conf.example` to `pear.conf` (or export environment variables) to set `PEAR_BOX`, `PEAR_ROOT`, `PEAR_DOMAIN`, `PEAR_BASEURL`, and resource caps.
2. Generate your own macOS/Windows signing keys (`12-create-signing-cert.sh`, `22-create-win-signing-key.py`) and update the pinned certificate/csreq assets before publishing.

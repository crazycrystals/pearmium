#!/usr/bin/env bash
# Extract Windows Widevine CDMs (x64 / arm64) from Google Chrome standalone installers.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_WV="$PEAR_ROOT/widevine-win"
PEAR_WV_MAXAGE="${PEAR_WV_MAXAGE:-30}"
PEAR_REQ_CPUS="x64 arm64"

if [ "${1:-}" = "--cpu" ]; then
  shift
  case "${1:-}" in
    x64|arm64) PEAR_REQ_CPUS="$1" ;;
    *) echo "FATAL: --cpu must be x64 or arm64" >&2; exit 2 ;;
  esac
fi

command -v 7z >/dev/null || dnf -y -q install p7zip p7zip-plugins
command -v osslsigncode >/dev/null || { echo "FATAL: osslsigncode is required to verify Google Authenticode signatures" >&2; exit 1; }
mkdir -p "$PEAR_WV"

pear_verify_google_sig() {
  local pe="$1" out
  out=$(osslsigncode verify -in "$pe" 2>&1) || {
    echo "FATAL: Authenticode verification failed for $pe" >&2
    echo "$out" >&2
    return 1
  }
  if ! printf '%s\n' "$out" | grep -qiE "^[[:space:]]*Subject:.*(CN|O)=Google (LLC|Inc)([,/ ]|$)"; then
    echo "FATAL: Authenticode signer for $pe is not Google:" >&2
    echo "$out" >&2
    return 1
  fi
  echo "=== verified Google Authenticode signature: $pe ==="
}

pear_fetch_win_cdm() {
  local cpu="$1" url slice file_re inst cache stage c7z wv_src dst_tmp dst
  case "$cpu" in
    x64)
      url="https://dl.google.com/chrome/install/ChromeStandaloneSetup64.exe"
      inst="$PEAR_WV/ChromeStandaloneSetup64.exe"
      slice="win_x64"
      file_re="PE32\+ executable.*x86-64"
      ;;
    arm64)
      url="https://dl.google.com/chrome/install/ChromeStandaloneSetupArm64.exe"
      inst="$PEAR_WV/ChromeStandaloneSetupArm64.exe"
      slice="win_arm64"
      file_re="PE32\+ executable.*(ARM64|Aarch64)"
      ;;
  esac

  if [ ! -f "$inst" ]; then
    echo "=== downloading Google Chrome Windows installer ($cpu) ==="
    curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 -o "$inst.tmp" "$url" && mv -f "$inst.tmp" "$inst"
  elif [ -z "$(find "$inst" -mtime "-$PEAR_WV_MAXAGE" 2>/dev/null)" ]; then
    echo "=== cached $cpu installer is older than ${PEAR_WV_MAXAGE}d, refreshing ==="
    curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 -o "$inst.tmp" "$url" && mv -f "$inst.tmp" "$inst" \
      || { rm -f "$inst.tmp"; echo "WARN: refresh failed for $cpu, using cached installer"; }
  fi
  pear_verify_google_sig "$inst"
  ls -lh "$inst"

  stage=$(mktemp -d "$PEAR_WV/work-$cpu.XXXXXX")
  trap 'rm -rf "${stage:-}"' RETURN

  # Stage 1: standalone wrapper -> updater.7z (7z returns exit 1/2 warnings on PE headers)
  7z x -y -o"$stage/s1" "$inst" updater.7z > "$PEAR_WV/7z-$cpu-s1.log" 2>&1 || true
  [ -f "$stage/s1/updater.7z" ] || { echo "FAILED: updater.7z missing from $inst" >&2; return 1; }

  # Stage 2: updater.7z -> *_chrome_installer.exe
  7z x -y -o"$stage/s2" "$stage/s1/updater.7z" '*_chrome_installer.exe' -r > "$PEAR_WV/7z-$cpu-s2.log" 2>&1
  local ch_inst
  ch_inst=$(find "$stage/s2" -name '*_chrome_installer.exe' | head -1 || true)
  [ -n "$ch_inst" ] || { echo "FAILED: *_chrome_installer.exe missing inside updater.7z ($cpu)" >&2; return 1; }

  # Stage 3: *_chrome_installer.exe -> chrome.7z
  7z x -y -o"$stage/s3" "$ch_inst" > "$PEAR_WV/7z-$cpu-s3.log" 2>&1 || true
  c7z=$(find "$stage/s3" -iname '*.7z' | head -1 || true)
  [ -n "$c7z" ] || { echo "FAILED: embedded chrome.7z missing ($cpu)" >&2; return 1; }

  # Stage 4: chrome.7z -> Chrome-bin/*/WidevineCdm/* + chrome.dll (for official API key)
  7z x -y -o"$stage/s4" "$c7z" 'Chrome-bin/*/WidevineCdm/*' 'Chrome-bin/*/chrome.dll' > "$PEAR_WV/7z-$cpu-s4.log" 2>&1
  wv_src=$(find "$stage/s4" -maxdepth 4 -type d -name WidevineCdm | head -1 || true)
  [ -n "$wv_src" ] || { echo "FAILED: WidevineCdm directory missing from $cpu archive" >&2; return 1; }
  local chrome_dll api_key
  chrome_dll=$(find "$stage/s4" -maxdepth 4 -type f -name 'chrome.dll' | head -1 || true)
  [ -n "$chrome_dll" ] || { echo "FAILED: chrome.dll missing from $cpu archive" >&2; return 1; }
  api_key=$(python3 - "$chrome_dll" <<'PYEOF'
import re, sys
data = open(sys.argv[1], "rb").read()
keys = {m.decode() for m in re.findall(rb"(AIza[0-9A-Za-z_-]{35})\x00+[A-Za-z0-9+/]{43}=\x00+0abf020803", data)}
if len(keys) != 1:
    keys = {m.decode() for m in re.findall(rb'" for API key \x00+(AIza[0-9A-Za-z_-]{35})\x00', data)}
if len(keys) != 1:
    sys.stderr.write(f"FAILED: expected 1 Google API key in {sys.argv[1]}, found {sorted(keys)}\n")
    sys.exit(1)
print(next(iter(keys)))
PYEOF
  )
  printf '%s\n' "$api_key" > "$PEAR_WV/chrome-api-key-$cpu.txt.tmp"
  mv -f "$PEAR_WV/chrome-api-key-$cpu.txt.tmp" "$PEAR_WV/chrome-api-key-$cpu.txt"
  echo "  [$cpu] API key -> $PEAR_WV/chrome-api-key-$cpu.txt"

  dst="$PEAR_WV/extract/$cpu/WidevineCdm"
  dst_tmp="$PEAR_WV/extract/$cpu/WidevineCdm.tmp"
  mkdir -p "$PEAR_WV/extract/$cpu"
  rm -rf "$dst_tmp"
  mkdir -p "$dst_tmp/_platform_specific/$slice"
  cp -a "$wv_src/manifest.json" "$dst_tmp/"
  cp -a "$wv_src/LICENSE" "$dst_tmp/"
  cp -a "$wv_src/_platform_specific/$slice/widevinecdm.dll" "$dst_tmp/_platform_specific/$slice/"
  cp -a "$wv_src/_platform_specific/$slice/widevinecdm.dll.sig" "$dst_tmp/_platform_specific/$slice/"

  local dll="$dst_tmp/_platform_specific/$slice/widevinecdm.dll"
  local fdesc
  fdesc=$(file -b "$dll")
  echo "  [$cpu] $slice/widevinecdm.dll -> $fdesc"
  if ! printf '%s' "$fdesc" | grep -Eq "$file_re"; then
    echo "FAILED: $dll does not match expected PE arch ($file_re)" >&2
    exit 1
  fi
  [ -s "$dst_tmp/manifest.json" ] && [ -s "$dst_tmp/LICENSE" ] && [ -s "${dll}.sig" ] \
    || { echo "FAILED: incomplete WidevineCdm files for $cpu" >&2; exit 1; }

  rm -rf "$dst"
  mv "$dst_tmp" "$dst"
  rm -rf "${stage:-}"
  trap - RETURN
  echo "  [$cpu] ready: $dst"
}

for cpu in $PEAR_REQ_CPUS; do
  pear_fetch_win_cdm "$cpu"
done

echo "=== DONE (Windows Widevine CDM ready for: $PEAR_REQ_CPUS) ==="

#!/usr/bin/env bash
# Cross-compile, sign, and publish Pearmium for Windows (x64 or arm64) from the patched tree.
# Uses isolated state/win-<cpu>-* files so Windows failures never block macOS releases.
set -uo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
# systemd oneshot / transient units may omit HOME/GOCACHE, which dawn/tint's Go generator requires.
export HOME="${HOME:-$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f6 || echo "$PEAR_ROOT")}"
export GOCACHE="${GOCACHE:-$PEAR_ROOT/state/go-cache}"
mkdir -p -m 700 "$GOCACHE"
PEAR_SRC="${PEAR_SRC:-$PEAR_ROOT/chromium/src-trivalent}"
PEAR_STATE="$PEAR_ROOT/state"
PEAR_CPU="${PEAR_WIN_CPU:-x64}"
PEAR_OUT="out/PearWin_$PEAR_CPU"
PEAR_JOBS="${PEAR_JOBS:-$(pear_default_jobs)}"
PEAR_RETRY_HOURS="${PEAR_WIN_RETRY_HOURS:-20}"
PEAR_PREFIX="$PEAR_STATE/win-$PEAR_CPU"

case "$PEAR_CPU" in x64|arm64) ;; *) echo "PEAR_WIN_CPU must be x64 or arm64" >&2; exit 2 ;; esac
mkdir -p "$PEAR_STATE"

pear_version() { sed -n 's/^[A-Z]*=//p' "$PEAR_SRC/chrome/VERSION" 2>/dev/null | paste -sd. -; }
PEAR_VERSION=$(pear_version)

pear_fail() {
  echo "WINDOWS BUILD FAILED ($PEAR_CPU): $*"
  local pear_streak=1 pear_pv pear_ps
  if [ -f "$PEAR_PREFIX-last-failure" ]; then
    pear_pv=$(sed -n 's/^version=//p' "$PEAR_PREFIX-last-failure")
    pear_ps=$(sed -n 's/^streak=//p' "$PEAR_PREFIX-last-failure")
    case "$pear_ps" in ''|*[!0-9]*) pear_ps=0 ;; esac
    [ "$pear_pv" = "$PEAR_VERSION" ] && pear_streak=$((pear_ps + 1))
  fi
  {
    echo "failed_at=$(date -Is)"
    echo "reason=$(printf '%s' "$*" | tr '\r\n' '  ')"
    echo "version=${PEAR_VERSION:-unknown}"
    echo "streak=$pear_streak"
  } > "$PEAR_PREFIX-last-failure"
  bash "$PEAR_ROOT/17-publish-status.sh" >/dev/null 2>&1 || true
  exit 1
}

echo "############ pear windows build ($PEAR_CPU) $(date -Is) ############"
[ -n "$PEAR_VERSION" ] || { echo "no tree at $PEAR_SRC - nothing to build"; exit 0; }
echo "tree: $PEAR_SRC = $PEAR_VERSION"

if [ "$(cat "$PEAR_PREFIX-built-version" 2>/dev/null)" = "$PEAR_VERSION" ] && [ "${PEAR_FORCE:-0}" != "1" ]; then
  echo "Windows $PEAR_CPU $PEAR_VERSION is already published - nothing to do"
  exit 0
fi

# Only a tree that 04 patched cleanly. The stamp is parsed, never sourced.
pear_stamp="$PEAR_SRC/.pear-patches-applied"
pear_problems=$(sed -n 's/^problematic="\(.*\)"$/\1/p' "$pear_stamp" 2>/dev/null | head -1)
[ "$pear_problems" = "0" ] || pear_fail "tree is not cleanly patched (problematic='${pear_problems:-no stamp}')"

if [ -f "$PEAR_PREFIX-last-failure" ] && [ "${PEAR_FORCE:-0}" != "1" ] \
   && [ "$(sed -n 's/^version=//p' "$PEAR_PREFIX-last-failure")" = "$PEAR_VERSION" ]; then
  pear_at=$(sed -n 's/^failed_at=//p' "$PEAR_PREFIX-last-failure")
  pear_age=$(( $(date +%s) - $(date -d "$pear_at" +%s 2>/dev/null || echo 0) ))
  if [ "$pear_age" -lt $((PEAR_RETRY_HOURS * 3600)) ]; then
    echo "Windows $PEAR_VERSION failed $((pear_age / 60)) min ago; next attempt after ${PEAR_RETRY_HOURS} h (PEAR_FORCE=1 retries now)"
    exit 0
  fi
fi

exec 9>"$PEAR_STATE/build.lock"
if ! flock -n 9; then
  echo "another Pearmium build holds $PEAR_STATE/build.lock - exiting"
  exit 0
fi

if pgrep -f '[0]6-build.sh' >/dev/null 2>&1 || pgrep -f '[n]inja -C' >/dev/null 2>&1; then
  echo "another build is running - not starting a Windows build next to it"
  exit 0
fi

cd "$PEAR_SRC" || pear_fail "cannot cd to $PEAR_SRC"

echo "=== [1/6] Windows-gated deps (the release tarball has none of them) ==="
python3 "$PEAR_ROOT/fetch_mac_deps.py" --target-os win --fetch-git || pear_fail "windows dep fetch failed"
# The rc_linux DEPS hook: Chromium's own resource compiler, sha1-addressed in GCS.
# A tarball ships the .sha1 but not the binary. Fetch directly via HTTPS and
# verify sha1sum rather than calling download_from_google_storage.py, which
# shells out to vpython3 (not on systemd's PATH) and silently exits 0 on error.
pear_rc=build/toolchain/win/rc/linux64/rc
pear_rc_sha=$(tr -d '[:space:]' < "${pear_rc}.sha1" 2>/dev/null)
case "$pear_rc_sha" in
  [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
  *) pear_fail "unexpected rc.sha1: '${pear_rc_sha:-empty}'" ;;
esac
if [ ! -x "$pear_rc" ] || [ "$(sha1sum "$pear_rc" 2>/dev/null | awk '{print $1}')" != "$pear_rc_sha" ]; then
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://storage.googleapis.com/chromium-browser-clang/rc/$pear_rc_sha" \
    -o "${pear_rc}.tmp" || pear_fail "rc download failed"
  pear_rc_got=$(sha1sum "${pear_rc}.tmp" | awk '{print $1}')
  [ "$pear_rc_got" = "$pear_rc_sha" ] || { rm -f "${pear_rc}.tmp"; pear_fail "rc sha1 mismatch ($pear_rc_got != $pear_rc_sha)"; }
  chmod +x "${pear_rc}.tmp"
  mv "${pear_rc}.tmp" "$pear_rc"
fi
[ -x "$pear_rc" ] || pear_fail "rc is not executable"

# 01-fetch-source.sh writes target_os=["mac","win"] in parent .gclient, so
# future trees get the Windows clang runtime automatically; older trees (like
# 158.0.8127.107, fetched with ["mac"]) lack lib/windows/clang_rt.builtins-*.lib.
# DownloadAndUnpackClangWinRuntime extracts only the Win runtime into
# llvm-build without wiping the host clang or 03's Mach-O tools.
if ! ls third_party/llvm-build/Release+Asserts/lib/clang/*/lib/windows/clang_rt.builtins-*.lib >/dev/null 2>&1; then
  echo "  fetching clang-win-runtime-library..."
  python3 -c 'import sys; sys.path.insert(0, "tools/clang/scripts"); import update; update.DownloadAndUnpackClangWinRuntime(update.LLVM_BUILD_DIR)' \
    || pear_fail "clang win runtime download failed"
fi
ls third_party/llvm-build/Release+Asserts/lib/clang/*/lib/windows/clang_rt.builtins-*.lib >/dev/null 2>&1 \
  || pear_fail "clang_rt.builtins-*.lib still missing after download"

echo "=== [2/6] toolchain ==="
bash "$PEAR_ROOT/20-setup-win-toolchain.sh" || pear_fail "windows toolchain setup failed"

echo "=== [2b/6] Widevine CDM + Chrome API key ($PEAR_CPU) ==="
bash "$PEAR_ROOT/24-fetch-win-widevine.sh" --cpu "$PEAR_CPU" \
  || pear_fail "windows Widevine CDM / API key fetch failed"
PEAR_WIN_API_KEY_FILE="$PEAR_ROOT/widevine-win/chrome-api-key-$PEAR_CPU.txt"
if [ -z "${PEAR_GOOGLE_API_KEY:-}" ]; then
  [ -s "$PEAR_WIN_API_KEY_FILE" ] || pear_fail "missing $PEAR_WIN_API_KEY_FILE"
  PEAR_GOOGLE_API_KEY=$(tr -d '[:space:]' < "$PEAR_WIN_API_KEY_FILE")
fi
case "$PEAR_GOOGLE_API_KEY" in
  AIza*) [ "${#PEAR_GOOGLE_API_KEY}" -eq 39 ] || pear_fail "invalid PEAR_GOOGLE_API_KEY length" ;;
  *) pear_fail "invalid PEAR_GOOGLE_API_KEY" ;;
esac

echo "=== [3/6] args.gn ==="
# Quoted heredoc (nothing expands inside); target_cpu substituted via sed below.
mkdir -p "$PEAR_OUT"
cat > "$PEAR_OUT/args.gn" <<'PEAREOF'
# Pearmium for Windows, cross-compiled on Linux. Written by 23-build-win.sh.
target_os  = "win"
target_cpu = "@CPU@"
is_debug = false
is_official_build = true
is_component_build = false
chrome_pgo_phase = 0
symbol_level = 0
blink_symbol_level = 0
dcheck_always_on = false
proprietary_codecs = true
ffmpeg_branding = "Chrome"
enable_widevine = true
# Official Chrome API key extracted by 24-fetch-win-widevine.sh; client ID/secret intentionally omitted.
google_api_key = "@GOOGLE_API_KEY@"
disable_fieldtrial_testing_config = true
safe_browsing_use_unrar = false
angle_has_histograms = false
enable_vr = false
# Cap concurrent Blink/mojom Python codegen actions inside the container RAM limit.
action_pool_depth = 4
treat_warnings_as_errors = false
use_remoteexec = false
use_siso = false
# The unified system module breaks on the xwin SDK (_In_ undefined in
# corecrt_wctype.h while building //build/modules:system). Plain includes.
use_clang_modules = false
# Trivalent builds the Wasm interpreter; see 05-configure.sh.
v8_enable_drumbrake = true
PEAREOF
if [ -n "$PEAR_GOOGLE_API_KEY" ] && [[ ! "$PEAR_GOOGLE_API_KEY" =~ ^AIza[A-Za-z0-9_-]{35}$ ]]; then
  pear_fail "PEAR_GOOGLE_API_KEY failed format validation"
fi
sed -i -e "s/@CPU@/$PEAR_CPU/" -e "s/@GOOGLE_API_KEY@/$PEAR_GOOGLE_API_KEY/" "$PEAR_OUT/args.gn"
buildtools/linux64/gn gen "$PEAR_OUT" --script-executable=python3 || pear_fail "gn gen failed"

echo "=== [4/6] build ==="
nice -n 5 ionice -c2 -n5 third_party/ninja/ninja -C "$PEAR_OUT" -j "$PEAR_JOBS" chrome \
  || pear_fail "ninja build failed"

echo "=== [4b/6] inject Windows Widevine CDM ($PEAR_CPU) ==="
PEAR_WIN_WV_SRC="$PEAR_ROOT/widevine-win/extract/$PEAR_CPU/WidevineCdm"
[ -d "$PEAR_WIN_WV_SRC" ] || pear_fail "missing extracted WidevineCdm at $PEAR_WIN_WV_SRC"
rm -rf "$PEAR_OUT/WidevineCdm"
cp -a "$PEAR_WIN_WV_SRC" "$PEAR_OUT/WidevineCdm"

echo "=== [5/6] package, sign, publish ==="
PEAR_SRC="$PEAR_SRC" python3 "$PEAR_ROOT/21-package-win.py" --cpu "$PEAR_CPU" || pear_fail "packaging failed"

echo "=== [6/6] record ==="
echo "$PEAR_VERSION" > "$PEAR_PREFIX-built-version"
rm -f "$PEAR_PREFIX-last-failure"
{
  echo "succeeded_at=$(date -Is)"
  echo "version=$PEAR_VERSION"
} > "$PEAR_PREFIX-last-success"
bash "$PEAR_ROOT/17-publish-status.sh" >/dev/null 2>&1 || true
echo "############ WINDOWS BUILD COMPLETE: $PEAR_VERSION ($PEAR_CPU) ############"

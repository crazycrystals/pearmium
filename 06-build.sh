#!/usr/bin/env bash
# Build Chromium.app for macOS (arm64 or macOS 12 x64).
set -uo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_SRC="${PEAR_SRC:-$PEAR_ROOT/chromium/src-trivalent}"
PEAR_MAC_CPU="${PEAR_MAC_CPU:-arm64}"
case "$PEAR_MAC_CPU" in arm64|x64) ;; *) echo "PEAR_MAC_CPU must be arm64 or x64" >&2; exit 2 ;; esac
PEAR_OUT="${PEAR_OUT:-out/PearMac_${PEAR_MAC_CPU}}"
PEAR_JOBS="${PEAR_JOBS:-$(pear_default_jobs)}"
PEAR_TARGET="${PEAR_TARGET:-chrome}"
PEAR_LOGS="$PEAR_ROOT/logs"
if [ "$PEAR_MAC_CPU" = "arm64" ]; then
  PEAR_MEMLOG="$PEAR_LOGS/06-memory.log"
else
  PEAR_MEMLOG="$PEAR_LOGS/06-memory-${PEAR_MAC_CPU}.log"
fi
PEAR_BUILDLOG="$PEAR_LOGS/06-build.log"

mkdir -p "$PEAR_LOGS"
cd "$PEAR_SRC"

PEAR_TREE_VERSION=$(awk -F= '/^MAJOR=/{a=$2} /^MINOR=/{b=$2} /^BUILD=/{c=$2} /^PATCH=/{d=$2}
  END{printf "%s.%s.%s.%s", a, b, c, d}' chrome/VERSION 2>/dev/null)
echo "############################################################"
echo "  Chromium ${PEAR_TREE_VERSION:-UNKNOWN} -> macOS ${PEAR_MAC_CPU}"
echo "  target : $PEAR_TARGET"
echo "  jobs   : $PEAR_JOBS"
echo "  out    : $PEAR_OUT"
echo "  started: $(date -Is)"
echo "############################################################"

# ---- background memory watchdog ----------------------------------------
(
  pear_peak=0
  while true; do
    pear_used_mb=$(free -m | awk '/^Mem:/ {print $3}')
    pear_avail_mb=$(free -m | awk '/^Mem:/ {print $7}')
    if [ "$pear_used_mb" -gt "$pear_peak" ]; then pear_peak=$pear_used_mb; fi
    pear_flag=""
    if [ "$pear_avail_mb" -lt 6000 ]; then pear_flag="  <<< LOW MEMORY WARNING"; fi
    if [ "$pear_avail_mb" -lt 3000 ]; then pear_flag="  <<< CRITICAL, OOM IMMINENT"; fi
    echo "$(date +%H:%M:%S) used=${pear_used_mb}MB avail=${pear_avail_mb}MB peak=${pear_peak}MB${pear_flag}"
    sleep 5
  done
) > "$PEAR_MEMLOG" 2>&1 &
PEAR_MONITOR_PID=$!
echo "memory watchdog pid=$PEAR_MONITOR_PID -> $PEAR_MEMLOG"

pear_cleanup() {
  kill "$PEAR_MONITOR_PID" 2>/dev/null || true
}
trap pear_cleanup EXIT

# ---- the actual build --------------------------------------------------
# nice/ionice so the box stays responsive for inspection.
nice -n 5 ionice -c2 -n5 \
  third_party/ninja/ninja -C "$PEAR_OUT" -j "$PEAR_JOBS" "$PEAR_TARGET"
PEAR_RC=$?

echo
echo "############################################################"
echo "  ninja exit code: $PEAR_RC"
echo "  finished: $(date -Is)"
echo "  peak memory: $(grep -o 'peak=[0-9]*MB' "$PEAR_MEMLOG" | tail -1)"
echo "############################################################"

if [ "$PEAR_RC" -eq 0 ]; then
  # Remove stray bundles from any previous brand name while keeping current helper bundles.
  PEAR_BRAND=$(sed -n 's/^PRODUCT_FULLNAME=//p' chrome/app/theme/chromium/BRANDING 2>/dev/null | head -1)
  if [ -z "$PEAR_BRAND" ] || [[ ! "$PEAR_BRAND" =~ ^[A-Za-z0-9._\ -]+$ ]]; then
    echo "FATAL: missing or invalid PRODUCT_FULLNAME in BRANDING: '$PEAR_BRAND'" >&2
    exit 1
  fi
  find "$PEAR_OUT" -maxdepth 1 -type d -name '*.app' \
       ! -name "$PEAR_BRAND.app" ! -name "$PEAR_BRAND *.app" -print0 2>/dev/null |
    while IFS= read -r -d '' pear_stale; do
      echo "  removing stale bundle from previous brand: $(basename "$pear_stale")"
      rm -rf "$pear_stale"
    done

  echo "=== build artifacts ==="
  PEAR_APP="$PEAR_OUT/$PEAR_BRAND.app"
  if [ -d "$PEAR_APP" ]; then
    du -sh "$PEAR_APP"
    echo "=== verify it is really $PEAR_MAC_CPU Mach-O ==="
    PEAR_BIN_INFO=$(file "$PEAR_APP/Contents/MacOS/$PEAR_BRAND" 2>/dev/null || true)
    echo "$PEAR_BIN_INFO"
    PEAR_WANT_ARCH="arm64"
    [ "$PEAR_MAC_CPU" = "x64" ] && PEAR_WANT_ARCH="x86_64"
    if ! printf '%s' "$PEAR_BIN_INFO" | grep -q "$PEAR_WANT_ARCH"; then
      echo "FAILED: $PEAR_APP/Contents/MacOS/$PEAR_BRAND is not $PEAR_WANT_ARCH" >&2
      PEAR_RC=1
    fi
  else
    echo "no $PEAR_BRAND.app produced (check target)"
  fi
fi

exit "$PEAR_RC"

#!/usr/bin/env bash
# Generate the macOS build configuration (arm64 or macOS 12 x64).
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_SRC="${PEAR_SRC:-$PEAR_ROOT/chromium/src-trivalent}"
PEAR_MAC_CPU="${PEAR_MAC_CPU:-arm64}"
case "$PEAR_MAC_CPU" in arm64|x64) ;; *) echo "PEAR_MAC_CPU must be arm64 or x64" >&2; exit 2 ;; esac
PEAR_OUT="${PEAR_OUT:-out/PearMac_${PEAR_MAC_CPU}}"
# Intel x64 targets macOS 12; arm64 uses upstream default (13.0).
if [ -z "${PEAR_MAC_DEPLOYMENT_TARGET:-}" ] && [ "$PEAR_MAC_CPU" = "x64" ]; then
  PEAR_MAC_DEPLOYMENT_TARGET="12.0"
fi
PEAR_THINLTO_JOBS="${PEAR_THINLTO_JOBS:-$(pear_default_thinlto_jobs)}"
PEAR_ACTION_POOL="${PEAR_ACTION_POOL:-$(pear_default_action_pool)}"
PEAR_API_KEY_FILE="$PEAR_ROOT/widevine/chrome-api-key.txt"
if [ -z "${PEAR_GOOGLE_API_KEY:-}" ]; then
  [ -s "$PEAR_API_KEY_FILE" ] || { echo "FATAL: missing $PEAR_API_KEY_FILE (run 02-fetch-widevine.sh or set PEAR_GOOGLE_API_KEY)" >&2; exit 1; }
  PEAR_GOOGLE_API_KEY=$(tr -d '[:space:]' < "$PEAR_API_KEY_FILE")
fi
case "$PEAR_GOOGLE_API_KEY" in
  AIza*) [ "${#PEAR_GOOGLE_API_KEY}" -eq 39 ] || { echo "FATAL: invalid PEAR_GOOGLE_API_KEY length" >&2; exit 1; } ;;
  *) echo "FATAL: invalid PEAR_GOOGLE_API_KEY" >&2; exit 1 ;;
esac

cd "$PEAR_SRC"

echo "=== [1/4] cap ThinLTO parallelism ==="
if grep -q 'thinlto-jobs=all' build/config/compiler/BUILD.gn; then
  sed -i "s/-Wl,--thinlto-jobs=all/-Wl,--thinlto-jobs=$PEAR_THINLTO_JOBS/" \
    build/config/compiler/BUILD.gn
  echo "  capped ThinLTO jobs at $PEAR_THINLTO_JOBS"
else
  echo "  already capped:"
fi
grep -n "thinlto-jobs" build/config/compiler/BUILD.gn
# Shared tree: cap lld-link ThinLTO jobs for Windows builds too.
sed -i "s|\"/opt:lldltojobs=all\"|\"/opt:lldltojobs=$PEAR_THINLTO_JOBS\"|" \
  build/config/compiler/BUILD.gn
grep -n "lldltojobs" build/config/compiler/BUILD.gn

echo "=== [2/4] write args.gn ==="
mkdir -p "$PEAR_OUT"
cat > "$PEAR_OUT/args.gn" <<'PEAREOF'
# Chromium for macOS (@CPU@), cross-compiled on Linux x86_64
# Ref: https://gn.googlesource.com/gn/+/main/docs/reference.md

target_os  = "mac"
target_cpu = "@CPU@"
@DEPLOY_TARGET@

# Required when cross-compiling on Linux with a hermetic SDK (build/config/mac/mac_sdk.gni).
use_system_xcode = false

is_debug                  = false
is_official_build         = true
is_component_build        = false

# Enable InstalledVersionPoller without is_chrome_branded (keeping Keychain ACL intact).
enable_update_notifications = true
chrome_pgo_phase          = 0
symbol_level              = 0
blink_symbol_level        = 0
dcheck_always_on          = false
enable_iterator_debugging = false
enable_dsyms              = false

proprietary_codecs = true
ffmpeg_branding    = "Chrome"
enable_widevine    = true

# Official Chrome API key extracted by 02-fetch-widevine.sh; client ID/secret intentionally omitted.
google_api_key = "@GOOGLE_API_KEY@"

disable_fieldtrial_testing_config = true
safe_browsing_use_unrar           = false
angle_has_histograms              = false
enable_vr                         = false
v8_enable_drumbrake               = true

# Cap concurrent Blink/mojom Python codegen actions (~1.5-2.5 GB each) inside host RAM limits.
action_pool_depth = @ACTION_POOL@

treat_warnings_as_errors = false
use_remoteexec           = false
use_siso                 = false
PEAREOF

if [ -n "$PEAR_GOOGLE_API_KEY" ] && [[ ! "$PEAR_GOOGLE_API_KEY" =~ ^AIza[A-Za-z0-9_-]{35}$ ]]; then
  echo "FATAL: PEAR_GOOGLE_API_KEY failed format validation" >&2
  exit 1
fi
sed -i -e "s/@CPU@/$PEAR_MAC_CPU/g" -e "s/@GOOGLE_API_KEY@/$PEAR_GOOGLE_API_KEY/g" -e "s/@ACTION_POOL@/$PEAR_ACTION_POOL/g" "$PEAR_OUT/args.gn"
if [ -n "${PEAR_MAC_DEPLOYMENT_TARGET:-}" ]; then
  if [[ ! "$PEAR_MAC_DEPLOYMENT_TARGET" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "FATAL: PEAR_MAC_DEPLOYMENT_TARGET failed format validation: $PEAR_MAC_DEPLOYMENT_TARGET" >&2
    exit 1
  fi
  sed -i "s|@DEPLOY_TARGET@|mac_deployment_target = \"$PEAR_MAC_DEPLOYMENT_TARGET\"\nmac_min_system_version = \"$PEAR_MAC_DEPLOYMENT_TARGET\"|" "$PEAR_OUT/args.gn"
else
  sed -i '/^@DEPLOY_TARGET@$/d' "$PEAR_OUT/args.gn"
fi
sed 's/\(google_api_key[^=]*=\).*/\1 "<redacted>"/' "$PEAR_OUT/args.gn"

echo "=== [3/4] gn gen ==="
buildtools/linux64/gn gen "$PEAR_OUT" --script-executable=python3

echo "=== [4/4] verify generated toolchain really targets Mach-O $PEAR_MAC_CPU ==="
echo "--- gn args summary (key values) ---"
buildtools/linux64/gn args "$PEAR_OUT" --list --short 2>/dev/null | \
  grep -E "^(target_os|target_cpu|mac_deployment_target|mac_min_system_version|is_official_build|use_thin_lto|symbol_level|enable_widevine|use_system_xcode|use_lld|is_component_build|mac_sdk_path|use_siso) " || true

echo "--- target count ---"
buildtools/linux64/gn ls "$PEAR_OUT" 2>/dev/null | wc -l

echo "=== CONFIGURE COMPLETE ==="

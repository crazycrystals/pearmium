#!/usr/bin/env bash
# Extract the macOS Widevine CDMs (arm64 + x64) from Google's official Chrome DMG.
# The CDM is proprietary and cannot be redistributed; this pulls it directly
# from Google for local use only.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_WV="$PEAR_ROOT/widevine"
PEAR_DMG="$PEAR_WV/googlechrome.dmg"
PEAR_URL="https://dl.google.com/chrome/mac/universal/stable/GGRO/googlechrome.dmg"

mkdir -p "$PEAR_WV"
cd "$PEAR_WV"

# Widevine releases on its own cadence; refresh cached DMG after PEAR_WV_MAXAGE days.
PEAR_WV_MAXAGE="${PEAR_WV_MAXAGE:-30}"
if [ ! -f "$PEAR_DMG" ]; then
  echo "=== downloading Chrome DMG (universal) ==="
  curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 -o "$PEAR_DMG.new" "$PEAR_URL" \
    && mv -f "$PEAR_DMG.new" "$PEAR_DMG"
elif [ -z "$(find "$PEAR_DMG" -mtime "-$PEAR_WV_MAXAGE" 2>/dev/null)" ]; then
  echo "=== cached DMG is older than ${PEAR_WV_MAXAGE}d, refreshing ==="
  curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 -o "$PEAR_DMG.new" "$PEAR_URL" \
    && mv -f "$PEAR_DMG.new" "$PEAR_DMG" \
    || { rm -f "$PEAR_DMG.new"; echo "WARN: refresh failed, using the cached DMG"; }
fi
if [ -n "${PEAR_DMG_SHA256:-}" ]; then
  PEAR_DMG_GOT=$(sha256sum "$PEAR_DMG" | awk '{ print $1 }')
  if [ "${PEAR_DMG_GOT,,}" != "${PEAR_DMG_SHA256,,}" ]; then
    echo "FATAL: DMG SHA-256 mismatch (expected $PEAR_DMG_SHA256, got $PEAR_DMG_GOT)" >&2
    exit 1
  fi
  echo "=== verified DMG sha256 ($PEAR_DMG_GOT) ==="
fi
if command -v codesign >/dev/null 2>&1; then
  echo "=== verifying DMG code signature (Google LLC Team ID) ==="
  codesign --verify --verbose=2 -R "=anchor apple generic and certificate leaf[subject.OU] = EQHXZ8M8AV" "$PEAR_DMG"
elif [ -z "${PEAR_DMG_SHA256:-}" ]; then
  if [ "${PEAR_ALLOW_UNVERIFIED_DMG:-0}" != "1" ]; then
    echo "FATAL: codesign unavailable on Linux; set PEAR_DMG_SHA256 (or PEAR_ALLOW_UNVERIFIED_DMG=1 for initial hash capture)" >&2
    exit 1
  fi
  echo "WARN: proceeding with unverified DMG (PEAR_ALLOW_UNVERIFIED_DMG=1)" >&2
fi
sha256sum "$PEAR_DMG" > "$PEAR_DMG.sha256.tmp" && mv -f "$PEAR_DMG.sha256.tmp" "$PEAR_DMG.sha256"
ls -lh "$PEAR_DMG"

echo "=== inspecting DMG ==="
7z l "$PEAR_DMG" 2>/dev/null | head -30 || true

echo "=== extracting ==="
rm -rf "$PEAR_WV/extract"
mkdir -p "$PEAR_WV/extract"
# DMG -> HFS partition -> contents
7z x -y -o"$PEAR_WV/extract" "$PEAR_DMG" > "$PEAR_WV/7z-stage1.log" 2>&1 || true
find "$PEAR_WV/extract" -maxdepth 2 | head -20

# If we got an .hfs image, unpack that too
PEAR_HFS=$(find "$PEAR_WV/extract" -maxdepth 2 -iname '*.hfs' -o -maxdepth 2 -iname '*.hfsx' | head -1 || true)
if [ -n "$PEAR_HFS" ]; then
  echo "=== stage2: unpacking $PEAR_HFS ==="
  rm -rf "$PEAR_WV/extract2"
  7z x -y -o"$PEAR_WV/extract2" "$PEAR_HFS" > "$PEAR_WV/7z-stage2.log" 2>&1 || true
fi

echo "=== hunting for the widevine pear ==="
find "$PEAR_WV" -iname '*widevine*' 2>/dev/null | head -20

# Select explicit arm64/x64 CDM slices from the universal DMG rather than first find hit.
mapfile -t PEAR_CDM_ALL < <(find "$PEAR_WV" -iname 'libwidevinecdm.dylib' 2>/dev/null | sort)
if [ "${#PEAR_CDM_ALL[@]}" -eq 0 ]; then
  echo "FAILED: no libwidevinecdm.dylib anywhere under $PEAR_WV" >&2
  echo "  the DMG layout probably changed; inspect $PEAR_WV/7z-stage*.log" >&2
  exit 1
fi

pear_select_cdm() {
  local want_dir="$1" want_arch="$2" label="$3" cdm="" pear_c
  for pear_c in "${PEAR_CDM_ALL[@]}"; do
    case "$pear_c" in */_platform_specific/${want_dir}/*) cdm="$pear_c"; break ;; esac
  done
  # Fallback to file(1) arch match if Google renames _platform_specific subdirs.
  if [ -z "$cdm" ]; then
    for pear_c in "${PEAR_CDM_ALL[@]}"; do
      if file "$pear_c" | grep -q "$want_arch"; then cdm="$pear_c"; break; fi
    done
  fi
  if [ -z "$cdm" ]; then
    echo "FAILED: found ${#PEAR_CDM_ALL[@]} CDM(s) but none is $label ($want_arch):" >&2
    for pear_c in "${PEAR_CDM_ALL[@]}"; do echo "    $pear_c" >&2; done
    exit 1
  fi
  echo "selected $label CDM out of ${#PEAR_CDM_ALL[@]} candidate(s)"
  echo "cdm ($label): $cdm"
  ls -lh "$cdm"
  /usr/bin/file "$cdm" 2>/dev/null || file "$cdm"

  if ! file "$cdm" | grep -q "$want_arch"; then
    echo "FAILED: $cdm is not $want_arch" >&2
    exit 1
  fi
}

pear_select_cdm "mac_arm64" "arm64"  "arm64"
pear_select_cdm "mac_x64"   "x86_64" "x64"

echo "=== extracting official Chrome API key ==="
PEAR_CHROME_FW=$(find "$PEAR_WV/extract" -type f -name 'Google Chrome Framework' 2>/dev/null | head -1 || true)
[ -n "$PEAR_CHROME_FW" ] || { echo "FAILED: Google Chrome Framework missing under $PEAR_WV/extract" >&2; exit 1; }
PEAR_API_KEY=$(python3 - "$PEAR_CHROME_FW" <<'PYEOF'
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
printf '%s\n' "$PEAR_API_KEY" > "$PEAR_WV/chrome-api-key.txt.tmp"
mv -f "$PEAR_WV/chrome-api-key.txt.tmp" "$PEAR_WV/chrome-api-key.txt"
echo "wrote $PEAR_WV/chrome-api-key.txt"

echo "=== DONE (arm64 + x64 CDMs + Chrome API key ready) ==="

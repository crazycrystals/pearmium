#!/usr/bin/env bash
# Apply Trivalent/Vanadium patches (excluding Linux-specific ones) plus Pearmium patches, then rebrand.
# Ref: https://github.com/secureblue/Trivalent (copr_script.sh defines patch ordering: vanadium before trivalent).
set -uo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_SRC="${PEAR_SRC:-$PEAR_ROOT/chromium/src-trivalent}"
PEAR_PATCHES="$PEAR_ROOT/patches"
PEAR_TRIVALENT="${PEAR_TRIVALENT:-$PEAR_ROOT/trivalent}"
PEAR_KNOWN="$PEAR_PATCHES/trivalent-known-patches.txt"
PEAR_STAMP="$PEAR_SRC/.pear-patches-applied"
# Must match Trivalent's _default_patch_fuzz for both forward apply and reverse check.
PEAR_FUZZ="${PEAR_FUZZ:-0}"

# ---------------------------------------------------------------- exclusions
pear_excluded() {
  case "$1" in
    # trivalent/linux/
    linux-gpu-sandbox.patch) echo "linux-only GPU sandbox; angle::IsAMD has no mac equivalent"; return 0 ;;
    linux-gpu-sandbox-seccomp-adjustments.patch) echo "linux seccomp sandbox companion to linux-gpu-sandbox"; return 0 ;;
    configure-gpu-features.patch) echo "Linux GPU feature flags (ozone/vaapi)"; return 0 ;;
    fix-singleton-hostname.patch) echo "Linux singleton socket hostname handling"; return 0 ;;
    disable-global-shortcuts-portal.patch) echo "xdg-desktop-portal; Linux only"; return 0 ;;
    classic-theme-by-default.patch) echo "GTK/Linux theming default"; return 0 ;;
    build-hardening.patch) echo "Linux toolchain/linker hardening flags"; return 0 ;;
    # trivalent/fixes/
    remove-sysroot-dependency.patch) echo "Linux sysroot; we use the hermetic mac SDK"; return 0 ;;
    use-cwd-for-gclient-path.patch) echo "COPR build-layout assumption"; return 0 ;;
    # trivalent/security/ (Linux network-service sandbox)
    disable-gssapi-to-enable-network-service-sandbox.patch) echo "Linux network-service sandbox prerequisite"; return 0 ;;
    network-service-sandbox-config.patch) echo "Linux network-service sandbox config"; return 0 ;;
    # trivalent/ugc/
    trivalent-faq-page.patch) echo "replaced by pearmium-faq-page.patch"; return 0 ;;
    # third_party/vanadium/ (Linux seccomp W^X)
    [0-9][0-9][0-9][0-9]-Support-restriction-of-dynamic-code.patch) echo "seccomp W^X; no Darwin equivalent"; return 0 ;;
    0227-Restriction-of-dynamic-code-execution-via-seccomp-bp.patch|modified-Restriction-of-dynamic-code-execution-via-seccomp-bp.patch) echo "seccomp W^X; no Darwin equivalent"; return 0 ;;
  esac
  return 1
}

# Match copr_script.sh order: vanadium first, then trivalent (both root and subdir), sorted by basename.
pear_enumerate() {
  local f
  for f in "$PEAR_TRIVALENT"/patches/third_party/vanadium/*.patch; do
    [ -e "$f" ] && printf 'vanadium %s\n' "$(basename "$f")"
  done | LC_ALL=C sort -k2
  { for f in "$PEAR_TRIVALENT"/patches/trivalent/*.patch; do
      [ -e "$f" ] && printf 'trivalent %s\n' "$(basename "$f")"
    done
    for f in "$PEAR_TRIVALENT"/patches/trivalent/*/*.patch; do
      [ -e "$f" ] && printf 'trivalent %s\n' "$(basename "$f")"
    done; } | LC_ALL=C sort -k2
}

# Resolve a basename back to a full path (the group dirs are flat namespaces).
pear_resolve() {
  local pear_base="$1" pear_hit
  pear_hit=$(find "$PEAR_TRIVALENT/patches" -name "$pear_base" -type f 2>/dev/null | head -1)
  printf '%s' "$pear_hit"
}

# `--list` regenerates the bookkeeping manifest. Kept in this script so the
# generator and the consumer cannot disagree about ordering.
if [ "${1:-}" = "--list" ]; then
  pear_enumerate
  exit 0
fi

[ -d "$PEAR_TRIVALENT/patches" ] || { echo "no Trivalent checkout at $PEAR_TRIVALENT" >&2; exit 1; }
[ -f "$PEAR_KNOWN" ] || { echo "missing manifest $PEAR_KNOWN" >&2; exit 1; }
[ -d "$PEAR_SRC" ] || { echo "no source tree at $PEAR_SRC" >&2; exit 1; }

# ------------------------------------------------- gate: unclassified patches
echo "############ TRIVALENT PATCH SET RECONCILIATION ############"
pear_have=$(pear_enumerate)
pear_known=$(grep -v '^#' "$PEAR_KNOWN" | grep -v '^[[:space:]]*$')
pear_added=$(comm -13 <(printf '%s\n' "$pear_known" | LC_ALL=C sort) <(printf '%s\n' "$pear_have" | LC_ALL=C sort))
pear_removed=$(comm -23 <(printf '%s\n' "$pear_known" | LC_ALL=C sort) <(printf '%s\n' "$pear_have" | LC_ALL=C sort))
echo "  trivalent checkout : $(printf '%s\n' "$pear_have" | grep -c .) patches"
echo "  known manifest     : $(printf '%s\n' "$pear_known" | grep -c .) patches"

if [ -n "$pear_added" ] || [ -n "$pear_removed" ]; then
  echo
  echo "  PATCH SET CHANGED - refusing to guess."
  [ -n "$pear_added" ]   && { echo "  ADDED upstream (must be classified by a human):"; printf '%s\n' "$pear_added"   | sed 's/^/    + /'; }
  [ -n "$pear_removed" ] && { echo "  REMOVED upstream (drop from the manifest, and from the"; \
                              echo "  exclusion list in this script if it was excluded):";      \
                              printf '%s\n' "$pear_removed" | sed 's/^/    - /'; }
  echo
  echo "  To reconcile:"
  echo "    1. Classify each added patch (skip Linux-only or incompatible ones in pear_excluded())."
  echo "    2. Regenerate: 04-apply-patches.sh --list > patches/trivalent-known-patches.txt"
  echo "    3. Deploy: 16-deploy-to-box.sh"
  exit 1
fi
echo "  patch set matches the manifest - proceeding"

cd "$PEAR_SRC"
find . -name '*.rej' -o -name '*.orig' 2>/dev/null | while read -r pear_corpse; do
  echo "  clearing stale $pear_corpse"
  rm -f "$pear_corpse"
done

pear_ok=0
pear_fail=0
pear_skip=0
pear_excl=0
pear_failed_list=""

PEAR_DRY_LOG=$(mktemp /tmp/pear-dry.XXXXXX)
PEAR_APPLY_LOG=$(mktemp /tmp/pear-apply.XXXXXX)
trap 'rm -f "$PEAR_DRY_LOG" "$PEAR_APPLY_LOG"' EXIT

apply_pear_patch() {
  local pear_file="$1"
  local pear_name
  pear_name="$(basename "$pear_file")"
  if [ ! -f "$pear_file" ]; then
    echo "  MISSING: $pear_file"
    pear_fail=$((pear_fail+1)); pear_failed_list="$pear_failed_list $pear_name(missing)"
    return
  fi
  # Idempotency: if it reverse-applies cleanly it is already in the tree.
  if patch -p1 -R --dry-run --fuzz="$PEAR_FUZZ" -i "$pear_file" > /dev/null 2>&1; then
    pear_skip=$((pear_skip+1))
    return
  fi
  if patch -p1 --dry-run --fuzz="$PEAR_FUZZ" -i "$pear_file" > "$PEAR_DRY_LOG" 2>&1; then
    patch -p1 --fuzz="$PEAR_FUZZ" -i "$pear_file" > "$PEAR_APPLY_LOG" 2>&1
    # Report fuzz explicitly. A fuzzed hunk is where a wrong-but-plausible
    # landing happens, so it should be visible rather than buried in "clean".
    if grep -q "with fuzz" "$PEAR_APPLY_LOG"; then
      echo "  FUZZED  $pear_name ($(grep -c 'with fuzz' "$PEAR_APPLY_LOG") hunk(s))"
    fi
    pear_ok=$((pear_ok+1))
  else
    # Only treat as already-applied when reverse heuristic triggered AND no hunk failed.
    if grep -q "Reversed (or previously applied) patch detected" "$PEAR_DRY_LOG" \
       && ! grep -qE "FAILED|can't find file|No file to patch" "$PEAR_DRY_LOG"; then
      pear_skip=$((pear_skip+1))
      return
    fi
    echo "  FAILED  $pear_name"
    grep -E "FAILED|Hunk #|can't find file|No file to patch" "$PEAR_DRY_LOG" | head -8 | sed 's/^/      /'
    # Apply anyway so the damage is inspectable rather than invisible.
    patch -p1 --fuzz="$PEAR_FUZZ" --forward -i "$pear_file" > "$PEAR_APPLY_LOG" 2>&1
    echo "      failed hunks: $(grep -c 'FAILED' "$PEAR_APPLY_LOG" || true)"
    pear_fail=$((pear_fail+1)); pear_failed_list="$pear_failed_list $pear_name"
  fi
}

echo
echo "############ TRIVALENT PATCHES (vanadium 2000+, then trivalent 3000+) ############"
while read -r pear_group pear_base; do
  [ -n "${pear_base:-}" ] || continue
  if pear_reason=$(pear_excluded "$pear_base"); then
    printf '  SKIP    %-58s %s\n' "$pear_base" "($pear_reason)"
    pear_excl=$((pear_excl+1))
    continue
  fi
  pear_path=$(pear_resolve "$pear_base")
  if [ -z "$pear_path" ]; then
    echo "  MISSING $pear_base (in manifest but not on disk)"
    pear_fail=$((pear_fail+1)); pear_failed_list="$pear_failed_list $pear_base(missing)"
    continue
  fi
  if [ "$pear_base" = "0313-Cap-navigator.languages-at-the-MaxAcceptLanguage-set.patch" ] \
     && [ ! -f "$PEAR_SRC/third_party/blink/tools/blinkpy/presubmit/audit_non_blink_usage.py" ]; then
    pear_tmp=$(mktemp /tmp/pear-patch.XXXXXX)
    awk '/^diff --git a\/third_party\/blink\/tools\//{skip=1} skip && /^diff --git / && !/^diff --git a\/third_party\/blink\/tools\//{skip=0} !skip' "$pear_path" > "$pear_tmp"
    apply_pear_patch "$pear_tmp"
    rm -f "$pear_tmp"
    continue
  fi
  apply_pear_patch "$pear_path"
done <<< "$pear_have"

echo
echo "############ OUR OWN PATCHES (applied AFTER Trivalent's) ############"

# Guard kNetworkServiceSandboxEnabled added by ui/add-new-prefs.patch (IS_WIN || IS_LINUX in pref_names.h).
apply_pear_patch "$PEAR_PATCHES/pearmium-trivalent-mac-prefs-guard.patch"

# Re-enable Manifest V2 extensions.
apply_pear_patch "$PEAR_PATCHES/pearmium-enable-mv2.patch"

# Force BUNDLE_WIDEVINE_CDM=1 in buildflags.h (authoritative over gn args).
apply_pear_patch "$PEAR_PATCHES/widevine-bundle-flag.patch"

# Implement updater::CurrentlyInstalledVersion() on macOS for UpgradeDetector (paired with enable_update_notifications=true).
apply_pear_patch "$PEAR_PATCHES/pearmium-upgrade-detector-mac.patch"

# Use version_updater_basic.cc on macOS when !enable_updater so chrome://settings/help skips Omaha error 0.
apply_pear_patch "$PEAR_PATCHES/pearmium-mac-version-updater-basic.patch"

# Hand staged macOS relaunch-to-update back to Pearmium Updater (must apply after pearmium-upgrade-detector-mac.patch).
apply_pear_patch "$PEAR_PATCHES/pearmium-staged-update-relaunch-mac.patch"

# Windows cross-compile fixes (applied to shared tree; inert on macOS).
apply_pear_patch "$PEAR_PATCHES/pearmium-trivalent-win-filepath.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-cross-no-debugger-dlls.patch"

# Refuse elevated/root launch and filter browser CLI flags to an explicit allowlist.
apply_pear_patch "$PEAR_PATCHES/pearmium-startup-hardening.patch"

# Enable DrumBrake Wasm interpreter by default under --jitless (preserves ACG + CET).
apply_pear_patch "$PEAR_PATCHES/pearmium-drumbrake-default.patch"

# Default biometric/Windows Hello re-auth before password filling on desktop.
apply_pear_patch "$PEAR_PATCHES/pearmium-win-hello-biometric-default.patch"

# Enable Windows Isolated Browser (token security attribute, DACL lockdown, sanitized env).
apply_pear_patch "$PEAR_PATCHES/pearmium-win-isolated-browser.patch"

# Tier 1 Windows session-exfil hardening (encrypted-only sessions, no user roots, disable recovery CRX,
# unisolated external shell/child launches, disable legacy v10 DPAPI key when App-Bound is supported,
# encrypted LevelDB Local Storage/Session Storage/IndexedDB, stub/browser mitigation hardening).
apply_pear_patch "$PEAR_PATCHES/pearmium-win-encrypt-session-storage.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-no-user-roots.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-disable-recovery-crx.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-unisolated-shell-launch.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-disable-v10-dpapi.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-encrypt-leveldb.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-stub-hardening.patch"

# Tier 2 Windows dedicated-identity isolation (opt-in via HKLM DedicatedIdentityEnabled=1).
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier2-dedicated-identity.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier2-paths-and-dropbox.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier2-process-singleton.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier2-ux-and-migration.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier2-pwa-and-taskbar.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier2-multiuser-isolation.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier2-file-dialog-broker.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-staged-update-relaunch.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier3-memory-hygiene.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier3-tpm-pcr-binding.patch"
apply_pear_patch "$PEAR_PATCHES/pearmium-win-tier3-cookie-zeroize-and-watchdog.patch"

# chrome://pearmium-faq page.
apply_pear_patch "$PEAR_PATCHES/pearmium-faq-page.patch"

# Cleanroom Helium-style anti-fingerprinting (session-scoped noise, default ON).
apply_pear_patch "$PEAR_PATCHES/helium-noise-core.patch"
apply_pear_patch "$PEAR_PATCHES/helium-canvas-noise.patch"
apply_pear_patch "$PEAR_PATCHES/helium-audio-noise.patch"
apply_pear_patch "$PEAR_PATCHES/helium-hardware-concurrency.patch"
apply_pear_patch "$PEAR_PATCHES/helium-token-store.patch"
apply_pear_patch "$PEAR_PATCHES/helium-noise-ipc.patch"

# Vendor Brave Containers (MPL-2.0) into $PEAR_SRC/brave/ so upstream
# "brave/..." include paths resolve while preserving license isolation.
if [ -d "$PEAR_ROOT/third_party/brave_containers/components/containers" ]; then
  mkdir -p "$PEAR_SRC/brave"
  cp -a "$PEAR_ROOT/third_party/brave_containers/browser" \
        "$PEAR_ROOT/third_party/brave_containers/components" \
        "$PEAR_ROOT/third_party/brave_containers/LICENSE" \
        "$PEAR_ROOT/third_party/brave_containers/README.md" \
        "$PEAR_SRC/brave/"
  echo "  synced Brave Containers (MPL-2.0) -> $PEAR_SRC/brave/"
  apply_pear_patch "$PEAR_PATCHES/brave-containers-integration.patch"
  apply_pear_patch "$PEAR_PATCHES/pearmium-containers-ui.patch"
  apply_pear_patch "$PEAR_PATCHES/pearmium-containers-tab-menu.patch"
  apply_pear_patch "$PEAR_PATCHES/pearmium-containers-cli.patch"
  apply_pear_patch "$PEAR_PATCHES/pearmium-containers-settings-page.patch"
  apply_pear_patch "$PEAR_PATCHES/pearmium-containers-core-nav.patch"
  apply_pear_patch "$PEAR_PATCHES/pearmium-containers-ux-parity.patch"
fi

# Chromium 156+ v8/BUILD.gn regression: snapshot_blob.bin needs :v8_snapshot in public_deps.
if grep -qF '":v8_snapshot"' "$PEAR_SRC/v8/BUILD.gn"; then
  pear_v8_fix=$(cd "$PEAR_SRC" && python3 -c "
import re, sys
t = open('v8/BUILD.gn').read()
# Find the 'group(\"v8\")' block and move :v8_snapshot from deps to public_deps
pat = re.compile(r'(  group\(\"v8\"\) \{\n    deps = \[)(.*?)(    \]\n    public_deps = \[)', re.DOTALL)
m = pat.search(t)
if m and '\":v8_snapshot\"' in m.group(2) and '\":v8_snapshot\"' not in t[m.end():m.end()+200]:
    new_deps = m.group(2).replace('      \":v8_snapshot\",\n', '')
    new = m.group(1) + new_deps + m.group(3).rstrip() + '\n      \":v8_snapshot\",'
    t = t[:m.start()] + new + t[m.end():]
    open('v8/BUILD.gn','w').write(t)
    print('  moved v8_snapshot to public_deps in v8/BUILD.gn (156 regression)')
else:
    print('  v8_snapshot is already in public_deps or pattern not found -- skipping')
")
  echo "$pear_v8_fix"
fi

echo
echo "############ BRANDING ############"
# Idempotent sed branding (overrides Trivalent's PRODUCT_FULLNAME=Trivalent).
PEAR_BRAND="${PEAR_BRAND:-Pearmium}"
if ! printf '%s' "$PEAR_BRAND" | grep -Eq '^[A-Za-z0-9._ -]+$'; then
  echo "PEAR_BRAND must match ^[A-Za-z0-9._ -]+$" >&2; exit 1
fi
PEAR_AUTHORS="${PEAR_AUTHORS:-Crystals, Claude Opus 5.5, Claude Opus 4.6, Claude Opus 5.0}"
case "$PEAR_AUTHORS" in *'&'*|*'|'*|*'\'*|*'"'*|*'<'*|*'>'*|*"
"*) echo "PEAR_AUTHORS must not contain & | \\ \" < > or newline" >&2; exit 1 ;; esac
echo "  brand name: $PEAR_BRAND"

# --- 1. channel string shown in chrome://version -------------------------
if [ -f chrome/common/channel_info_posix.cc ]; then
  sed -i \
    -e 's/getenv("CHROME_VERSION_EXTRA")/"'"$PEAR_BRAND"' Build"/' \
    -e 's/"Pear Build"/"'"$PEAR_BRAND"' Build"/' \
    chrome/common/channel_info_posix.cc \
    && echo "  channel_info_posix.cc branded"
fi

# --- 2. BRANDING file ---
# Keep MAC_BUNDLE_ID=org.chromium.Chromium so the macOS login keychain ACL survives updates.
_pear_branding=chrome/app/theme/chromium/BRANDING
if [ -f "$_pear_branding" ]; then
  sed -i \
    -e "s/^PRODUCT_FULLNAME=.*/PRODUCT_FULLNAME=$PEAR_BRAND/" \
    -e "s/^PRODUCT_SHORTNAME=.*/PRODUCT_SHORTNAME=$PEAR_BRAND/" \
    -e "s/^PRODUCT_INSTALLER_FULLNAME=.*/PRODUCT_INSTALLER_FULLNAME=$PEAR_BRAND Installer/" \
    -e "s/^PRODUCT_INSTALLER_SHORTNAME=.*/PRODUCT_INSTALLER_SHORTNAME=$PEAR_BRAND Installer/" \
    -e "s|^COMPANY_FULLNAME=.*|COMPANY_FULLNAME=$PEAR_AUTHORS|" \
    -e "s|^COMPANY_SHORTNAME=.*|COMPANY_SHORTNAME=$PEAR_AUTHORS|" \
    -e "s|^COPYRIGHT=.*|COPYRIGHT=Copyright @LASTCHANGE_YEAR@ $PEAR_AUTHORS. All rights reserved.|" \
    "$_pear_branding"
  echo "  BRANDING authors -> $(sed -n 's/^COMPANY_FULLNAME=//p' "$_pear_branding")"
  echo "  BRANDING product name -> $PEAR_BRAND (MAC_BUNDLE_ID deliberately untouched:"
  echo "    $(grep '^MAC_BUNDLE_ID=' "$_pear_branding"))"
fi

# --- 3. user-visible UI strings (preserve "Chromium Authors" attribution) ---
for _pear_grd in chrome/app/chromium_strings.grd \
                 chrome/app/settings_chromium_strings.grdp; do
  [ -f "$_pear_grd" ] || continue
  _pear_before=$(grep -c "Chromium" "$_pear_grd" || true)
  sed -i \
    -e 's/Chromium Authors/@@PEAR_KEEP_AUTHORS@@/g' \
    -e "s/Chromium/$PEAR_BRAND/g" \
    -e 's/@@PEAR_KEEP_AUTHORS@@/Chromium Authors/g' \
    "$_pear_grd"
  echo "  $(basename "$_pear_grd"): $_pear_before -> $(grep -c "Chromium" "$_pear_grd" || true) remaining (expect only 'Chromium Authors')"
done

# --- 4. About page attribution ---
_pear_about=chrome/browser/resources/settings/about_page/about_page.html.ts
if [ -f "$_pear_about" ] && ! grep -q "is based on Trivalent's patches" "$_pear_about"; then
  _pear_brand_esc=$(printf '%s' "$PEAR_BRAND" | sed 's/[&|\\]/\\&/g')
  sed -i 's|^\( *\)<div class="secondary">Trivalent</div>$|\1<div class="secondary">'"$_pear_brand_esc"' is based on Trivalent'"'"'s patches. It is not Trivalent, and is not made or supported by the Trivalent project. See <a href="chrome://pearmium-faq">chrome://pearmium-faq</a>.</div>\n\1<div class="secondary">Trivalent</div>|' "$_pear_about"
  if [ "$(grep -c "is based on Trivalent's patches" "$_pear_about")" = 1 ]; then
    echo "  about page: '$PEAR_BRAND is based on Trivalent's patches' heading added"
  else
    echo "  ABOUT PAGE NOT ADJUSTED: Trivalent's heading line changed - fix the anchor"
    pear_fail=$((pear_fail + 1)); pear_failed_list="$pear_failed_list about-page-branding"
  fi
elif [ -f "$_pear_about" ]; then
  echo "  about page: already says it is based on Trivalent's patches"
fi

# --- 5. redirect Trivalent issue links to chrome://pearmium-faq ---
_pear_urls=chrome/common/url_constants.h
if [ -f "$_pear_urls" ]; then
  sed -i 's|"https://github.com/secureblue/Trivalent/issues"|"chrome://pearmium-faq"|g' "$_pear_urls"
  _pear_left=$(grep -c 'secureblue/Trivalent/issues' "$_pear_urls" || true)
  echo "  help links -> chrome://pearmium-faq ($_pear_left Trivalent issue links remaining, expect 0)"
  if [ "$_pear_left" != 0 ]; then pear_fail=$((pear_fail + 1)); pear_failed_list="$pear_failed_list help-urls"; fi
fi

# --- 6. Pearmium logo assets (Windows .ico/tiles, product_logo_*.png, macOS .icns/xcassets) ---
_pear_assets="$PEAR_ROOT/assets"
if [ -f "$_pear_assets/pearmium.ico" ] && [ -f "$_pear_assets/pearmium.icns" ]; then
  for _ico in chromium.ico app_list.ico isolated.ico omnibox_everywhere.ico; do
    [ -d chrome/app/theme/chromium/win ] && cp -f "$_pear_assets/pearmium.ico" "chrome/app/theme/chromium/win/$_ico"
  done
  [ -d chrome/app/theme/chromium/win/tiles ] && {
    cp -f "$_pear_assets/pearmium-600.png" chrome/app/theme/chromium/win/tiles/Logo.png
    cp -f "$_pear_assets/pearmium-176.png" chrome/app/theme/chromium/win/tiles/SmallLogo.png
  }
  for _sz in 16 24 48 64 128 256; do
    [ -f "$_pear_assets/pearmium-${_sz}.png" ] && cp -f "$_pear_assets/pearmium-${_sz}.png" "chrome/app/theme/chromium/product_logo_${_sz}.png"
  done
  [ -d chrome/app/theme/default_100_percent/chromium ] && {
    cp -f "$_pear_assets/pearmium-16.png" chrome/app/theme/default_100_percent/chromium/product_logo_16.png
    cp -f "$_pear_assets/pearmium-32.png" chrome/app/theme/default_100_percent/chromium/product_logo_32.png
  }
  [ -d chrome/app/theme/default_200_percent/chromium ] && {
    cp -f "$_pear_assets/pearmium-32.png" chrome/app/theme/default_200_percent/chromium/product_logo_16.png
    cp -f "$_pear_assets/pearmium-64.png" chrome/app/theme/default_200_percent/chromium/product_logo_32.png
  }
  if [ -d chrome/app/theme/chromium/mac ]; then
    cp -f "$_pear_assets/pearmium.icns" chrome/app/theme/chromium/mac/app.icns
    for _sz in 16 32 64 128 256 512 1024; do
      [ -d chrome/app/theme/chromium/mac/Assets.xcassets/AppIcon.appiconset ] && \
        cp -f "$_pear_assets/pearmium-${_sz}.png" "chrome/app/theme/chromium/mac/Assets.xcassets/AppIcon.appiconset/appicon_${_sz}.png"
    done
    [ -d chrome/app/theme/chromium/mac/Assets.xcassets/Icon.iconset ] && {
      cp -f "$_pear_assets/pearmium-256.png" chrome/app/theme/chromium/mac/Assets.xcassets/Icon.iconset/icon_256x256.png
      cp -f "$_pear_assets/pearmium-512.png" chrome/app/theme/chromium/mac/Assets.xcassets/Icon.iconset/icon_256x256@2x.png
    }
  fi
  echo "  logo assets applied from $_pear_assets"
fi

echo
echo "############ SUMMARY ############"
echo "clean: $pear_ok   already-applied: $pear_skip   excluded: $pear_excl   problematic: $pear_fail"
[ -n "$pear_failed_list" ] && echo "needs attention:$pear_failed_list"

# Quote values in stamp because failed_list is space-separated and sourced by callers.
{
  echo "applied_at=\"$(date -Is)\""
  echo "source=\"trivalent\""
  echo "trivalent_commit=\"$(git -C "$PEAR_TRIVALENT" rev-parse --short HEAD 2>/dev/null || echo unknown)\""
  echo "clean=\"$pear_ok\""
  echo "skipped=\"$pear_skip\""
  echo "excluded=\"$pear_excl\""
  echo "problematic=\"$pear_fail\""
  echo "failed_list=\"$pear_failed_list\""
} > "$PEAR_STAMP"

echo
echo "=== leftover .rej files (hunks that did not land) ==="
pear_rej=$(find . -name '*.rej' -newermt '-30 minutes' 2>/dev/null | head -30)
[ -n "$pear_rej" ] && echo "$pear_rej"
pear_rej_count=$(printf '%s' "$pear_rej" | grep -c . || true)
echo "rej_count: $pear_rej_count"
echo "=== done ==="

if [ "$pear_fail" -gt 0 ] || [ "$pear_rej_count" -gt 0 ]; then
  echo "PATCHING FAILED: problematic=$pear_fail rej=$pear_rej_count" >&2
  exit 1
fi
exit 0

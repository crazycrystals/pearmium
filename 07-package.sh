#!/usr/bin/env bash
# Package Pearmium.app: inject Widevine CDM, sign with rcodesign, emit .tar.zst, .app.zip, and manifest.json.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_SRC="${PEAR_SRC:-$PEAR_ROOT/chromium/src-trivalent}"
PEAR_MAC_CPU="${PEAR_MAC_CPU:-arm64}"
case "$PEAR_MAC_CPU" in arm64|x64) ;; *) echo "PEAR_MAC_CPU must be arm64 or x64" >&2; exit 2 ;; esac

# Accept either relative (to $PEAR_SRC) or absolute PEAR_OUT.
if [ -n "${PEAR_OUT:-}" ]; then
  case "$PEAR_OUT" in
    /*) : ;;                          # already absolute
    *)  PEAR_OUT="$PEAR_SRC/$PEAR_OUT" ;;
  esac
else
  PEAR_OUT="$PEAR_SRC/out/PearMac_${PEAR_MAC_CPU}"
fi
if [ -z "${PEAR_DIST:-}" ]; then
  if [ "$PEAR_MAC_CPU" = "arm64" ]; then
    PEAR_DIST="$PEAR_ROOT/dist"
  else
    PEAR_DIST="$PEAR_ROOT/dist/$PEAR_MAC_CPU"
  fi
fi
mkdir -p "$PEAR_DIST"
PEAR_WV_SRC=$(find "$PEAR_ROOT/widevine/extract" -type d -name WidevineCdm 2>/dev/null | head -1)

echo "=== [1/8] verify build output ==="
# Read PRODUCT_FULLNAME from BRANDING to locate the browser bundle (out/ also contains helper .apps).
PEAR_BRAND=$(sed -n 's/^PRODUCT_FULLNAME=//p' "$PEAR_SRC/chrome/app/theme/chromium/BRANDING" 2>/dev/null | head -1)
if [ -z "$PEAR_BRAND" ]; then
  echo "FATAL: could not read PRODUCT_FULLNAME from BRANDING"
  exit 1
fi
PEAR_APP_NAME="$PEAR_BRAND.app"
PEAR_APP="$PEAR_OUT/$PEAR_APP_NAME"
if [ ! -d "$PEAR_APP" ]; then
  echo "FATAL: BRANDING says the bundle should be '$PEAR_APP_NAME' but it is not in $PEAR_OUT."
  echo "  present:"
  find "$PEAR_OUT" -maxdepth 1 -type d -name '*.app' | sed 's/^/    /'
  exit 1
fi
echo "app bundle: $PEAR_APP_NAME (brand: $PEAR_BRAND)"
du -sh "$PEAR_APP"

PEAR_VERSION=$(awk -F= '
  /^MAJOR=/{a=$2} /^MINOR=/{b=$2} /^BUILD=/{c=$2} /^PATCH=/{d=$2}
  END{printf "%s.%s.%s.%s", a, b, c, d}' "$PEAR_SRC/chrome/VERSION")
case "$PEAR_VERSION" in
  [0-9]*.[0-9]*.[0-9]*.[0-9]*) : ;;
  *) echo "FATAL: could not parse a sane version (got '$PEAR_VERSION')"; exit 1 ;;
esac
echo "version: $PEAR_VERSION"

echo "=== [2/8] locate framework Libraries dir ==="
# chrome_paths.cc GetComponentDirectory() looks under Framework/Libraries/WidevineCdm.
PEAR_FW_LIB=$(find "$PEAR_APP/Contents/Frameworks" -maxdepth 4 -type d -name Libraries 2>/dev/null | head -1)
if [ -z "$PEAR_FW_LIB" ]; then
  # Framework may not have a Libraries dir yet; derive it from the versioned dir.
  PEAR_FW_VER=$(find "$PEAR_APP/Contents/Frameworks" -maxdepth 3 -type d -path '*Framework.framework/Versions/*' \
    ! -name Versions ! -name Current 2>/dev/null | head -1)
  if [ -n "$PEAR_FW_VER" ]; then
    PEAR_FW_LIB="$PEAR_FW_VER/Libraries"
    mkdir -p "$PEAR_FW_LIB"
  fi
fi
echo "framework Libraries: ${PEAR_FW_LIB:-<none found>}"

PEAR_WV_SLICE="mac_arm64"
PEAR_WV_FILE_ARCH="arm64"
if [ "$PEAR_MAC_CPU" = "x64" ]; then
  PEAR_WV_SLICE="mac_x64"
  PEAR_WV_FILE_ARCH="x86_64"
fi
PEAR_WV_OK=false
echo "=== [3/8] inject Widevine CDM ($PEAR_MAC_CPU / $PEAR_WV_SLICE only) ==="
if [ -n "$PEAR_WV_SRC" ] && [ -n "$PEAR_FW_LIB" ] && [ -d "$PEAR_WV_SRC/_platform_specific/$PEAR_WV_SLICE" ]; then
  rm -rf "$PEAR_FW_LIB/WidevineCdm"
  mkdir -p "$PEAR_FW_LIB/WidevineCdm/_platform_specific"
  cp -a "$PEAR_WV_SRC/manifest.json" "$PEAR_FW_LIB/WidevineCdm/" 2>/dev/null || true
  cp -a "$PEAR_WV_SRC/LICENSE"       "$PEAR_FW_LIB/WidevineCdm/" 2>/dev/null || true
  cp -a "$PEAR_WV_SRC/_platform_specific/$PEAR_WV_SLICE" \
        "$PEAR_FW_LIB/WidevineCdm/_platform_specific/"
  PEAR_WV_DYLIB="$PEAR_FW_LIB/WidevineCdm/_platform_specific/$PEAR_WV_SLICE/libwidevinecdm.dylib"
  if [ -f "$PEAR_WV_DYLIB" ] && file "$PEAR_WV_DYLIB" | grep -q "$PEAR_WV_FILE_ARCH"; then
    PEAR_WV_OK=true
  else
    echo "  FATAL: installed Widevine CDM missing or wrong arch (expected $PEAR_WV_FILE_ARCH): $PEAR_WV_DYLIB" >&2
    exit 1
  fi
  echo "  installed:"
  find "$PEAR_FW_LIB/WidevineCdm" -type f | sed 's/^/    /'
else
  echo "  WARN: Widevine source ($PEAR_WV_SLICE) or framework Libraries dir not found; skipping"
  echo "        wv_src=$PEAR_WV_SRC"
fi

echo "=== [4/8] collect entitlement plists ==="
rm -rf "$PEAR_DIST/entitlements"
mkdir -p "$PEAR_DIST/entitlements"
PEAR_ENT_N=0
for pear_ent in app-entitlements.plist helper-renderer-entitlements.plist \
                helper-gpu-entitlements.plist; do
  if [ -f "$PEAR_SRC/chrome/app/$pear_ent" ]; then
    cp -f "$PEAR_SRC/chrome/app/$pear_ent" "$PEAR_DIST/entitlements/"
    PEAR_ENT_N=$((PEAR_ENT_N + 1))
    echo "  $pear_ent"
  else
    echo "  MISSING: $pear_ent not in $PEAR_SRC/chrome/app"
  fi
done
if [ "$PEAR_ENT_N" -eq 0 ]; then
  echo "PACKAGING FAILED: no entitlement plists found in $PEAR_SRC/chrome/app"
  exit 1
fi
if [ "$PEAR_ENT_N" -ne 3 ]; then
  echo "  WARNING: expected 3 entitlement plists, collected $PEAR_ENT_N"
  echo "  WARNING: upstream may have renamed or added one - check chrome/app/"
fi

echo "=== [4b/8] apply Pearmium app icon (override Assets.car / CFBundleIconName) ==="
if [ -f "$PEAR_ROOT/assets/pearmium.icns" ]; then
  PEAR_ICON_COUNT=0
  while IFS= read -r _pear_bundle; do
    [ -d "$_pear_bundle/Contents" ] || continue
    if [ "$_pear_bundle" = "$PEAR_APP" ] || \
       [ -f "$_pear_bundle/Contents/Resources/app.icns" ] || \
       [ -f "$_pear_bundle/Contents/Resources/Assets.car" ]; then
      mkdir -p "$_pear_bundle/Contents/Resources"
      cp -f "$PEAR_ROOT/assets/pearmium.icns" "$_pear_bundle/Contents/Resources/app.icns"
      rm -f "$_pear_bundle/Contents/Resources/Assets.car"
      if [ -f "$_pear_bundle/Contents/Info.plist" ]; then
        python3 - "$_pear_bundle/Contents/Info.plist" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    pl = plistlib.load(f)
pl.pop("CFBundleIconName", None)
pl["CFBundleIconFile"] = "app.icns"
with open(p, "wb") as f:
    plistlib.dump(pl, f, sort_keys=False)
PY
      fi
      PEAR_ICON_COUNT=$((PEAR_ICON_COUNT + 1))
    fi
  done <<EOF
$PEAR_APP
$(find "$PEAR_APP/Contents/Frameworks" -maxdepth 5 -name '*.app' 2>/dev/null)
EOF
  echo "  replaced app.icns and cleared CFBundleIconName/Assets.car on $PEAR_ICON_COUNT bundle(s)"
fi

echo "=== [5/8] sign the bundle (on Linux, with rcodesign) ==="
PEAR_MAC_CPU="$PEAR_MAC_CPU" PEAR_OUT="$PEAR_OUT" PEAR_DIST="$PEAR_DIST" PEAR_ENT="$PEAR_DIST/entitlements" \
  bash "$PEAR_ROOT/15-sign-bundle.sh" || { echo "PACKAGING FAILED: signing failed"; exit 1; }
PEAR_SIGNED=true
PEAR_P12_PASS_FILE="${PEAR_P12_PASS_FILE:-$PEAR_ROOT/signing/pearsign.pass}"
PEAR_CERT_SHA1=$(rcodesign analyze-certificate --p12-file "$PEAR_ROOT/signing/pearsign.p12" \
  --p12-password-file "$PEAR_P12_PASS_FILE" 2>/dev/null \
  | awk -F': *' '/SHA-1 fingerprint/{v=tolower($2)} END{print v}')
if [[ ! "$PEAR_CERT_SHA1" =~ ^[0-9a-f]{40}$ ]]; then
  echo "PACKAGING FAILED: could not extract valid 40-hex SHA-1 fingerprint from signing cert (got '$PEAR_CERT_SHA1')" >&2
  exit 1
fi

echo "=== [6/8] create archives (.tar.zst + .app.zip) ==="
mkdir -p "$PEAR_DIST"
PEAR_TAR="$PEAR_DIST/$PEAR_BRAND-$PEAR_VERSION-$PEAR_MAC_CPU.tar.zst"
PEAR_ZIP="$PEAR_DIST/$PEAR_BRAND-$PEAR_VERSION-$PEAR_MAC_CPU.app.zip"
rm -f "$PEAR_TAR" "$PEAR_TAR.tmp" "$PEAR_ZIP" "$PEAR_ZIP.tmp"
# -p preserves permissions, symlinks preserved by default. zstd for speed.
# Two -C options: GNU tar applies them in sequence, so the archive root holds
# the .app AND an entitlements/ directory beside it. The Mac prefers the shipped
# copy over its own stale one; see pear-updater.sh.
tar -C "$PEAR_OUT" -cf - "$PEAR_APP_NAME" \
    -C "$PEAR_DIST" entitlements | zstd -T0 -3 -o "$PEAR_TAR.tmp" -q
mv -f "$PEAR_TAR.tmp" "$PEAR_TAR"
# Symlink-preserving .app.zip for stock macOS installs (ditto -xk) and browser
# downloads: only Pearmium.app inside so ~/Downloads stays clean.
(cd "$PEAR_OUT" && zip -rqy "$PEAR_ZIP.tmp" "$PEAR_APP_NAME")
mv -f "$PEAR_ZIP.tmp" "$PEAR_ZIP"
ls -lh "$PEAR_TAR" "$PEAR_ZIP"

echo "=== [7/8] write manifest ==="
PEAR_SHA=$(sha256sum "$PEAR_TAR" | awk '{print $1}')
PEAR_SIZE=$(stat -c %s "$PEAR_TAR")
PEAR_ZIP_SHA=$(sha256sum "$PEAR_ZIP" | awk '{print $1}')
PEAR_ZIP_SIZE=$(stat -c %s "$PEAR_ZIP")

PEAR_PSTAMP="$PEAR_SRC/.pear-patches-applied"
PEAR_PATCH_SRC=$(sed -n 's/^source="\(.*\)"$/\1/p' "$PEAR_PSTAMP" 2>/dev/null)
PEAR_PATCH_COMMIT=$(sed -n 's/^trivalent_commit="\(.*\)"$/\1/p' "$PEAR_PSTAMP" 2>/dev/null)
: "${PEAR_PATCH_SRC:=unknown}"
: "${PEAR_PATCH_COMMIT:=unknown}"
echo "  patch provenance: $PEAR_PATCH_SRC @ $PEAR_PATCH_COMMIT"
PEAR_MIN_MACOS=$(python3 -c 'import plistlib,sys;print(plistlib.load(open(sys.argv[1],"rb")).get("LSMinimumSystemVersion",""))' "$PEAR_APP/Contents/Info.plist" 2>/dev/null || true)
if [ -n "$PEAR_MIN_MACOS" ] && ! printf '%s' "$PEAR_MIN_MACOS" | grep -Eq '^[0-9]+(\.[0-9]+){1,2}$'; then
  echo "WARN: ignoring unexpected LSMinimumSystemVersion '$PEAR_MIN_MACOS'" >&2
  PEAR_MIN_MACOS=""
fi
PEAR_UPDATER_SH_SHA=$(sha256sum "$PEAR_ROOT/pear-updater.sh" | awk '{print $1}')
PEAR_UPDATER_PLIST_SHA=$(sha256sum "$PEAR_ROOT/com.pear.chromium.updater.plist" | awk '{print $1}')
python3 - "$PEAR_DIST/manifest.json.tmp" "$PEAR_VERSION" "$(basename "$PEAR_TAR")" "$(basename "$PEAR_ZIP")" "$PEAR_APP_NAME" "$PEAR_SHA" "$PEAR_SIZE" "$PEAR_ZIP_SHA" "$PEAR_ZIP_SIZE" "$PEAR_UPDATER_SH_SHA" "$PEAR_UPDATER_PLIST_SHA" "$PEAR_MAC_CPU" "${PEAR_MIN_MACOS:-13.0}" "$(date -Is)" "$PEAR_WV_OK" "$PEAR_ENT_N" "$PEAR_SIGNED" "$PEAR_CERT_SHA1" "$PEAR_PATCH_SRC" "$PEAR_PATCH_COMMIT" <<'PYEOF'
import datetime, json, sys
(
    out_path, version, filename, zip_filename, app_name, sha256, size_bytes,
    zip_sha256, zip_size_bytes, upd_sh_sha, upd_plist_sha, arch, min_macos,
    built_at, widevine, entitlements, signed, cert_sha1, patch_src, patch_commit
) = sys.argv[1:]
built_dt = datetime.datetime.fromisoformat(built_at)
expires_at = (built_dt + datetime.timedelta(days=30)).isoformat()
doc = {
    "version": version,
    "filename": filename,
    "zip_filename": zip_filename,
    "app_name": app_name,
    "sha256": sha256,
    "size_bytes": int(size_bytes),
    "zip_sha256": zip_sha256,
    "zip_size_bytes": int(zip_size_bytes),
    "updater_sh_sha256": upd_sh_sha,
    "updater_plist_sha256": upd_plist_sha,
    "arch": arch,
    "min_macos": min_macos,
    "built_at": built_at,
    "expires_at": expires_at,
    "widevine": widevine == "true",
    "entitlements": int(entitlements),
    "signed": signed == "true",
    "signing_cert_sha1": cert_sha1,
    "patch_source": patch_src,
    "patch_commit": patch_commit,
    "source": f"{patch_src}-patched chromium {version} (patchset {patch_commit}) cross-compiled on fedora 43",
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
PYEOF
mv -f "$PEAR_DIST/manifest.json.tmp" "$PEAR_DIST/manifest.json"
cat "$PEAR_DIST/manifest.json"

# Sign manifest.json into manifest.sig.json envelope (reusing pearsign.p12).
PEAR_P12="$PEAR_ROOT/signing/pearsign.p12"
PEAR_PASS_FILE="$PEAR_ROOT/signing/pearsign.pass"
if [ -f "$PEAR_P12" ] && [ -f "$PEAR_PASS_FILE" ]; then
  PEAR_PASS_MODE=$(stat -c '%a' "$PEAR_PASS_FILE" 2>/dev/null || stat -f '%Lp' "$PEAR_PASS_FILE" 2>/dev/null || echo "")
  case "$PEAR_PASS_MODE" in
    400|600) ;;
    *) echo "FATAL: $PEAR_PASS_FILE must be chmod 400 or 600 (got ${PEAR_PASS_MODE:-unknown})" >&2; exit 1 ;;
  esac
  PEAR_SIG_TMP=$(mktemp -d)
  trap 'rm -rf "${PEAR_SIG_TMP:-}"' EXIT INT TERM
  chmod 700 "$PEAR_SIG_TMP"
  PEAR_P12_PASS=$(cat "$PEAR_PASS_FILE")
  export PEAR_P12_PASS
  ( umask 077 && { openssl pkcs12 -in "$PEAR_P12" -passin env:PEAR_P12_PASS -nocerts -nodes -out "$PEAR_SIG_TMP/key.pem" 2>/dev/null \
    || openssl pkcs12 -legacy -in "$PEAR_P12" -passin env:PEAR_P12_PASS -nocerts -nodes -out "$PEAR_SIG_TMP/key.pem" 2>/dev/null; } )
  unset PEAR_P12_PASS
  openssl dgst -sha256 -sign "$PEAR_SIG_TMP/key.pem" -binary "$PEAR_DIST/manifest.json" > "$PEAR_SIG_TMP/sig.bin"
  python3 - "$PEAR_DIST/manifest.json" "$PEAR_SIG_TMP/sig.bin" "$PEAR_VERSION" "$PEAR_DIST/manifest.sig.json.tmp" <<'PYEOF'
import base64, json, sys
manifest_bytes = open(sys.argv[1], "rb").read()
sig_bytes = open(sys.argv[2], "rb").read()
env = {
    "schema": 1,
    "version": sys.argv[3],
    "payload": base64.b64encode(manifest_bytes).decode("ascii"),
    "sig": base64.b64encode(sig_bytes).decode("ascii"),
}
with open(sys.argv[4], "w", encoding="utf-8") as f:
    json.dump(env, f, indent=2)
    f.write("\n")
PYEOF
  mv -f "$PEAR_DIST/manifest.sig.json.tmp" "$PEAR_DIST/manifest.sig.json"
  rm -rf "$PEAR_SIG_TMP"
  PEAR_SIG_TMP=""
  trap - EXIT INT TERM
  echo "  signed envelope: $PEAR_DIST/manifest.sig.json"
fi

echo
echo "=== [8/8] prune old artifacts (keep current + 1 previous) ==="
pear_prune_ext() {
  local ext="$1" cur="$2" doomed
  doomed=$( (cd "$PEAR_DIST" && ls -t -- *-"$PEAR_MAC_CPU"."$ext" 2>/dev/null) | grep -vxF "$cur" | tail -n +2 || true )
  if [ -z "$doomed" ]; then
    echo "    [$ext] nothing to prune ($( (cd "$PEAR_DIST" && ls -- *-"$PEAR_MAC_CPU"."$ext" 2>/dev/null) | wc -l | tr -d ' ') artifact(s) present)"
  else
    printf '%s\n' "$doomed" | while IFS= read -r f; do
      [ -n "$f" ] || continue
      echo "    [$ext] removing $f ($(du -h "$PEAR_DIST/$f" | cut -f1))"
      rm -f -- "$PEAR_DIST/$f"
    done
  fi
  echo "    [$ext] kept: $cur (current)"
  ( cd "$PEAR_DIST" && ls -t -- *-"$PEAR_MAC_CPU"."$ext" 2>/dev/null | grep -vxF "$cur" | head -1 \
      | while IFS= read -r f; do echo "    [$ext] kept: $f (rollback)"; done ) || true
}
pear_prune_ext "tar.zst" "$(basename "$PEAR_TAR")"
pear_prune_ext "app.zip" "$(basename "$PEAR_ZIP")"

if [ -f "$PEAR_ROOT/18-setup-nginx.sh" ]; then
  echo
  echo "=== refresh nginx 302 redirects ==="
  bash "$PEAR_ROOT/18-setup-nginx.sh" --update-redirects || echo "  WARN: failed to update nginx redirects"
fi

echo
echo "=== PACKAGE COMPLETE ==="
ls -la "$PEAR_DIST"

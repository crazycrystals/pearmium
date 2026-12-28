#!/usr/bin/env bash
# Sign the macOS .app bundle from Linux using rcodesign (apple-codesign).
# Ref: https://gregoryszorc.com/docs/apple-codesign/main/apple_codesign_gatekeeper.html
# Keeps Apple-style `certificate leaf = H"<sha1>"` designated requirement via
# signing/pearmium-designated.csreq so the macOS keychain ACL survives updates.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_SRC="${PEAR_SRC:-$PEAR_ROOT/chromium/src-trivalent}"
PEAR_MAC_CPU="${PEAR_MAC_CPU:-arm64}"
case "$PEAR_MAC_CPU" in arm64|x64) ;; *) echo "PEAR_MAC_CPU must be arm64 or x64" >&2; exit 2 ;; esac

# Accept PEAR_OUT as absolute or relative to $PEAR_SRC.
if [ -n "${PEAR_OUT:-}" ]; then
  case "$PEAR_OUT" in
    /*) : ;;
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
PEAR_SIGNDIR="$PEAR_ROOT/signing"
PEAR_P12="$PEAR_SIGNDIR/pearsign.p12"
PEAR_P12_PASS_FILE="${PEAR_P12_PASS_FILE:-$PEAR_SIGNDIR/pearsign.pass}"
if [ ! -f "$PEAR_P12_PASS_FILE" ]; then
  echo "SIGNING FAILED: missing password file $PEAR_P12_PASS_FILE (refusing hardcoded/CLI passphrase)" >&2
  exit 1
fi
PEAR_PW_PERM=$(stat -c '%a' "$PEAR_P12_PASS_FILE" 2>/dev/null || stat -f '%Lp' "$PEAR_P12_PASS_FILE" 2>/dev/null || echo 777)
case "$PEAR_PW_PERM" in
  400|600) ;;
  *) echo "SIGNING FAILED: $PEAR_P12_PASS_FILE must be chmod 600 or 400 (got $PEAR_PW_PERM)" >&2; exit 1 ;;
esac
PEAR_PW_ARGS=(--p12-password-file "$PEAR_P12_PASS_FILE")
PEAR_CSREQ="$PEAR_SIGNDIR/pearmium-designated.csreq"
PEAR_ENT="${PEAR_ENT:-$PEAR_DIST/entitlements}"

# The certificate we expect. If the key on the box is ever replaced, this is the
# tripwire: a different leaf hash means every saved password would be orphaned,
# so fail loudly rather than silently re-keying the user's keychain ACL.
PEAR_WANT_SHA1="${PEAR_WANT_SHA1:-26f714531624b1b35f859bfc19188c2ece6608c8}"

pear_fail() { die "SIGNING FAILED: $*"; }

command -v rcodesign >/dev/null || pear_fail "rcodesign not installed (cargo install apple-codesign, or the musl static release)"
[ -f "$PEAR_P12" ]   || pear_fail "no signing key at $PEAR_P12"
[ -f "$PEAR_CSREQ" ] || pear_fail "no designated-requirement blob at $PEAR_CSREQ - generate it on the Mac with csreq -r=... -b"

# Discover bundle name & version without early-exiting consumers under pipefail.
PEAR_BRAND=$(awk -F= '/^PRODUCT_FULLNAME=/{v=$2} END{print v}' "$PEAR_SRC/chrome/app/theme/chromium/BRANDING" 2>/dev/null)
[ -n "$PEAR_BRAND" ] || pear_fail "could not read PRODUCT_FULLNAME from BRANDING"
PEAR_APP="$PEAR_OUT/$PEAR_BRAND.app"
[ -d "$PEAR_APP" ] || pear_fail "no bundle at $PEAR_APP"

PEAR_VERSION=$(awk -F= '
  /^MAJOR=/{a=$2} /^MINOR=/{b=$2} /^BUILD=/{c=$2} /^PATCH=/{d=$2}
  END{printf "%s.%s.%s.%s", a, b, c, d}' "$PEAR_SRC/chrome/VERSION")
case "$PEAR_VERSION" in
  [0-9]*.[0-9]*.[0-9]*.[0-9]*) : ;;
  *) pear_fail "could not parse a sane version (got '$PEAR_VERSION')" ;;
esac
pear_say "bundle: $PEAR_BRAND.app   version: $PEAR_VERSION   arch: $PEAR_MAC_CPU"
PEAR_WANT_FILE_ARCH="arm64"
[ "$PEAR_MAC_CPU" = "x64" ] && PEAR_WANT_FILE_ARCH="x86_64"
file "$PEAR_APP/Contents/MacOS/$PEAR_BRAND" 2>/dev/null | grep -q "$PEAR_WANT_FILE_ARCH" \
  || pear_fail "$PEAR_APP/Contents/MacOS/$PEAR_BRAND is not $PEAR_WANT_FILE_ARCH Mach-O"

# ---------------------------------------------------------------- key check
PEAR_CERT_INFO=$(rcodesign analyze-certificate --p12-file "$PEAR_P12" "${PEAR_PW_ARGS[@]}" 2>/dev/null || true)
PEAR_GOT_SHA1=$(printf '%s
' "$PEAR_CERT_INFO" | awk -F': *' '/SHA-1 fingerprint/{v=tolower($2)} END{print v}')
PEAR_TEAM_ID=$(printf '%s
' "$PEAR_CERT_INFO" | awk -F': *' '/Team ID/{v=$2} END{print v}')
[ -n "$PEAR_GOT_SHA1" ] || pear_fail "could not read the certificate fingerprint (wrong p12 password?)"
if [ "$PEAR_GOT_SHA1" != "$PEAR_WANT_SHA1" ]; then
  pear_fail "certificate mismatch.
  expected leaf sha1: $PEAR_WANT_SHA1
  got:                $PEAR_GOT_SHA1
  A different certificate changes the designated requirement, which orphans
  every password in the login keychain. Refusing. If this is intentional, set
  PEAR_WANT_SHA1 and regenerate signing/pearmium-designated.csreq on the Mac."
fi
pear_say "certificate leaf sha1 matches: $PEAR_GOT_SHA1"

# ---------------------------------------------------------------- entitlements
# The plists are regenerated from chrome/app/ by 07-package.sh step [4].
for pear_e in app-entitlements.plist helper-renderer-entitlements.plist \
              helper-gpu-entitlements.plist; do
  [ -f "$PEAR_ENT/$pear_e" ] || pear_fail "missing $PEAR_ENT/$pear_e (run 07-package.sh's entitlement collection first)"
done

# Fail closed if dangerous Hardened Runtime weakenings ever appear in upstream plists.
python3 - "$PEAR_ENT" <<'PYEOF' || pear_fail "forbidden entitlement found in source plists"
import os, plistlib, sys
src = sys.argv[1]
forbidden = {
    "com.apple.security.get-task-allow",
    "com.apple.security.cs.allow-dyld-environment-variables",
    "com.apple.security.cs.allow-unsigned-executable-memory",
    "com.apple.security.cs.disable-executable-page-protection",
    "com.apple.security.cs.disable-library-validation",
}
for name in ("app-entitlements.plist", "helper-renderer-entitlements.plist", "helper-gpu-entitlements.plist"):
    with open(os.path.join(src, name), "rb") as fh:
        d = plistlib.load(fh)
    bad = sorted(k for k in forbidden if d.get(k))
    if bad:
        print(f"ERROR: {name} enables forbidden entitlement(s): {', '.join(bad)}", file=sys.stderr)
        sys.exit(1)
PYEOF

# Bundle-relative paths. Use the REAL version directory, not Versions/Current:
# that is a symlink, and scoping wants the actual path.
PEAR_HELPERS="Contents/Frameworks/$PEAR_BRAND Framework.framework/Versions/$PEAR_VERSION/Helpers"

# When Hardened Runtime is enabled on a self-signed cert (no Apple Team ID),
# macOS AMFI rejects even same-cert dylibs (Pearmium Framework) under default
# library validation ("different Team IDs"). Adding disable-library-validation
# keeps Hardened Runtime's DYLD_INSERT_LIBRARIES stripping, allow-jit enforcement,
# and anti-debugging intact while allowing the bundle's own framework to load.
PEAR_SIGN_ENT="$PEAR_ENT"
PEAR_TMP_ENT=""
PEAR_NEED_DLV=0
if [ "${PEAR_HARDENED_RUNTIME:-1}" = "1" ] && { [ -z "$PEAR_TEAM_ID" ] || [ "$PEAR_TEAM_ID" = "<missing>" ]; }; then
  PEAR_NEED_DLV=1
  PEAR_TMP_ENT=$(mktemp -d)
  trap 'rm -rf "$PEAR_TMP_ENT"' EXIT
  python3 - "$PEAR_ENT" "$PEAR_TMP_ENT" <<'PYEOF' || pear_fail "could not prepare hardened-runtime entitlements"
import os, plistlib, sys
src, dst = sys.argv[1], sys.argv[2]
for name in ("app-entitlements.plist", "helper-renderer-entitlements.plist", "helper-gpu-entitlements.plist"):
    with open(os.path.join(src, name), "rb") as fh:
        d = plistlib.load(fh)
    d["com.apple.security.cs.disable-library-validation"] = True
    with open(os.path.join(dst, name), "wb") as fh:
        plistlib.dump(d, fh)
with open(os.path.join(dst, "helper-bare-entitlements.plist"), "wb") as fh:
    plistlib.dump({"com.apple.security.cs.disable-library-validation": True}, fh)
PYEOF
  PEAR_SIGN_ENT="$PEAR_TMP_ENT"
  pear_say "self-signed cert (no Team ID): enabling disable-library-validation under Hardened Runtime"
fi

# Classify helpers by role substring so multi-variant Chromium helper families (e.g. Aperitif) get entitlements.
# rcodesign only applies --code-signature-flags to explicitly scoped nested paths, so attach :runtime to each helper too.
PEAR_ENT_ARGS=()
PEAR_RUNTIME_ARGS=()
if [ "${PEAR_HARDENED_RUNTIME:-1}" = "1" ]; then
  PEAR_RUNTIME_ARGS=(--code-signature-flags runtime)
fi
PEAR_N_RENDERER=0
PEAR_N_GPU=0
PEAR_N_BARE=0
PEAR_N_TOTAL=0
pear_say "classifying helpers in $PEAR_HELPERS"
for pear_h in "$PEAR_APP/$PEAR_HELPERS"/*.app; do
  [ -d "$pear_h" ] || continue
  pear_hb=$(basename "$pear_h")
  PEAR_N_TOTAL=$((PEAR_N_TOTAL + 1))
  if [ "${PEAR_HARDENED_RUNTIME:-1}" = "1" ]; then
    PEAR_RUNTIME_ARGS+=( --code-signature-flags "$PEAR_HELPERS/$pear_hb:runtime" )
  fi
  case "$pear_hb" in
    *Renderer*)
      PEAR_ENT_ARGS+=( -e "$PEAR_HELPERS/$pear_hb:$PEAR_SIGN_ENT/helper-renderer-entitlements.plist" )
      PEAR_N_RENDERER=$((PEAR_N_RENDERER + 1))
      printf '    %-44s -> helper-renderer-entitlements\n' "$pear_hb"
      ;;
    *GPU*)
      PEAR_ENT_ARGS+=( -e "$PEAR_HELPERS/$pear_hb:$PEAR_SIGN_ENT/helper-gpu-entitlements.plist" )
      PEAR_N_GPU=$((PEAR_N_GPU + 1))
      printf '    %-44s -> helper-gpu-entitlements\n' "$pear_hb"
      ;;
    *)
      if [ "$PEAR_NEED_DLV" = "1" ]; then
        PEAR_ENT_ARGS+=( -e "$PEAR_HELPERS/$pear_hb:$PEAR_SIGN_ENT/helper-bare-entitlements.plist" )
        printf '    %-44s -> helper-bare-entitlements (dlv)\n' "$pear_hb"
      else
        printf '    %-44s -> (none, by design)\n' "$pear_hb"
      fi
      PEAR_N_BARE=$((PEAR_N_BARE + 1))
      ;;
  esac
done
for pear_bin in "$PEAR_APP/$PEAR_HELPERS"/*; do
  [ -f "$pear_bin" ] && [ ! -L "$pear_bin" ] && [ -x "$pear_bin" ] || continue
  pear_bb=$(basename "$pear_bin")
  if [ "${PEAR_HARDENED_RUNTIME:-1}" = "1" ]; then
    PEAR_RUNTIME_ARGS+=( --code-signature-flags "$PEAR_HELPERS/$pear_bb:runtime" )
  fi
  if [ "$PEAR_NEED_DLV" = "1" ]; then
    PEAR_ENT_ARGS+=( -e "$PEAR_HELPERS/$pear_bb:$PEAR_SIGN_ENT/helper-bare-entitlements.plist" )
    printf '    %-44s -> helper-bare-entitlements (dlv)\n' "$pear_bb"
  fi
done
pear_say "helpers: $PEAR_N_TOTAL total, $PEAR_N_RENDERER renderer, $PEAR_N_GPU gpu, $PEAR_N_BARE bare"

[ "$PEAR_N_TOTAL"    -gt 0 ] || pear_fail "no helper .app bundles found under $PEAR_HELPERS"
[ "$PEAR_N_RENDERER" -gt 0 ] || pear_fail "no Renderer helper matched - upstream renamed it? refusing to sign renderers without allow-jit"
[ "$PEAR_N_GPU"      -gt 0 ] || pear_fail "no GPU helper matched - upstream renamed it? refusing to sign"

# Pin CrProductDirName before signing so rebranding keeps ~/Library/Application Support/Chromium.
PEAR_PROFILE_DIR="${PEAR_PROFILE_DIR:-Chromium}"
pear_say "pinning CrProductDirName=$PEAR_PROFILE_DIR (before signing, since this edits Info.plist)"
python3 - "$PEAR_APP/Contents/Info.plist" "$PEAR_PROFILE_DIR" <<'PYEOF' || pear_fail "could not pin CrProductDirName"
import plistlib, sys
path, want = sys.argv[1], sys.argv[2]
with open(path, "rb") as fh:
    d = plistlib.load(fh)
if d.get("CrProductDirName") != want:
    d["CrProductDirName"] = want
    with open(path, "wb") as fh:
        plistlib.dump(d, fh)
    print(f"    set CrProductDirName={want}")
else:
    print(f"    already {want}")
PYEOF

# ---------------------------------------------------------------- sign
if [ "${PEAR_HARDENED_RUNTIME:-1}" = "1" ]; then
  pear_say "signing (recursive, inside-out, hardened runtime ON for app + helpers)"
else
  pear_warn "signing with hardened runtime OFF (PEAR_HARDENED_RUNTIME=0): DYLD injection / Keychain ACL bypass is NOT blocked"
fi
PEAR_TS_ARGS=()
if [ -n "${PEAR_TIMESTAMP_URL:-}" ]; then
  PEAR_TS_ARGS=(--timestamp-url "$PEAR_TIMESTAMP_URL")
fi
rcodesign sign \
  --p12-file "$PEAR_P12" "${PEAR_PW_ARGS[@]}" \
  "${PEAR_TS_ARGS[@]}" \
  --code-requirements-file "$PEAR_CSREQ" \
  "${PEAR_RUNTIME_ARGS[@]}" \
  -e "$PEAR_SIGN_ENT/app-entitlements.plist" \
  "${PEAR_ENT_ARGS[@]}" \
  "$PEAR_APP" 2>&1 | tail -5

# Local structure/DR sanity check only; authoritative check is `codesign --verify --deep --strict` on macOS.
pear_say "verifying (weak, local: structure + DR only)"
rcodesign print-signature-info "$PEAR_APP" >/dev/null 2>&1 \
  || pear_fail "signature does not parse back"

PEAR_DR=$(rcodesign print-signature-info "$PEAR_APP" 2>/dev/null \
  | awk '/[Dd]esignated/{v=$0} END{print v}' || true)
[ -n "$PEAR_DR" ] && echo "    $PEAR_DR"

pear_say "signed OK - the authoritative verification happens on the Mac"

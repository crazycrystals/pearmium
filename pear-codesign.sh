#!/usr/bin/env bash
# Shared inside-out macOS bundle signing library (used by pear-updater.sh).
# Ref: https://developer.apple.com/documentation/security/code_signing_services

pear_say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
pear_warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
pear_die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# pear_codesign_bundle <app_path> <entitlements_dir> [identity]
#
# identity defaults to "-" (ad-hoc). Ad-hoc is enough to execute locally on
# arm64, and because we deliberately do NOT enable the hardened runtime in that
# mode, V8's JIT is permitted without depending on entitlements being honoured.
# Pass a real Developer ID to get hardened runtime + Chromium's entitlements.
pear_codesign_bundle() {
  local pear_app="$1"
  local pear_entdir="${2:-}"
  local pear_identity="${3:-}"

  [ -d "$pear_app" ] || { pear_warn "no such bundle: $pear_app"; return 1; }

  # Use signing identity for stable cert-based designated requirement (preserves Keychain ACL)
  # with hardened runtime ON by default (set PEAR_HARDENED=0 to disable).
  local pear_id pear_extra
  if [ -n "$pear_identity" ]; then
    pear_id="$pear_identity"
    if [ "${PEAR_HARDENED:-1}" = "1" ]; then
      pear_extra=(--options runtime --timestamp)
      pear_say "signing as '$pear_identity' (hardened runtime ON - entitlements now matter)"
    else
      pear_extra=()
      pear_say "signing as '$pear_identity' (stable cert-based requirement, hardened runtime OFF)"
    fi
  else
    pear_id="-"
    pear_extra=()
    pear_warn "signing ad-hoc: requirement is a cdhash, so EVERY update will re-prompt for your keychain password"
  fi

  _pear_sign_one() {
    local pear_target="$1" pear_ent="${2:-}"
    local pear_args=(--force --sign "$pear_id")
    [ ${#pear_extra[@]} -gt 0 ] && pear_args+=("${pear_extra[@]}")
    if [ -n "$pear_ent" ] && [ -f "$pear_ent" ]; then
      pear_args+=(--entitlements "$pear_ent")
    fi
    /usr/bin/codesign "${pear_args[@]}" "$pear_target" 2>&1 | sed 's/^/      /'
    return "${PIPESTATUS[0]}"
  }

  pear_say "clearing extended attributes (xattrs break codesign)"
  /usr/bin/xattr -cr "$pear_app" 2>/dev/null || true

  # 1. deepest first: loadable code that is not itself a bundle
  pear_say "1/5 nested dylibs / .so"
  local pear_n=0
  while IFS= read -r -d '' pear_lib; do
    _pear_sign_one "$pear_lib" || { pear_warn "sign failed: $pear_lib"; return 1; }
    pear_n=$((pear_n+1))
  done < <(find "$pear_app" -type f \( -name '*.dylib' -o -name '*.so' \) -print0 2>/dev/null)
  echo "      signed $pear_n libraries"

  # 2. helper .app bundles (deepest first), each with its own entitlements
  pear_say "2/5 helper .app bundles"
  while IFS= read -r -d '' pear_helper; do
    local pear_e=""
    case "$(basename "$pear_helper")" in
      *Renderer*) pear_e="$pear_entdir/helper-renderer-entitlements.plist" ;;
      *GPU*)      pear_e="$pear_entdir/helper-gpu-entitlements.plist" ;;
    esac
    echo "      $(basename "$pear_helper")"
    _pear_sign_one "$pear_helper" "$pear_e" || { pear_warn "sign failed: $pear_helper"; return 1; }
  done < <(find "$pear_app/Contents/Frameworks" -type d -name '*.app' -print0 2>/dev/null \
             | /usr/bin/python3 -c 'import sys; items = [x for x in sys.stdin.buffer.read().split(b"\0") if x]; items.sort(key=lambda p: p.count(b"/"), reverse=True); sys.stdout.buffer.write(b"".join(x + b"\0" for x in items))')

  # 3. any other nested Mach-O executables outside helper .app bundles
  #    (crashpad_handler, app_mode_loader...); never re-sign binaries inside
  #    already-signed helper .app bundles or their entitlements/seals break.
  pear_say "3/5 other nested executables"
  while IFS= read -r -d '' pear_exe; do
    if /usr/bin/file -b "$pear_exe" 2>/dev/null | grep -q 'Mach-O.*executable'; then
      _pear_sign_one "$pear_exe" || { pear_warn "sign failed: $pear_exe"; return 1; }
    fi
  done < <(find "$pear_app/Contents" \( -path '*.app/Contents/*' -prune \) -o \
             \( -type f -perm -u+x ! -name '*.dylib' ! -name '*.so' -print0 \) 2>/dev/null)

  # 4. the framework bundle(s)
  pear_say "4/5 frameworks"
  while IFS= read -r -d '' pear_fw; do
    echo "      $(basename "$pear_fw")"
    _pear_sign_one "$pear_fw" || { pear_warn "sign failed: $pear_fw"; return 1; }
  done < <(find "$pear_app/Contents/Frameworks" -maxdepth 1 -type d -name '*.framework' -print0 2>/dev/null)

  # 5. finally the outer bundle
  pear_say "5/5 outer bundle"
  _pear_sign_one "$pear_app" "$pear_entdir/app-entitlements.plist" \
    || { pear_warn "outer bundle signing FAILED"; return 1; }

  return 0
}

# pear_verify_bundle <app_path>
pear_verify_bundle() {
  local pear_app="$1"
  pear_say "verifying signature"
  local pear_verify_rc=0
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$pear_app" 2>&1 | sed 's/^/    /' || pear_verify_rc=1
  if [ "$pear_verify_rc" -eq 0 ]; then
    pear_say "signature verifies"
  else
    pear_warn "codesign --verify reported issues (review output above)"
    return 1
  fi
  pear_say "architecture:"
  local pear_exe_name
  pear_exe_name="$(basename "${pear_app%.app}")"
  /usr/bin/file "$pear_app/Contents/MacOS/$pear_exe_name" 2>/dev/null | sed 's/^/    /' \
    || pear_warn "main executable not found: $pear_app/Contents/MacOS/$pear_exe_name"

  pear_say "entitlements embedded in outer bundle:"
  /usr/bin/codesign -d --entitlements :- "$pear_app" 2>/dev/null \
    | grep -oE '<key>[^<]+</key>' | sed 's/<[^>]*>//g' | sed 's/^/    /' \
    || pear_warn "no entitlements embedded"
}

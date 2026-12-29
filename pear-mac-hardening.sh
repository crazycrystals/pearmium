#!/usr/bin/env bash
# Root-owned macOS hardening helper for Pearmium.
#
# Configures:
#   - /Library/Managed Preferences/org.chromium.Chromium.plist (ProxyMode="direct")
#   - /Library/Application Support/Pearmium/ (optional enforce-cs-valid marker)
#   - User profile dir (~/Library/Application Support/Chromium): chmod 700,
#     Time Machine exclusion, and Spotlight .metadata_never_index marker.
#
# Usage:
#   sudo ./pear-mac-hardening.sh apply [--enforce-cs-valid] [--user USER]
#   ./pear-mac-hardening.sh status [--user USER]
#   sudo ./pear-mac-hardening.sh remove [--user USER]
set -euo pipefail

PEAR_MANAGED_DIR="/Library/Managed Preferences"
PEAR_MANAGED_PLIST="$PEAR_MANAGED_DIR/org.chromium.Chromium.plist"
PEAR_SYS_DIR="/Library/Application Support/Pearmium"
PEAR_ENFORCE_CS="$PEAR_SYS_DIR/enforce-cs-valid"
PEAR_PROFILE_NAME="${PEAR_PROFILE_DIR:-Chromium}"
[[ "$PEAR_PROFILE_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || { printf '[x] invalid PEAR_PROFILE_DIR\n' >&2; exit 1; }

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

ACTION="${1:-}"
[ -n "$ACTION" ] || die "usage: $0 apply|status|remove [--enforce-cs-valid] [--user USER]"
shift || true

TARGET_USER="${SUDO_USER:-$(id -un)}"
ENFORCE_CS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --enforce-cs-valid) ENFORCE_CS=1 ;;
    --user)
      shift
      [ $# -gt 0 ] || die "--user requires a username"
      TARGET_USER="$1"
      ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

resolve_user_home() {
  local u="$1"
  [[ "$u" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid username: $u"
  /usr/bin/dscl . -read "/Users/$u" NFSHomeDirectory 2>/dev/null | awk '/^NFSHomeDirectory: /{sub(/^NFSHomeDirectory: /, ""); print}'
}

TARGET_HOME=$(resolve_user_home "$TARGET_USER" || true)
if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
  warn "could not resolve home directory for user '$TARGET_USER'"
  PEAR_PROFILE_PATH=""
else
  PEAR_PROFILE_PATH="$TARGET_HOME/Library/Application Support/$PEAR_PROFILE_NAME"
fi

require_root() {
  [ "$(id -u)" -eq 0 ] || die "$ACTION requires root (run with sudo)"
}

case "$ACTION" in
  apply)
    require_root
    say "creating root-owned policy directory: $PEAR_MANAGED_DIR"
    mkdir -p "$PEAR_MANAGED_DIR" "$PEAR_SYS_DIR"
    chown root:wheel "$PEAR_MANAGED_DIR" "$PEAR_SYS_DIR"
    chmod 755 "$PEAR_MANAGED_DIR" "$PEAR_SYS_DIR"

    say "writing ProxyMode=direct into $PEAR_MANAGED_PLIST"
    python3 - "$PEAR_MANAGED_PLIST" <<'PY'
import os, plistlib, sys, tempfile
path = sys.argv[1]
if os.path.islink(path):
    raise SystemExit(f"refusing symlink: {path}")
data = {}
if os.path.exists(path):
    with open(path, "rb") as fh:
        existing = plistlib.load(fh)
    if isinstance(existing, dict):
        data = existing
data["ProxyMode"] = "direct"
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".pear-plist.")
try:
    with os.fdopen(fd, "wb") as fh:
        plistlib.dump(data, fh)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)
except Exception:
    if os.path.exists(tmp):
        os.unlink(tmp)
    raise
PY
    chown root:wheel "$PEAR_MANAGED_PLIST"
    chmod 644 "$PEAR_MANAGED_PLIST"
    /usr/bin/plutil -lint "$PEAR_MANAGED_PLIST"

    if [ "$ENFORCE_CS" -eq 1 ]; then
      say "enabling strict CS_VALID enforcement marker: $PEAR_ENFORCE_CS"
      [ ! -L "$PEAR_ENFORCE_CS" ] || die "refusing symlink: $PEAR_ENFORCE_CS"
      : > "$PEAR_ENFORCE_CS"
      chown root:wheel "$PEAR_ENFORCE_CS"
      chmod 644 "$PEAR_ENFORCE_CS"
    fi

    if [ -n "$PEAR_PROFILE_PATH" ] && [ -d "$PEAR_PROFILE_PATH" ] && [ ! -L "$PEAR_PROFILE_PATH" ]; then
      say "hardening profile dir for $TARGET_USER: $PEAR_PROFILE_PATH"
      sudo -u "$TARGET_USER" -- /bin/sh -c '
        p="$1"
        [ -d "$p" ] && [ ! -L "$p" ] || exit 1
        /bin/chmod 700 "$p"
        if [ -x /usr/bin/tmutil ]; then
          /usr/bin/tmutil addexclusion "$p" >/dev/null 2>&1 || true
        fi
        ni="$p/.metadata_never_index"
        if [ ! -L "$ni" ]; then
          : > "$ni"
          /bin/chmod 600 "$ni"
        fi
      ' sh "$PEAR_PROFILE_PATH"
      say "hardened profile dir, Time Machine exclusion, and Spotlight marker"
    elif [ -n "$PEAR_PROFILE_PATH" ]; then
      warn "profile dir not present yet: $PEAR_PROFILE_PATH (will also be hardened on launch)"
    fi
    say "done. Verify in Pearmium via chrome://policy"
    ;;

  status)
    echo "Managed plist: $PEAR_MANAGED_PLIST"
    if [ -f "$PEAR_MANAGED_PLIST" ]; then
      ls -l "$PEAR_MANAGED_PLIST"
      /usr/bin/defaults read "$PEAR_MANAGED_PLIST" ProxyMode 2>/dev/null | sed 's/^/  ProxyMode = /' || echo "  ProxyMode = <unset>"
    else
      echo "  (not installed)"
    fi
    echo "CS_VALID enforce marker: $PEAR_ENFORCE_CS"
    [ -f "$PEAR_ENFORCE_CS" ] && ls -l "$PEAR_ENFORCE_CS" || echo "  (not set)"
    if [ -n "$PEAR_PROFILE_PATH" ]; then
      echo "Profile dir: $PEAR_PROFILE_PATH"
      if [ -d "$PEAR_PROFILE_PATH" ]; then
        stat -f "  mode=%Lp owner=%Su" "$PEAR_PROFILE_PATH"
        /usr/bin/tmutil isexcluded "$PEAR_PROFILE_PATH" 2>/dev/null | sed 's/^/  /' || true
        [ -f "$PEAR_PROFILE_PATH/.metadata_never_index" ] && echo "  Spotlight: excluded (.metadata_never_index)" || echo "  Spotlight: NOT excluded"
      else
        echo "  (not created yet)"
      fi
    fi
    ;;

  remove)
    require_root
    if [ -f "$PEAR_MANAGED_PLIST" ]; then
      say "removing ProxyMode from $PEAR_MANAGED_PLIST"
      python3 - "$PEAR_MANAGED_PLIST" <<'PY'
import os, plistlib, sys, tempfile
path = sys.argv[1]
if os.path.islink(path):
    raise SystemExit(f"refusing symlink: {path}")
with open(path, "rb") as fh:
    data = plistlib.load(fh)
if isinstance(data, dict):
    data.pop("ProxyMode", None)
    if data:
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".pear-plist.")
        try:
            with os.fdopen(fd, "wb") as fh:
                plistlib.dump(data, fh)
            os.chmod(tmp, 0o644)
            os.replace(tmp, path)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise
    else:
        os.remove(path)
PY
    fi
    rm -f "$PEAR_ENFORCE_CS"
    say "removed Pearmium managed policy entries"
    ;;

  *)
    die "usage: $0 apply|status|remove [--enforce-cs-valid] [--user USER]"
    ;;
esac

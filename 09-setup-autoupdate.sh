#!/usr/bin/env bash
# Install Pearmium Updater.app, updater scripts, designated requirement, and hourly LaunchAgent on macOS.
# Ref: https://developer.apple.com/documentation/usernotifications
set -euo pipefail

PEAR_LOCAL="$HOME/Library/Application Support/PearChromium"
PEAR_AGENT_DIR="$HOME/Library/LaunchAgents"
PEAR_PLIST="$PEAR_AGENT_DIR/com.pear.chromium.updater.plist"
PEAR_ENV_BASEURL="${PEAR_BASEURL:-}"
PEAR_SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$PEAR_SCRIPTS/lib/common.sh"
PEAR_CSREQ_SRC="$PEAR_SCRIPTS/signing/pearmium-designated.csreq"
# Pinned designated requirement; changing either orphans saved Login Keychain items.
PEAR_EXPECT_ID='org.chromium.Chromium'
PEAR_EXPECT_LEAF='26f714531624b1b35f859bfc19188c2ece6608c8'

mkdir -p "$PEAR_LOCAL" "$PEAR_LOCAL/stage" "$PEAR_AGENT_DIR"
chmod 700 "$PEAR_LOCAL"

# Preserve existing updater.conf settings on re-run (env > existing > default).
pear_conf_get() {
  [ -f "$PEAR_LOCAL/updater.conf" ] || return 0
  sed -n "s/^$1=\"\(.*\)\"$/\1/p" "$PEAR_LOCAL/updater.conf" | tail -1
}
if [ -z "${PEAR_ARCH:-}" ]; then
  if [ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
    PEAR_ARCH="arm64"
  else
    case "$(uname -m)" in
      arm64)  PEAR_ARCH="arm64" ;;
      x86_64) PEAR_ARCH="x64" ;;
      *)      die "unsupported macOS architecture: $(uname -m)" ;;
    esac
  fi
fi
case "$PEAR_ARCH" in
  arm64) PEAR_CHANNEL_PREFIX="" ;;
  x64)   PEAR_CHANNEL_PREFIX="/x64" ;;
  *)     die "PEAR_ARCH must be arm64 or x64 (got '$PEAR_ARCH')" ;;
esac

PEAR_BASEURL="${PEAR_ENV_BASEURL:-$(pear_conf_get PEAR_BASEURL)}"
PEAR_BASEURL="${PEAR_BASEURL:-https://$PEAR_DOMAIN}"
PEAR_BASEURL="${PEAR_BASEURL%/}"
if ! printf '%s' "$PEAR_BASEURL" | /usr/bin/grep -Eq '^https://[A-Za-z0-9.-]+(:[0-9]+)?$'; then
  die "PEAR_BASEURL must be an https:// origin without path or unsafe characters (got '$PEAR_BASEURL')"
fi
PEAR_IDENTITY="${PEAR_IDENTITY:-$(pear_conf_get PEAR_IDENTITY)}"
case "$PEAR_IDENTITY" in
  *"'"*|*'"'*|*'$'*|*'`'*|*'\'*|*"
"*)
    die "PEAR_IDENTITY contains disallowed shell metacharacters or newline"
    ;;
esac
say "endpoint: $PEAR_BASEURL (arch: $PEAR_ARCH)"

say "[1/6] checking the endpoint serves what the updater needs"
# The updater's own transport, tested the way it uses it. -f turns an HTTP error
# into a failure, and there is no -k: an unverifiable certificate fails here
# rather than on the first unattended run. Expect 200 200 404 206.
pear_code() { curl -s --proto '=https' --proto-redir '=https' --tlsv1.2 -o /dev/null -w '%{http_code}' --max-time 30 "$@" || echo 000; }
pear_manifest=$(curl -fsS --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 30 "$PEAR_BASEURL$PEAR_CHANNEL_PREFIX/manifest.json") \
  || die "cannot fetch $PEAR_BASEURL$PEAR_CHANNEL_PREFIX/manifest.json (DNS, TLS or server problem)"
pear_artifact=$(PEAR_JSON="$pear_manifest" /usr/bin/osascript -l JavaScript - <<'PEARJXA'
ObjC.import("Foundation");
function run() {
  var s = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("PEAR_JSON")) || "";
  var m = JSON.parse(s);
  var v = m.zip_filename || m.filename || "";
  if (!v) $.exit(1);
  return String(v);
}
PEARJXA
  ) || die "manifest.json is not valid or has no filename"
printf '%s' "$pear_artifact" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._+-]*\.(app\.zip|tar\.zst)$' \
  || die "manifest artifact name has unexpected shape: $pear_artifact"
pear_c_status=$(pear_code "$PEAR_BASEURL/status.json")
pear_c_missing=$(pear_code "$PEAR_BASEURL/__pear_nope__")
pear_c_range=$(pear_code -r 0-0 "$PEAR_BASEURL$PEAR_CHANNEL_PREFIX/$pear_artifact")
say "    manifest 200  status $pear_c_status  missing $pear_c_missing  ranged-artifact $pear_c_range"
[ "$pear_c_status" = 200 ] || die "status.json is not served (got $pear_c_status) - failed builds would be invisible"
[ "$pear_c_range" = 206 ]  || warn "    ranged GET gave $pear_c_range, not 206 - interrupted downloads will restart from zero"
[ "$pear_c_missing" = 404 ] || warn "    nonexistent path gave $pear_c_missing, not 404"

say "[2/6] installing updater + signing library"
cp -f "$PEAR_SCRIPTS/pear-updater.sh"  "$PEAR_LOCAL/pear-updater.sh"
cp -f "$PEAR_SCRIPTS/pear-codesign.sh" "$PEAR_LOCAL/pear-codesign.sh"
chmod 700 "$PEAR_LOCAL/pear-updater.sh" "$PEAR_LOCAL/pear-codesign.sh"

say "[3/6] installing pinned designated requirement"
[ -f "$PEAR_CSREQ_SRC" ] || die "missing $PEAR_CSREQ_SRC"
pear_req=$(csreq -r "$PEAR_CSREQ_SRC" -t 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//') || die "csreq cannot parse $PEAR_CSREQ_SRC"
pear_want_req="designated => identifier \"$PEAR_EXPECT_ID\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
pear_want_req_alt="identifier \"$PEAR_EXPECT_ID\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
if [ "$pear_req" != "$pear_want_req" ] && [ "$pear_req" != "$pear_want_req_alt" ]; then
  die "csreq does not exactly match pinned requirement: $pear_req"
fi
cp -f "$PEAR_CSREQ_SRC" "$PEAR_LOCAL/pearmium-designated.csreq"
chmod 600 "$PEAR_LOCAL/pearmium-designated.csreq"
say "    $pear_req"

say "[4/6] writing updater.conf"
cat > "$PEAR_LOCAL/updater.conf" <<PEAREOF
# Configuration for pear-updater.sh
# HTTPS endpoint serving dist/ (manifest.json, status.json, the artifact).
PEAR_BASEURL="$PEAR_BASEURL"
# Only used for artifacts published before box-side signing ("signed": true).
PEAR_IDENTITY="$PEAR_IDENTITY"
PEAREOF
chmod 600 "$PEAR_LOCAL/updater.conf"
[ -n "$PEAR_IDENTITY" ] && say "    kept PEAR_IDENTITY=$PEAR_IDENTITY"

# Remove legacy SSH updater credentials if present from older installs.
for pear_old in id_pear_update id_pear_update.pub known_hosts; do
  if [ -e "$PEAR_LOCAL/$pear_old" ]; then
    rm -f "$PEAR_LOCAL/$pear_old"
    say "    removed retired ssh credential: $pear_old"
  fi
done

say "[5/6] building Pearmium Updater.app"
PEAR_HELPER="$PEAR_LOCAL/Pearmium Updater.app"
PEAR_HELPER_EXE="$PEAR_HELPER/Contents/MacOS/Pearmium Updater"
PEAR_HELPER_ID="com.pear.pearmium.updater"
PEAR_LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
pear_helper_ok=0
if xcrun --find swiftc > /dev/null 2>&1; then
  # Same identity as the browser when it is here: a cert-based designated
  # requirement survives rebuilds, so what macOS remembers about the app
  # (Background Items, permission to quit Pearmium) does too. Ad-hoc works, but
  # every rebuild then looks like a new app.
  pear_sign_id=""
  if [ -n "$PEAR_IDENTITY" ] \
     && security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$PEAR_IDENTITY\""; then
    pear_sign_id="$PEAR_IDENTITY"
  else
    warn "    signing identity '${PEAR_IDENTITY:-<none>}' not found - signing ad-hoc"
  fi
  pear_build=$(mktemp -d "${TMPDIR:-/tmp}/pearmium-updater.XXXXXX")
  pear_keep_log=0
  trap 'rm -rf "${pear_build:-}"; [ "${pear_keep_log:-0}" = "1" ] || rm -f "${pear_build_log:-}"' EXIT
  pear_build_log=$(mktemp "${TMPDIR:-/tmp}/pearmium-updater-log.XXXXXX")
  chmod 600 "$pear_build_log"
  if "$PEAR_SCRIPTS/updater-app/build.sh" "$pear_build" "$pear_sign_id" > "$pear_build_log" 2>&1; then
    # Never swap the bundle out from under a running instance: it may be in the
    # middle of a Restart & Update, with the browser already closed.
    for pear_i in $(seq 1 90); do
      pgrep -fx "$PEAR_HELPER_EXE" > /dev/null 2>&1 || break
      [ "$pear_i" = 1 ] && say "    waiting for a running Pearmium Updater to finish"
      sleep 2
    done
    if pgrep -fx "$PEAR_HELPER_EXE" > /dev/null 2>&1; then
      die "Pearmium Updater is still running after 180s; refusing to swap bundle in place"
    fi
    rm -rf "$PEAR_HELPER.new" "$PEAR_HELPER.old"
    ditto "$pear_build/Pearmium Updater.app" "$PEAR_HELPER.new"
    if [ -d "$PEAR_HELPER" ]; then
      mv "$PEAR_HELPER" "$PEAR_HELPER.old"
    fi
    if ! mv "$PEAR_HELPER.new" "$PEAR_HELPER"; then
      [ -d "$PEAR_HELPER.old" ] && mv "$PEAR_HELPER.old" "$PEAR_HELPER"
      die "failed to install $PEAR_HELPER"
    fi
    rm -rf "$PEAR_HELPER.old"
    # So that a notification click can find it: macOS launches the app that
    # posted a notification by bundle id, through LaunchServices.
    "$PEAR_LSREGISTER" -f "$PEAR_HELPER" || true
    if /usr/bin/codesign --verify --strict "$PEAR_HELPER" && [ -x "$PEAR_HELPER_EXE" ]; then
      pear_helper_ok=1
      say "    $(/usr/bin/codesign -d -r- "$PEAR_HELPER" 2>&1 | sed -n 's/^designated => //p')"
      rm -f "$pear_build_log"
    else
      warn "    the installed app does not verify - keeping the script launcher"
    fi
  else
    pear_keep_log=1
    warn "    building the app failed (log: $pear_build_log) - keeping the script launcher"
  fi
  rm -rf "$pear_build"
else
  warn "    swiftc not found (install Xcode) - keeping the script launcher, so"
  warn "    notifications stay plain: no Restart & Update button"
fi

say "[6/6] installing LaunchAgent (checks hourly)"
# Named wrapper (not /bin/bash) so Login Items displays "Pearmium Updater".
PEAR_LAUNCHER="$PEAR_LOCAL/Pearmium Updater"
cat > "$PEAR_LAUNCHER" <<'PEAREOF'
#!/bin/bash
# Pearmium Updater - run hourly by ~/Library/LaunchAgents/com.pear.chromium.updater.plist
# This file exists for its NAME (see 09-setup-autoupdate.sh). Keep it one line.
exec /bin/bash "$(dirname "$0")/pear-updater.sh"
PEAREOF
chmod 700 "$PEAR_LAUNCHER"

if [ "$pear_helper_ok" = 1 ]; then PEAR_PROGRAM="$PEAR_HELPER_EXE"; else PEAR_PROGRAM="$PEAR_LAUNCHER"; fi
python3 - "$PEAR_SCRIPTS/com.pear.chromium.updater.plist" "$PEAR_PLIST" "$PEAR_PROGRAM" "$PEAR_LOCAL/launchd.log" <<'PYEOF'
import sys
from xml.sax.saxutils import escape
src, dst, prog, log = sys.argv[1:5]
data = open(src, "r", encoding="utf-8").read()
data = data.replace("PEAR_PROGRAM_PATH", escape(prog)).replace("PEAR_LOG_PATH", escape(log))
with open(dst, "w", encoding="utf-8") as fh:
    fh.write(data)
PYEOF
if [ "$pear_helper_ok" = 1 ]; then
  # Tells Background Items which app this agent belongs to. Rejected earlier when
  # the only candidate was the browser's org.chromium.Chromium, which the stale
  # Chromium.app shares; the updater app's own id is unambiguous.
  /usr/libexec/PlistBuddy -c "Add :AssociatedBundleIdentifiers array" \
    -c "Add :AssociatedBundleIdentifiers:0 string $PEAR_HELPER_ID" "$PEAR_PLIST"
fi
plutil -lint "$PEAR_PLIST"
# Checks that can fail: the plist must point at the chosen program, ask for a
# scheduled run, and the program must be executable.
[ "$(plutil -extract ProgramArguments.0 raw "$PEAR_PLIST")" = "$PEAR_PROGRAM" ] \
  || die "plist ProgramArguments[0] is not $PEAR_PROGRAM"
[ "$(plutil -extract ProgramArguments.1 raw "$PEAR_PLIST")" = "--scheduled" ] \
  || die "plist ProgramArguments[1] is not --scheduled"
[ -x "$PEAR_PROGRAM" ] || die "program is not executable: $PEAR_PROGRAM"
launchctl unload "$PEAR_PLIST" 2>/dev/null || true
launchctl load "$PEAR_PLIST"
say "    loaded: $(launchctl list | grep pear.chromium || echo 'not listed yet')"
say "    program: $PEAR_PROGRAM"

if [ "$pear_helper_ok" = 1 ]; then
  pear_ns=$("$PEAR_HELPER_EXE" --status 2>/dev/null || echo "authorization=unknown")
  case "$pear_ns" in
    *authorization=authorized*|*authorization=provisional*) ;;
    *authorization=denied*)
      warn "    notifications are turned OFF for Pearmium Updater; turn them on in"
      warn "    System Settings > Notifications, or update notices will not be shown" ;;
    *)
      # Through `open`, so that the prompt is the app's own and is answered once.
      say "    asking for permission to notify - click Allow on the prompt"
      open -W -n "$PEAR_HELPER" --args --setup || true
      pear_ns=$("$PEAR_HELPER_EXE" --status 2>/dev/null || echo "authorization=unknown") ;;
  esac
  say "    notifications: $pear_ns"
fi

echo
say "AUTO-UPDATE READY"
echo "  endpoint : $PEAR_BASEURL"
echo "  updater  : $PEAR_LOCAL/pear-updater.sh"
echo "  program  : $PEAR_PROGRAM"
echo "  log      : $PEAR_LOCAL/updater.log"
echo "  interval : hourly + at login"
echo
echo "  Check System Settings > General > Login Items & Extensions > 'Allow in the"
echo "  Background': it should read 'Pearmium Updater', and it must stay ON."
if [ "$pear_helper_ok" = 1 ]; then
  case "${pear_ns:-}" in
    *style=banners*)
      echo
      echo "  Optional: System Settings > Notifications > Pearmium Updater > 'Alerts'"
      echo "  keeps 'update ready' on screen until you choose Restart & Update or Later."
      echo "  (Banners slide away after a few seconds; they stay in Notification Center.)" ;;
  esac
fi

#!/usr/bin/env bash
# Unattended macOS updater driven by LaunchAgent / Pearmium Updater.app.
# Fetches manifest/status over HTTPS and verifies bundles locally against the
# pinned designated requirement (pearmium-designated.csreq).
#
# Env contract with Pearmium Updater.app:
#   PEAR_DEFER_EXIT=75, PEAR_QUIET_DEFER=1, PEAR_LOCK_WAIT=N, PEAR_TRIGGER=...
# Browser staged-update marker:
#   $PEAR_STAGE/update-ready (read by pearmium-staged-update-relaunch-mac.patch)
set -uo pipefail

PEAR_HOME="${HOME}"
PEAR_LOCAL="$PEAR_HOME/Library/Application Support/PearChromium"
PEAR_STAGE="$PEAR_LOCAL/stage"
PEAR_LOG="$PEAR_LOCAL/updater.log"
PEAR_CONF="$PEAR_LOCAL/updater.conf"
PEAR_INSTALL_DIR="${PEAR_INSTALL_DIR:-/Applications}"
PEAR_APP_NAME=""
PEAR_IDENTITY="${PEAR_IDENTITY:-}"
PEAR_PROFILE_DIR="${PEAR_PROFILE_DIR:-Chromium}"
PEAR_CSREQ="${PEAR_CSREQ:-$PEAR_LOCAL/pearmium-designated.csreq}"

# Parse updater.conf as plain KEY=VALUE pairs (never source untrusted shell code).
pear_load_conf() {
  local line key val
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    val=${line#*=}
    case "$val" in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    case "$key" in
      PEAR_BASEURL)     PEAR_BASEURL="$val" ;;
      PEAR_IDENTITY)    PEAR_IDENTITY="$val" ;;
      PEAR_INSTALL_DIR) PEAR_INSTALL_DIR="$val" ;;
      PEAR_PROFILE_DIR) PEAR_PROFILE_DIR="$val" ;;
    esac
  done < "$1"
}
pear_load_conf "$PEAR_CONF"
if [ -n "${PEAR_BASEURL:-}" ]; then
  if ! printf '%s' "$PEAR_BASEURL" | /usr/bin/grep -Eq '^https://[A-Za-z0-9.-]+(:[0-9]+)?$'; then
    echo "ERROR: invalid PEAR_BASEURL in $PEAR_CONF" >&2
    exit 1
  fi
fi
if [ -n "${PEAR_INSTALL_DIR:-}" ]; then
  case "$PEAR_INSTALL_DIR" in
    /*)
      case "$PEAR_INSTALL_DIR" in
        *"/.."*|*"../"*|*"
"*) echo "ERROR: invalid PEAR_INSTALL_DIR in $PEAR_CONF" >&2; exit 1 ;;
      esac ;;
    *) echo "ERROR: invalid PEAR_INSTALL_DIR in $PEAR_CONF" >&2; exit 1 ;;
  esac
fi
if [ -n "${PEAR_PROFILE_DIR:-}" ]; then
  if ! printf '%s' "$PEAR_PROFILE_DIR" | /usr/bin/grep -Eq '^[A-Za-z0-9._ -]+$'; then
    PEAR_PROFILE_DIR=""
  fi
fi

mkdir -p "$PEAR_LOCAL" "$PEAR_STAGE"
chmod 700 "$PEAR_LOCAL" "$PEAR_STAGE"
if [ -L "$PEAR_LOG" ]; then
  echo "ERROR: refusing symlink log path $PEAR_LOG" >&2
  exit 1
fi
exec >> "$PEAR_LOG" 2>&1


# Track contiguous warnings so pear_on_exit can summarize what failed.
PEAR_LAST_WARN=""
pear_say()  { PEAR_LAST_WARN=""; printf '\033[1;32m==>\033[0m %s\n' "$*"; }
pear_warn() { PEAR_LAST_WARN="${PEAR_LAST_WARN:+$PEAR_LAST_WARN; }$*"; printf '\033[1;33m[!]\033[0m %s\n' "$*"; }

echo
echo "================ pear-updater $(date -Iseconds) ${PEAR_TRIGGER:+($PEAR_TRIGGER) }================"

# Atomic mkdir lock preventing concurrent runs from corrupting .part downloads.
PEAR_LOCK="$PEAR_LOCAL/.updater.lock"
pear_lock() {
  local waited=0 max="${PEAR_LOCK_WAIT:-0}" holder mtime age
  case "$max" in ''|*[!0-9]*) max=0 ;; esac
  while ! mkdir "$PEAR_LOCK" 2>/dev/null; do
    holder=$(cat "$PEAR_LOCK/pid" 2>/dev/null || echo)
    case "$holder" in ''|*[!0-9]*) holder="" ;; esac
    mtime=$(stat -f %m "$PEAR_LOCK" 2>/dev/null || date +%s)
    age=$(( $(date +%s) - mtime ))
    # Steal it atomically if its owner is gone, or if it is older than any real run can be
    # (curl caps an artifact attempt at 30 min, and retries twice).
    if { [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; } || [ "$age" -gt 10800 ]; then
      local stale="$PEAR_LOCK.stale.$$"
      if mv "$PEAR_LOCK" "$stale" 2>/dev/null; then
        pear_warn "removing stale updater lock (pid ${holder:-?}, ${age}s old)"
        rm -rf "$stale"
      fi
      continue
    fi
    if [ "$waited" -ge "$max" ]; then
      pear_say "another updater run (pid ${holder:-?}) is in progress - leaving it to finish"
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
  echo $$ > "$PEAR_LOCK/pid"
  trap pear_on_exit EXIT
}
# (taken below, once pear_on_exit exists)

# ------------------------------------------------------------ transport
PEAR_BASEURL="${PEAR_BASEURL:-https://pearmium.blobfox.org}"
PEAR_BASEURL="${PEAR_BASEURL%/}"

if [ -z "${PEAR_ARCH:-}" ]; then
  if [ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
    PEAR_ARCH="arm64"
  else
    case "$(uname -m)" in
      arm64)  PEAR_ARCH="arm64" ;;
      x86_64) PEAR_ARCH="x64" ;;
      *)      PEAR_ARCH="unknown" ;;
    esac
  fi
fi
case "$PEAR_ARCH" in
  arm64) PEAR_CHANNEL_PREFIX="" ;;
  x64)   PEAR_CHANNEL_PREFIX="/x64" ;;
  *)     pear_warn "unsupported macOS architecture: '$PEAR_ARCH'"; exit 1 ;;
esac

pear_curl() {
  /usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 1800 --retry 2 --retry-delay 3 "$@"
}

pear_json_get() {
  local json="$1" key="$2" fallback="${3:-}"
  PEAR_JSON="$json" /usr/bin/osascript -l JavaScript - "$key" "$fallback" 2>/dev/null <<'PEARJXA'
ObjC.import("Foundation");
function run(argv) {
  var raw = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("PEAR_JSON")) || "";
  var obj = JSON.parse(raw);
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) $.exit(1);
  var key = String(argv[0]);
  var fb = argv.length > 1 ? String(argv[1]) : "";
  var val = obj[key];
  if (val === undefined || val === null) {
    if (fb === "__REQ__") $.exit(1);
    return fb;
  }
  if (typeof val === "boolean") return val ? "1" : "0";
  return String(val);
}
PEARJXA
}

PEAR_EXPECT_ID='org.chromium.Chromium'
PEAR_EXPECT_LEAF='26f714531624b1b35f859bfc19188c2ece6608c8'
PEAR_MAC_SIGNER_PUBKEY='MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAy1AIzCfkxBlyD8C+Zls8pGC92fR2+q8TKvuSLRcew8h3EuiTbk3h1Tm73y0fJoHaD4/eCfhwbFkgKspDfUgBhvZlNIIg5oHgJfaoIc+6SPpTVWGEdO4g0sKJ0CmK0NvdFWnW4u8IbJrpqJzRK8AD/C8zRjBLP26XktxQGvWvILNygtg/VylCub9mvaUu+2Nf0eXpn9xFDwi1Q4Rsl0Ecd14mNwPF4XtAAJe8l15jNAMAUgsk/qGhgvzSj6rmioqBmK9R9RJSR8kWNXuSCJwlzMqJkDkTFzKgeUsnnT7HTOAeIuo4AJGkiVQu/u1Da/UpCQnbNyejWZ5EuLOUZ9x0vb0ig/8Ob2L+ehaD5f/vKcofsSjVk1JfOpmXEx4ijeKRnjU3rZEJSO6stqGCBl9Xxk1dli3Y0mEaBq0Vm6Gkk61vM/dDEjP/WAfzYO2PynIi5xD2t4MF63QljSA0QPCDFTBb4aXV6uQ+r7N1w3HZMmLiDicKz56BRrOlAHOE+lfdAgMBAAE='

pear_verify_manifest_sig() {
  local env_json="$1" schema payload sig env_ver tmp
  schema=$(pear_json_get "$env_json" schema 0) || return 1
  [ "$schema" = "1" ] || return 1
  payload=$(pear_json_get "$env_json" payload __REQ__) || return 1
  sig=$(pear_json_get "$env_json" sig __REQ__) || return 1
  env_ver=$(pear_json_get "$env_json" version "")
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/pear-sig.XXXXXX") || return 1
  chmod 700 "$tmp"
  trap 'rm -rf "$tmp"' RETURN INT TERM
  if ! printf '%s' "$payload" | /usr/bin/base64 -D > "$tmp/payload.json" \
     || ! printf '%s' "$sig" | /usr/bin/base64 -D > "$tmp/sig.bin" \
     || ! printf '%s' "$PEAR_MAC_SIGNER_PUBKEY" | /usr/bin/base64 -D > "$tmp/pub.der" \
     || ! /usr/bin/openssl pkey -pubin -inform DER -in "$tmp/pub.der" -out "$tmp/pub.pem" >/dev/null 2>&1 \
     || ! /usr/bin/openssl dgst -sha256 -verify "$tmp/pub.pem" -signature "$tmp/sig.bin" "$tmp/payload.json" >/dev/null 2>&1; then
    return 1
  fi
  local inner_ver
  inner_ver=$(pear_json_get "$(/bin/cat "$tmp/payload.json")" version "")
  if [ -n "$env_ver" ] && [ "$env_ver" != "$inner_ver" ]; then
    return 1
  fi
  /bin/cat "$tmp/payload.json"
}

pear_fetch_manifest() { pear_curl "$PEAR_BASEURL$PEAR_CHANNEL_PREFIX/manifest.sig.json"; }
pear_fetch_status()   { pear_curl "$PEAR_BASEURL/status.json"; }

# Resumable artifact download; caller verifies sha256 before promoting .part.
pear_fetch_artifact() {
  local pear_rc pear_http
  pear_http=$(/usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -C - --max-time 1800 --retry 2 --retry-delay 3 \
    -w '%{http_code}' -o "$2" "$PEAR_BASEURL$PEAR_CHANNEL_PREFIX/$1")
  pear_rc=$?
  # Only treat curl rc 22 as resumable-complete when HTTP status is 416; fail on 404/403/5xx.
  case "$pear_rc" in
    0|33) return 0 ;;
    22) [ "$pear_http" = "416" ] && return 0; return 22 ;;
    *) return "$pear_rc" ;;
  esac
}

pear_host() {
  local h="${PEAR_BASEURL#*://}"
  h="${h%%/*}"
  printf '%s' "${h%%:*}"
}

PEAR_DIAGNOSED=0
pear_explain_fetch_failure() {
  local what="$1" rc="$2" host
  host=$(pear_host)
  case "$rc" in
    6)  pear_warn "cannot resolve $host while fetching $what (curl rc=6, DNS)" ;;
    7)  pear_warn "connection to $host refused while fetching $what (curl rc=7)" ;;
    28) pear_warn "timed out reaching $host for $what (curl rc=28) - offline, or $host resolves somewhere unreachable from here" ;;
    35|51|53|54|58|59|60|64|66|77|80|82|83|90|91)
        pear_warn "TLS verification FAILED for $host while fetching $what (curl rc=$rc)"
        pear_warn "whatever answered is not serving a valid certificate for $host (check DNS/proxy/hairpin)"
        if [ "$PEAR_DIAGNOSED" = 0 ]; then
          PEAR_DIAGNOSED=1
          pear_tls_diagnose "$host"
        fi
        ;;
    22) pear_warn "$host answered $what with an HTTP error (curl rc=22) - the web server is up but is not serving it" ;;
    *)  pear_warn "fetching $what from $host failed (curl rc=$rc)" ;;
  esac
}

# What does the name resolve to from HERE, and what certificate does that
# address present? </dev/null makes s_client hang up after the handshake.
pear_tls_diagnose() {
  local host="$1" ip cert
  ip=$(/usr/bin/dscacheutil -q host -a name "$host" 2>/dev/null | awk '/^ip_address:/ {print $2; exit}')
  cert=$(/usr/bin/openssl s_client -connect "$host:443" -servername "$host" </dev/null 2>/dev/null \
           | /usr/bin/openssl x509 -noout -subject -issuer -enddate 2>/dev/null | tr '\n' ' ')
  pear_warn "  $host resolves to ${ip:-?} here, and that presented: ${cert:-<no certificate>}"
}

# ------------------------------------------------------------ notifications
PEAR_NOTIFIER="${PEAR_NOTIFIER:-$PEAR_LOCAL/Pearmium Updater.app/Contents/MacOS/Pearmium Updater}"

# Pass notification text via argv (never interpolated into AppleScript source).
pear_notifier_verified() {
  local app_dir="${PEAR_NOTIFIER%/Contents/MacOS/Pearmium Updater}"
  [ -x "$PEAR_NOTIFIER" ] && [ ! -L "$PEAR_NOTIFIER" ] && [ -d "$app_dir" ] && [ ! -L "$app_dir" ] || return 1
  local req="identifier \"com.pear.pearmium.updater\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
  /usr/bin/codesign --verify --deep --strict "$app_dir" >/dev/null 2>&1 \
    && /usr/bin/codesign --verify -R "=$req" "$app_dir" >/dev/null 2>&1
}

pear_notify() {
  local kind="$1" title="$2" body="$3" fallback="${4:-$3}" rc
  if pear_notifier_verified; then
    "$PEAR_NOTIFIER" --notify --kind "$kind" --title "$title" --body "$body" \
      --version "${PEAR_VERSION:-}" --app "${PEAR_INSTALLED_APP:-}"
    rc=$?
    case "$rc" in
      0)  return 0 ;;
      77) # The user turned these off in System Settings. Respect it rather
          # than going around it via osascript, but leave a trace.
          pear_warn "notifications are off for Pearmium Updater in System Settings - not shown: $title"
          return 0 ;;
      *)  pear_warn "Pearmium Updater.app could not post a notification (rc=$rc) - falling back to osascript" ;;
    esac
  fi
  /usr/bin/osascript - "$title" "$fallback" > /dev/null 2>&1 <<'PEAROSA' || true
on run argv
  display notification (item 2 of argv) with title "Pearmium Updater" subtitle (item 1 of argv)
end run
PEAROSA
}

# ------------------------------------------------------ failed-run notice
PEAR_TRANSIENT=0
PEAR_QUIET_FAIL=0
PEAR_FAIL_NOTIFIED="$PEAR_LOCAL/last-notified-update-failure"

# Stage/update-ready marks a verified update waiting for browser quit; touching the
# installed .app nudges Chromium's kqueue watcher immediately.
PEAR_READY="$PEAR_STAGE/update-ready"
# Use printf instead of pear_say so PEAR_LAST_WARN stays intact for pear_on_exit.
pear_ready_log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
pear_poke_browser() {
  [ -n "${PEAR_INSTALLED_APP:-}" ] && [ -d "$PEAR_INSTALLED_APP" ] \
    && /usr/bin/touch "$PEAR_INSTALLED_APP" 2>/dev/null
  return 0
}
pear_ready_set() {
  [ ! -L "$PEAR_READY" ] || rm -f "$PEAR_READY"
  [ "$(cat "$PEAR_READY" 2>/dev/null)" = "$1" ] && return 0
  local tmp
  tmp=$(/usr/bin/mktemp "$PEAR_STAGE/update-ready.XXXXXX") || return 0
  printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$PEAR_READY" || { rm -f "$tmp"; return 0; }
  pear_ready_log "marked $1 ready for the browser (stage/update-ready)"
  pear_poke_browser
}
pear_ready_clear() {
  [ -e "$PEAR_READY" ] || [ -e "$PEAR_READY.tmp" ] || return 0
  rm -f "$PEAR_READY" "$PEAR_READY.tmp"
  pear_ready_log "cleared stage/update-ready${1:+ ($1)}"
  pear_poke_browser
}

pear_on_exit() {
  local rc=$? key marker mkey mts now
  if [ "$(cat "$PEAR_LOCK/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -rf "$PEAR_LOCK"
  fi
  [ "$rc" = 1 ] || return 0
  # Whatever failed, the browser must stop offering this update.
  pear_ready_clear "run failed"
  [ "$PEAR_TRANSIENT" = 0 ] && [ "$PEAR_QUIET_FAIL" = 0 ] && [ -n "${PEAR_VERSION:-}" ] || return 0
  key="$PEAR_VERSION | ${PEAR_LAST_WARN:-?}"
  marker=$(cat "$PEAR_FAIL_NOTIFIED" 2>/dev/null || echo)
  mkey=${marker%$'\t'*}
  mts=${marker##*$'\t'}
  [ "$mkey" = "$marker" ] && mts=0
  case "$mts" in ''|*[!0-9]*) mts=0 ;; esac
  now=$(date +%s)
  if [ "$mkey" != "$key" ] || [ $(( now - mts )) -ge 86400 ]; then
    pear_notify error "Pearmium $PEAR_VERSION was not installed" \
      "${PEAR_LAST_WARN:-See the updater log.}"
    printf '%s\t%s' "$key" "$now" > "$PEAR_FAIL_NOTIFIED"
  fi
}

pear_lock || exit 73

# Count consecutive unreachable runs (last-contact = "<epoch>\t<failures>").
PEAR_CONTACT="$PEAR_LOCAL/last-contact"
PEAR_CONTACT_NOTIFIED="$PEAR_LOCAL/last-notified-contact"
PEAR_CONTACT_STALE_DAYS="${PEAR_CONTACT_STALE_DAYS:-3}"
case "$PEAR_CONTACT_STALE_DAYS" in ''|*[!0-9]*) PEAR_CONTACT_STALE_DAYS=3 ;; esac

pear_contact_ok() {
  printf '%s\t0\n' "$(date +%s)" > "$PEAR_CONTACT"
  rm -f "$PEAR_CONTACT_NOTIFIED"
}

pear_contact_failed() {
  local reason="$1" line last fails now days marker
  now=$(date +%s)
  line=$(cat "$PEAR_CONTACT" 2>/dev/null || echo)
  last=${line%%$'\t'*}
  case "$line" in *$'\t'*) fails=${line#*$'\t'} ;; *) fails=0 ;; esac
  # No record yet (first run after this was added): start the clock now rather
  # than treating "never" as infinitely stale.
  case "$last" in ''|*[!0-9]*) last=$now ;; esac
  case "$fails" in ''|*[!0-9]*) fails=0 ;; esac
  fails=$((fails + 1))
  printf '%s\t%s\n' "$last" "$fails" > "$PEAR_CONTACT"
  days=$(( (now - last) / 86400 ))
  # Both conditions on purpose: age catches a long outage, and the count keeps
  # the first failed run after waking from a week asleep from crying wolf.
  if [ "$days" -ge "$PEAR_CONTACT_STALE_DAYS" ] && [ "$fails" -ge 3 ]; then
    pear_warn "NO CONTACT with $(pear_host) for $days days ($fails failed runs in a row) - updates are not arriving"
    marker=$(cat "$PEAR_CONTACT_NOTIFIED" 2>/dev/null || echo 0)
    case "$marker" in ''|*[!0-9]*) marker=0 ;; esac
    if [ $(( now - marker )) -ge 86400 ]; then
      pear_notify contact "Pearmium can't reach its update server" \
        "No contact with $(pear_host) for $days days ($reason). Security updates are not arriving."
      printf '%s' "$now" > "$PEAR_CONTACT_NOTIFIED"
    fi
  fi
}

pear_say "source: $PEAR_BASEURL (arch: $PEAR_ARCH)"

# ------------------------------------------------------ build health check
PEAR_STALE_DAYS="${PEAR_STALE_DAYS:-10}"
PEAR_RUN_STALE_DAYS="${PEAR_RUN_STALE_DAYS:-2}"
PEAR_NOTIFIED="$PEAR_LOCAL/last-notified-failure"

pear_check_build_health() {
  local status verdict kind when detail marker rc extra fver key mkey mts now
  status=$(pear_fetch_status 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ]; then
    pear_explain_fetch_failure "status.json" "$rc"
    [ "$rc" = 22 ] && pear_warn "  is 17-publish-status.sh running on the box?"
    return 0
  fi
  [ -n "$status" ] || return 0

  verdict=$(PEAR_JSON="$status" /usr/bin/osascript -l JavaScript - "$PEAR_STALE_DAYS" "$PEAR_RUN_STALE_DAYS" "$PEAR_ARCH" 2>/dev/null <<'PEARJXA'
ObjC.import("Foundation");
function readJsonEnv() {
  return ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("PEAR_JSON")) || "";
}
function run(argv) {
  var d;
  try { d = JSON.parse(readJsonEnv()); }
  catch (e) { return "unparseable\t\t"; }
  if (!d || typeof d !== "object") return "unparseable\t\t";

  var staleDays = parseFloat(argv[0]);
  var runStaleDays = parseFloat(argv[1]);
  var arch = argv.length > 2 ? String(argv[2]) : "arm64";

  var mac = (d.mac && typeof d.mac === "object") ? d.mac : {};
  var macNode = (mac[arch] && typeof mac[arch] === "object") ? mac[arch] : null;
  var fail, ok;
  if (macNode && arch !== "arm64") {
    fail = macNode.last_failure || d.last_failure || {};
    ok   = macNode.last_success || {};
  } else {
    fail = d.last_failure || {};
    ok   = d.last_success || {};
  }
  var runObj = d.last_run || {};
  var hold   = d.hold || {};

  function hasKeys(o) { return o && typeof o === "object" && Object.keys(o).length > 0; }
  function clean(s, fb) { return (s === undefined || s === null || s === "") ? fb : String(s).replace(/[\t\r\n]+/g, " "); }
  function ageDays(ts) {
    if (!ts || typeof ts !== "string") return null;
    var ms = Date.parse(ts);
    if (isNaN(ms)) return null;
    return (Date.now() - ms) / 86400000.0;
  }

  var buildAge = hasKeys(ok) ? ageDays(ok.succeeded_at) : null;
  var buildNote = (buildAge !== null)
    ? ("last build " + clean(ok.succeeded_at, "?") + " (" + Math.round(buildAge) + "d ago)")
    : "no build recorded";

  if (hasKeys(hold)) {
    return ["held", clean(hold.held_at, "?"), clean(hold.reason, "?"), buildNote].join("\t");
  }
  if (hasKeys(fail)) {
    return ["failed", clean(fail.failed_at, "?"), clean(fail.reason, "?"), buildNote, clean(fail.version, "")].join("\t");
  }
  if (hasKeys(runObj)) {
    var ra = ageDays(runObj.ran_at);
    var outcome = clean(runObj.outcome, "?");
    if (ra === null) return ["unknown", "unparseable ran_at", "", buildNote].join("\t");
    if (ra > runStaleDays) return ["dead", clean(runObj.ran_at, "?"), ra.toFixed(1), buildNote].join("\t");
    return ["ok", clean(runObj.ran_at, "?"), outcome, buildNote].join("\t");
  }
  if (hasKeys(ok)) {
    if (buildAge === null) return ["ok-legacy", "", "", buildNote].join("\t");
    if (buildAge > staleDays) return ["stale", clean(ok.succeeded_at, "?"), String(Math.round(buildAge)), buildNote].join("\t");
    return ["ok-legacy", clean(ok.succeeded_at, "?"), String(Math.round(buildAge)), buildNote].join("\t");
  }
  return ["unknown", "", "", buildNote].join("\t");
}
PEARJXA
  ) || return 0

  kind=$(printf '%s' "$verdict" | cut -f1)
  when=$(printf '%s' "$verdict" | cut -f2)
  detail=$(printf '%s' "$verdict" | cut -f3)
  extra=$(printf '%s' "$verdict" | cut -f4)
  fver=$(printf '%s' "$verdict" | cut -f5)

  case "$kind" in
    ok)
      # The pipeline ran recently. That is the health signal; the build age is
      # reported alongside but deliberately does NOT raise an alarm, because
      # "upstream released nothing" is the normal case.
      pear_say "build host healthy - pipeline ran $when (outcome: $detail); $extra"
      rm -f "$PEAR_NOTIFIED"
      ;;
    ok-legacy)
      pear_say "build host healthy (legacy status, no run heartbeat) - $extra"
      rm -f "$PEAR_NOTIFIED"
      ;;
    held)
      pear_warn "BUILD PIPELINE IS HELD (since $when) - no new builds will be published"
      pear_warn "reason: $detail"
      pear_warn "$extra"
      marker=$(cat "$PEAR_NOTIFIED" 2>/dev/null || echo "")
      if [ "$marker" != "held-$when" ]; then
        pear_notify health "Pearmium builds are on hold" \
          "On hold since $when. No security updates until it is released."
        printf '%s' "held-$when" > "$PEAR_NOTIFIED"
      else
        pear_say "already notified about this hold - staying quiet"
      fi
      ;;
    dead)
      # This is the case the old build-age check could not distinguish from a
      # quiet upstream, and it is the one that actually matters: the timer, the
      # service, or the whole container is not running.
      pear_warn "BUILD PIPELINE HAS NOT RUN IN ${detail} DAYS (last run $when) - $extra"
      pear_warn "check: the LXC container is up, and pear-chromium-build.timer is enabled AND active"
      marker=$(cat "$PEAR_NOTIFIED" 2>/dev/null || echo "")
      if [ "$marker" != "dead-$when" ]; then
        pear_notify health "The Pearmium build box may be down" \
          "Its build pipeline has not run in ${detail} days."
        printf '%s' "dead-$when" > "$PEAR_NOTIFIED"
      else
        pear_say "already notified about this - staying quiet"
      fi
      ;;
    failed)
      pear_warn "BUILD FAILED ON THE BOX at $when: ${fver:+$fver: }$detail"
      # Dedupe notifications on version+reason, re-alerting at most daily.
      key="${fver:-?} | $detail"
      marker=$(cat "$PEAR_NOTIFIED" 2>/dev/null || echo "")
      mkey=${marker%$'\t'*}
      mts=${marker##*$'\t'}
      # Old markers are a bare timestamp with no tab; so are the held-/dead-
      # markers. Neither matches a key, so both simply notify once.
      [ "$mkey" = "$marker" ] && mts=0
      case "$mts" in ''|*[!0-9]*) mts=0 ;; esac
      now=$(date +%s)
      if [ "$mkey" != "$key" ] || [ $(( now - mts )) -ge 86400 ]; then
        pear_notify health "Pearmium build ${fver:+of $fver }failed" "On the build box: $detail"
        printf '%s\t%s' "$key" "$now" > "$PEAR_NOTIFIED"
      else
        pear_say "already notified about this failure ($key) in the last 24h - staying quiet"
      fi
      ;;
    stale)
      # LEGACY path only (box predates state/last-run). Ambiguous by construction:
      # cannot tell a dead pipeline from a quiet upstream, so say that plainly
      # rather than asserting builds have stopped.
      pear_warn "NO SUCCESSFUL BUILD IN ${detail} DAYS (last: $when)"
      pear_warn "box has no run heartbeat, so this cannot distinguish a dead pipeline"
      pear_warn "from upstream simply being quiet - re-deploy the box scripts to fix"
      marker=$(cat "$PEAR_NOTIFIED" 2>/dev/null || echo "")
      if [ "$marker" != "stale-$when" ]; then
        pear_notify health "No new Pearmium build in ${detail} days" "Check the build box."
        printf '%s' "stale-$when" > "$PEAR_NOTIFIED"
      fi
      ;;
    *)
      pear_say "build health unknown ($kind) - continuing"
      ;;
  esac
}

pear_check_build_health

# ------------------------------------------------------------ check
pear_say "asking build host for manifest"
PEAR_MANIFEST=$(pear_fetch_manifest)
pear_rc=$?
if [ "$pear_rc" -ne 0 ]; then
  pear_explain_fetch_failure "manifest.json" "$pear_rc"
  case "$pear_rc" in
    35|51|53|54|58|59|60|64|66|77|80|82|83|90|91) pear_contact_failed "TLS verification failed" ;;
    22) pear_contact_failed "the server returned an error" ;;
    *)  pear_contact_failed "unreachable, curl rc=$pear_rc" ;;
  esac
  pear_say "will retry next run"
  exit 0
fi
pear_contact_ok
PEAR_MANIFEST_ENV="$PEAR_MANIFEST"
PEAR_MANIFEST=$(pear_verify_manifest_sig "$PEAR_MANIFEST_ENV") || {
  pear_warn "manifest.sig.json signature verification FAILED - refusing"
  exit 1
}
echo "$PEAR_MANIFEST" | sed 's/^/    /'

PEAR_VERSION=$(pear_json_get "$PEAR_MANIFEST" version __REQ__) || {
  pear_warn "malformed manifest"; exit 1; }
PEAR_TAR_FILE=$(pear_json_get "$PEAR_MANIFEST" filename __REQ__) || {
  pear_warn "malformed manifest (missing filename)"; exit 1; }
PEAR_TAR_SHA=$(pear_json_get "$PEAR_MANIFEST" sha256 __REQ__) || {
  pear_warn "malformed manifest (missing sha256)"; exit 1; }
PEAR_TAR_SIZE=$(pear_json_get "$PEAR_MANIFEST" size_bytes 0)
PEAR_ZIP_FILE=$(pear_json_get "$PEAR_MANIFEST" zip_filename "")
PEAR_ZIP_SHA=$(pear_json_get "$PEAR_MANIFEST" zip_sha256 "")
PEAR_ZIP_SIZE=$(pear_json_get "$PEAR_MANIFEST" zip_size_bytes 0)
# Bundle name comes from the manifest so a rebrand on the build box needs no
# change here. Pre-app_name manifests fall back to the historical name.
PEAR_APP_NAME=$(pear_json_get "$PEAR_MANIFEST" app_name "")
[ -n "$PEAR_APP_NAME" ] || PEAR_APP_NAME="Chromium.app"
PEAR_MANIFEST_ARCH=$(pear_json_get "$PEAR_MANIFEST" arch "")
PEAR_MIN_MACOS=$(pear_json_get "$PEAR_MANIFEST" min_macos "")
PEAR_BUILT_AT=$(pear_json_get "$PEAR_MANIFEST" built_at "")
PEAR_EXPIRES_AT=$(pear_json_get "$PEAR_MANIFEST" expires_at "")
if [ -z "$PEAR_EXPIRES_AT" ]; then
  pear_warn "manifest missing required expires_at field - refusing"
  exit 1
fi
if ! /usr/bin/python3 -c '
import datetime, sys
exp = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
now = datetime.datetime.now(datetime.timezone.utc)
sys.exit(0 if exp >= now else 1)
' "$PEAR_EXPIRES_AT" 2>/dev/null; then
  pear_warn "manifest expired at '$PEAR_EXPIRES_AT' - refusing stale manifest"
  exit 1
fi

# Validate manifest fields before any field enters a filesystem path.
pear_valid() {
  case "$1" in *$'\n'*|'') return 1 ;; esac
  printf '%s' "$1" | /usr/bin/grep -Eq "$2"
}
pear_valid "$PEAR_VERSION"  '^[0-9]+(\.[0-9]+){1,3}$' \
  || { pear_warn "manifest version is not a version: '$PEAR_VERSION' - refusing"
       PEAR_VERSION="update"   # so the failure notice reads "Pearmium update was not installed"
       exit 1; }
pear_valid "$PEAR_APP_NAME" '^(Pearmium|Chromium)\.app$' \
  || { pear_warn "manifest app_name '$PEAR_APP_NAME' is not an allowed bundle name - refusing"; exit 1; }
if [ -n "$PEAR_MANIFEST_ARCH" ] && [ "$PEAR_MANIFEST_ARCH" != "$PEAR_ARCH" ]; then
  pear_warn "manifest arch is '$PEAR_MANIFEST_ARCH', expected '$PEAR_ARCH' - refusing"
  exit 1
fi
if [ -n "$PEAR_MIN_MACOS" ]; then
  pear_valid "$PEAR_MIN_MACOS" '^[0-9]+(\.[0-9]+){1,2}$' \
    || { pear_warn "manifest min_macos '$PEAR_MIN_MACOS' has unexpected shape - refusing"; exit 1; }
  PEAR_OS_VER=$(/usr/bin/sw_vers -productVersion 2>/dev/null || echo "")
  if [ -n "$PEAR_OS_VER" ] && ! /usr/bin/python3 -c '
import sys
def ver(s): return tuple(int(x) for x in s.split("."))
sys.exit(0 if ver(sys.argv[1]) >= ver(sys.argv[2]) else 1)
' "$PEAR_OS_VER" "$PEAR_MIN_MACOS" 2>/dev/null; then
    pear_warn "Pearmium $PEAR_VERSION requires macOS $PEAR_MIN_MACOS+ (this Mac is $PEAR_OS_VER) - skipping"
    PEAR_QUIET_FAIL=1
    exit 0
  fi
fi
if [ -z "$PEAR_BUILT_AT" ]; then
  pear_warn "manifest missing required built_at field - refusing"
  exit 1
fi
if ! /usr/bin/python3 -c '
import datetime, sys
cur = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
now = datetime.datetime.now(datetime.timezone.utc)
sys.exit(0 if cur <= now + datetime.timedelta(hours=48) else 1)
' "$PEAR_BUILT_AT" 2>/dev/null; then
  pear_warn "REFUSING manifest with implausible future built_at ($PEAR_BUILT_AT > now+48h)"
  PEAR_QUIET_FAIL=1
  exit 1
fi
PEAR_LAST_BUILT_FILE="$PEAR_LOCAL/last-built-at"
if [ -f "$PEAR_LAST_BUILT_FILE" ] && [ ! -L "$PEAR_LAST_BUILT_FILE" ] && [ "${PEAR_ALLOW_DOWNGRADE:-0}" != "1" ]; then
  PEAR_PREV_BUILT=$(/bin/cat "$PEAR_LAST_BUILT_FILE" 2>/dev/null || true)
  if [ -n "$PEAR_PREV_BUILT" ] && ! /usr/bin/python3 -c '
import datetime, sys
cur = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
prev = datetime.datetime.fromisoformat(sys.argv[2].replace("Z", "+00:00"))
sys.exit(0 if cur >= prev else 1)
' "$PEAR_BUILT_AT" "$PEAR_PREV_BUILT" 2>/dev/null; then
    pear_warn "REFUSING ROLLBACK: manifest built_at ($PEAR_BUILT_AT) is older than previously accepted ($PEAR_PREV_BUILT)"
    PEAR_QUIET_FAIL=1
    exit 1
  fi
fi
# Prefer .app.zip (extracted with stock /usr/bin/ditto -xk, zero Homebrew deps)
# whenever the manifest advertises it; fall back to .tar.zst only for legacy
# manifests or pre-signing artifacts when zstd is installed.
if [ -n "$PEAR_ZIP_FILE" ] || [ -n "$PEAR_ZIP_SHA" ]; then
  pear_valid "$PEAR_ZIP_FILE" '^[A-Za-z0-9][A-Za-z0-9._+-]*\.app\.zip$' \
    || { pear_warn "manifest zip_filename is not a plain archive name: '$PEAR_ZIP_FILE' - refusing"; exit 1; }
  pear_valid "$PEAR_ZIP_SHA" '^[0-9a-f]{64}$' \
    || { pear_warn "manifest zip_sha256 is not a sha256: '$PEAR_ZIP_SHA' - refusing"; exit 1; }
  PEAR_USE_ZIP=1
  PEAR_FILE="$PEAR_ZIP_FILE"
  PEAR_WANT_SHA="$PEAR_ZIP_SHA"
  PEAR_WANT_SIZE="$PEAR_ZIP_SIZE"
else
  pear_valid "$PEAR_TAR_FILE" '^[A-Za-z0-9][A-Za-z0-9._+-]*\.tar\.zst$' \
    || { pear_warn "manifest filename is not a plain artifact name: '$PEAR_TAR_FILE' - refusing"; exit 1; }
  pear_valid "$PEAR_TAR_SHA" '^[0-9a-f]{64}$' \
    || { pear_warn "manifest sha256 is not a sha256: '$PEAR_TAR_SHA' - refusing"; exit 1; }
  command -v zstd >/dev/null 2>&1 \
    || { pear_warn "manifest offers only .tar.zst and zstd is not installed - refusing"; exit 1; }
  PEAR_USE_ZIP=0
  PEAR_FILE="$PEAR_TAR_FILE"
  PEAR_WANT_SHA="$PEAR_TAR_SHA"
  PEAR_WANT_SIZE="$PEAR_TAR_SIZE"
fi
case "$PEAR_WANT_SIZE" in ''|*[!0-9]*) PEAR_WANT_SIZE=0 ;; esac

PEAR_INSTALLED_APP="$PEAR_INSTALL_DIR/$PEAR_APP_NAME"
PEAR_HAVE="none"
if [ -L "$PEAR_INSTALLED_APP" ]; then
  pear_warn "refusing to operate on symlink at $PEAR_INSTALLED_APP"
  exit 1
elif [ -d "$PEAR_INSTALLED_APP" ]; then
  PEAR_HAVE=$(/usr/bin/defaults read "$PEAR_INSTALLED_APP/Contents/Info" \
    CFBundleShortVersionString 2>/dev/null || echo "unknown")
  if ! pear_valid "$PEAR_HAVE" '^[0-9]+(\.[0-9]+){1,3}$'; then
    if [ "${PEAR_FORCE:-0}" != "1" ] && [ "${PEAR_ALLOW_DOWNGRADE:-0}" != "1" ]; then
      pear_warn "cannot verify installed version ('$PEAR_HAVE') - refusing to bypass downgrade check (set PEAR_FORCE=1 to override)"
      exit 1
    fi
  fi
fi
pear_say "installed=$PEAR_HAVE available=$PEAR_VERSION"

# The marker may only ever name what THIS manifest offers.
if [ -e "$PEAR_READY" ] && [ "$(cat "$PEAR_READY" 2>/dev/null)" != "$PEAR_VERSION" ]; then
  pear_ready_clear "it named $(head -c 40 "$PEAR_READY" 2>/dev/null | tr -cd '0-9.'), the manifest offers $PEAR_VERSION"
fi

if [ "$PEAR_HAVE" = "$PEAR_VERSION" ] && [ "${PEAR_FORCE:-0}" != "1" ]; then
  pear_say "already current - nothing to do"
  pear_ready_clear "already installed"
  exit 0
fi
if [ "$PEAR_HAVE" = "$PEAR_VERSION" ]; then
  pear_say "PEAR_FORCE=1 - reinstalling $PEAR_VERSION over itself"
fi

# Refuse downgrades (numeric dotted version compare).
pear_version_lt() {
  local IFS=. a_list b_list i len_a len_b av bv
  case "$1$2" in ''|*[!0-9.]*) return 1 ;; esac
  case "$1" in .*|*.) return 1 ;; esac
  case "$2" in .*|*.) return 1 ;; esac
  read -r -a a_list <<< "$1"
  read -r -a b_list <<< "$2"
  len_a=${#a_list[@]}
  len_b=${#b_list[@]}
  i=0
  while [ "$i" -lt "$len_a" ] && [ "$i" -lt "$len_b" ]; do
    av=$((10#${a_list[$i]}))
    bv=$((10#${b_list[$i]}))
    [ "$av" -lt "$bv" ] && return 0
    [ "$av" -gt "$bv" ] && return 1
    i=$((i + 1))
  done
  [ "$len_a" -lt "$len_b" ]
}

if pear_version_lt "$PEAR_VERSION" "$PEAR_HAVE"; then
  if [ "${PEAR_ALLOW_DOWNGRADE:-0}" = "1" ]; then
    pear_warn "DOWNGRADE $PEAR_HAVE -> $PEAR_VERSION allowed via PEAR_ALLOW_DOWNGRADE=1"
  else
    pear_warn "REFUSING DOWNGRADE: installed $PEAR_HAVE is NEWER than offered $PEAR_VERSION"
    pear_warn "the build box may be behind, or the manifest is not what we expect"
    pear_warn "set PEAR_ALLOW_DOWNGRADE=1 to override deliberately"
    pear_notify error "Refused a Pearmium downgrade" \
      "Installed $PEAR_HAVE is newer than the offered $PEAR_VERSION. See the updater log."
    PEAR_QUIET_FAIL=1
    exit 1
  fi
fi

# Prune stale staged artifacts while keeping the current version by exact filename.
for pear_old in "$PEAR_STAGE"/*.tar.zst "$PEAR_STAGE"/*.tar.zst.part "$PEAR_STAGE"/*.app.zip "$PEAR_STAGE"/*.app.zip.part; do
  [ -e "$pear_old" ] || continue
  case "$(basename "$pear_old")" in
    "$PEAR_FILE"|"$PEAR_FILE.part") continue ;;
  esac
  pear_say "pruning stale staged artifact $(basename "$pear_old") ($(du -h "$pear_old" | cut -f1))"
  rm -f "$pear_old"
done

PEAR_NEED_DL=1
if [ -f "$PEAR_STAGE/$PEAR_FILE" ]; then
  if [ "$(shasum -a 256 "$PEAR_STAGE/$PEAR_FILE" | awk '{print $1}')" = "$PEAR_WANT_SHA" ]; then
    pear_say "reusing already-staged $PEAR_FILE (sha256 matches manifest - no re-download)"
    PEAR_NEED_DL=0
  else
    pear_say "staged artifact does not match the manifest - discarding and re-downloading"
    rm -f "$PEAR_STAGE/$PEAR_FILE"
  fi
fi

# Download into .part for resume support; promote only after sha256 passes.
PEAR_PART="$PEAR_STAGE/$PEAR_FILE.part"
if [ "$PEAR_NEED_DL" = "1" ]; then
  # Nothing verified is staged while bytes are still arriving.
  pear_ready_clear "downloading again"
  if [ -s "$PEAR_PART" ]; then
    pear_say "resuming $PEAR_FILE ($(du -h "$PEAR_PART" | cut -f1) already fetched)"
  else
    pear_say "downloading $PEAR_FILE"
  fi
  if ! pear_fetch_artifact "$PEAR_FILE" "$PEAR_PART"; then
    # Deliberately KEEP the partial. On a ~48 KB/s VPN link this is the difference
    # between converging over a few runs and never finishing at all.
    pear_warn "download interrupted - keeping partial, next run resumes"
    PEAR_TRANSIENT=1
    exit 1
  fi
  PEAR_PART_SHA=$(shasum -a 256 "$PEAR_PART" 2>/dev/null | awk '{print $1}')
  if [ "$PEAR_PART_SHA" != "$PEAR_WANT_SHA" ]; then
    # Distinguish "still incomplete" (keep, resume) from "complete but wrong"
    # (discard, it is corrupt and resuming would append to garbage forever).
    PEAR_PART_SZ=$(stat -f %z "$PEAR_PART" 2>/dev/null || echo 0)
    if [ "${PEAR_WANT_SIZE:-0}" -gt 0 ] && [ "$PEAR_PART_SZ" -lt "$PEAR_WANT_SIZE" ]; then
      pear_warn "download incomplete ($PEAR_PART_SZ/$PEAR_WANT_SIZE bytes) - next run resumes"
      PEAR_TRANSIENT=1
      exit 1
    fi
    pear_warn "downloaded artifact is complete but SHA256 does not match - discarding"
    pear_warn "want=$PEAR_WANT_SHA got=$PEAR_PART_SHA"
    rm -f "$PEAR_PART"
    exit 1
  fi
  mv "$PEAR_PART" "$PEAR_STAGE/$PEAR_FILE"
fi

PEAR_GOT_SHA=$(shasum -a 256 "$PEAR_STAGE/$PEAR_FILE" | awk '{print $1}')
if [ "$PEAR_GOT_SHA" != "$PEAR_WANT_SHA" ]; then
  pear_warn "SHA256 MISMATCH - refusing. want=$PEAR_WANT_SHA got=$PEAR_GOT_SHA"
  rm -f "$PEAR_STAGE/$PEAR_FILE"
  exit 1
fi
pear_say "sha256 verified"

# ------------------------------------------------------------ extract
# Extract untrusted archives into a fresh isolated directory and verify the
# bundle signature before promoting it into $PEAR_STAGE/$PEAR_APP_NAME.
PEAR_EXTRACT_DIR=$(mktemp -d "$PEAR_STAGE/extract.XXXXXX")
if [ "$PEAR_USE_ZIP" = "1" ]; then
  if ! /usr/bin/python3 - "$PEAR_STAGE/$PEAR_FILE" <<'PYZIP'
import posixpath, stat, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    for info in zf.infolist():
        name = info.filename
        if name.startswith("/") or name.startswith("\\") or ".." in name.replace("\\", "/").split("/"):
            raise SystemExit(f"unsafe zip path: {name}")
        if stat.S_ISLNK((info.external_attr >> 16) & 0o170000):
            target = zf.read(info).decode("utf-8", errors="surrogateescape")
            if target.startswith("/") or target.startswith("\\"):
                raise SystemExit(f"unsafe absolute zip symlink: {name} -> {target}")
            resolved = posixpath.normpath(posixpath.join(posixpath.dirname(name), target))
            if resolved == ".." or resolved.startswith("../"):
                raise SystemExit(f"unsafe escaping zip symlink: {name} -> {target}")
PYZIP
  then
    rm -rf "$PEAR_EXTRACT_DIR" "$PEAR_STAGE/$PEAR_FILE"
    pear_warn "archive failed entry validation"; exit 1
  fi
  if ! /usr/bin/ditto -xk "$PEAR_STAGE/$PEAR_FILE" "$PEAR_EXTRACT_DIR"; then
    rm -rf "$PEAR_EXTRACT_DIR" "$PEAR_STAGE/$PEAR_FILE"
    pear_warn "extraction failed"; exit 1
  fi
else
  if ! /usr/bin/env zstd -dc "$PEAR_STAGE/$PEAR_FILE" | /usr/bin/python3 - <<'PYTAR'
import posixpath, sys, tarfile
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tf:
    for m in tf:
        name = m.name
        if name.startswith("/") or name.startswith("\\") or ".." in name.replace("\\", "/").split("/"):
            raise SystemExit(f"unsafe tar path: {name}")
        if m.issym() or m.islnk():
            target = m.linkname
            if target.startswith("/") or target.startswith("\\"):
                raise SystemExit(f"unsafe absolute tar link: {name} -> {target}")
            base = "" if m.islnk() else posixpath.dirname(name)
            resolved = posixpath.normpath(posixpath.join(base, target))
            if resolved == ".." or resolved.startswith("../"):
                raise SystemExit(f"unsafe escaping tar link: {name} -> {target}")
PYTAR
  then
    rm -rf "$PEAR_EXTRACT_DIR" "$PEAR_STAGE/$PEAR_FILE"
    pear_warn "archive failed entry validation"; exit 1
  fi
  if ! /usr/bin/env zstd -dc "$PEAR_STAGE/$PEAR_FILE" | tar --no-same-owner --no-same-permissions -C "$PEAR_EXTRACT_DIR" -xf -; then
    rm -rf "$PEAR_EXTRACT_DIR" "$PEAR_STAGE/$PEAR_FILE"
    pear_warn "extraction failed"; exit 1
  fi
fi
if [ -L "$PEAR_EXTRACT_DIR/$PEAR_APP_NAME" ] || [ ! -d "$PEAR_EXTRACT_DIR/$PEAR_APP_NAME" ]; then
  rm -rf "$PEAR_EXTRACT_DIR"
  pear_warn "no valid app directory in archive"; exit 1
fi

# Fail closed: require build-box signing and pinned designated requirement.
PEAR_IS_SIGNED=$(pear_json_get "$PEAR_MANIFEST" signed 0) || PEAR_IS_SIGNED=0
if [ "$PEAR_IS_SIGNED" != "1" ]; then
  rm -rf "$PEAR_EXTRACT_DIR"
  pear_warn "manifest does not advertise a build-box signature (signed=$PEAR_IS_SIGNED) - refusing unsigned fallback"
  exit 1
fi
pear_say "artifact is signed on the build box - verifying pinned signature"

if [ ! -f "$PEAR_CSREQ" ]; then
  rm -rf "$PEAR_EXTRACT_DIR"
  pear_warn "no designated-requirement blob at $PEAR_CSREQ"
  pear_warn "cannot verify provenance - refusing (re-run 09-setup-autoupdate.sh)"
  exit 1
fi
pear_req=$(/usr/bin/csreq -r "$PEAR_CSREQ" -t 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//' || echo "")
pear_want_req="designated => identifier \"$PEAR_EXPECT_ID\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
pear_want_req_alt="identifier \"$PEAR_EXPECT_ID\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
if [ "$pear_req" != "$pear_want_req" ] && [ "$pear_req" != "$pear_want_req_alt" ]; then
  rm -rf "$PEAR_EXTRACT_DIR"
  pear_warn "designated-requirement blob at $PEAR_CSREQ does not exactly match pinned requirement - refusing"
  exit 1
fi

# 1. Is the signature structurally sound, all the way down? This is the check
#    rcodesign cannot do on Linux, so it is the authoritative one.
if ! /usr/bin/codesign --verify --deep --strict "$PEAR_EXTRACT_DIR/$PEAR_APP_NAME" 2>&1 \
      | sed 's/^/    /'; then
  rm -rf "$PEAR_EXTRACT_DIR"
  pear_warn "codesign --verify --deep --strict FAILED - refusing to install"
  exit 1
fi
pear_say "signature is valid and complete"

# 2. Was it signed by OUR certificate? Verify using an inline pinned
#    requirement string to eliminate any csreq-file TOCTOU window.
if ! /usr/bin/codesign --verify -R "=$pear_want_req_alt" "$PEAR_EXTRACT_DIR/$PEAR_APP_NAME" 2>&1 \
      | sed 's/^/    /'; then
  rm -rf "$PEAR_EXTRACT_DIR"
  pear_warn "bundle does not satisfy the pinned designated requirement"
  pear_warn "it was NOT signed by our certificate - refusing to install"
  exit 1
fi
rm -rf "$PEAR_STAGE/$PEAR_APP_NAME" "$PEAR_STAGE/entitlements"
mv "$PEAR_EXTRACT_DIR/$PEAR_APP_NAME" "$PEAR_STAGE/$PEAR_APP_NAME"
rm -rf "$PEAR_EXTRACT_DIR"
pear_say "satisfies the pinned designated requirement (org.chromium.Chromium + our leaf)"

# Verify every Renderer/GPU helper carries allow-jit.
PEAR_JIT_MISSING=""
PEAR_JIT_OK=0
while IFS= read -r -d '' pear_helper; do
  [ -n "$pear_helper" ] || continue
  case "$(basename "$pear_helper")" in
    *Renderer*|*GPU*) ;;
    *) continue ;;
  esac
  pear_exec_path="$pear_helper/Contents/MacOS/$(basename "${pear_helper%.app}")"
  [ -f "$pear_exec_path" ] || pear_exec_path="$pear_helper"
  if /usr/bin/codesign -d --entitlements - --xml "$pear_exec_path" 2>/dev/null \
       | grep -q 'com.apple.security.cs.allow-jit'; then
    PEAR_JIT_OK=$((PEAR_JIT_OK + 1))
  else
    PEAR_JIT_MISSING="$PEAR_JIT_MISSING$(basename "$pear_helper"); "
  fi
done < <(find "$PEAR_STAGE/$PEAR_APP_NAME/Contents/Frameworks" -maxdepth 5 -name '*.app' -print0 2>/dev/null)
if [ -n "$PEAR_JIT_MISSING" ]; then
  pear_warn "these renderer/GPU helpers are signed WITHOUT allow-jit: $PEAR_JIT_MISSING"
  pear_warn "the build box signed an incomplete entitlement set - refusing to install"
  pear_warn "fix 15-sign-bundle.sh's helper classification and rebuild"
  exit 1
fi
if [ "$PEAR_JIT_OK" -le 0 ]; then
  pear_warn "no renderer/GPU helpers found under Frameworks - refusing to install"
  exit 1
fi
pear_say "all $PEAR_JIT_OK renderer/GPU helpers carry allow-jit"

# Verify no forbidden Hardened Runtime weakenings are present on app or helpers.
PEAR_BAD_ENT=""
while IFS= read -r -d '' pear_check_app; do
  [ -d "$pear_check_app" ] || continue
  pear_check_xml=$(/usr/bin/codesign -d --entitlements - --xml "$pear_check_app" 2>/dev/null || true)
  for pear_forbid in \
      com.apple.security.get-task-allow \
      com.apple.security.cs.allow-dyld-environment-variables \
      com.apple.security.cs.allow-unsigned-executable-memory \
      com.apple.security.cs.disable-executable-page-protection; do
    if printf '%s' "$pear_check_xml" | grep -qF "$pear_forbid"; then
      PEAR_BAD_ENT="$PEAR_BAD_ENT$(basename "$pear_check_app"):$pear_forbid; "
    fi
  done
done < <(printf '%s\0' "$PEAR_STAGE/$PEAR_APP_NAME"; /usr/bin/find "$PEAR_STAGE/$PEAR_APP_NAME/Contents/Frameworks" -maxdepth 5 -name '*.app' -print0 2>/dev/null)
if [ -n "$PEAR_BAD_ENT" ]; then
  pear_warn "bundle contains forbidden Hardened Runtime entitlements: $PEAR_BAD_ENT"
  pear_warn "refusing to install"
  exit 1
fi
PEAR_NO_RUNTIME=""
while IFS= read -r -d '' pear_rt_app; do
  [ -d "$pear_rt_app" ] || continue
  if ! /usr/bin/codesign -dv "$pear_rt_app" 2>&1 | grep -q 'flags=.*runtime'; then
    PEAR_NO_RUNTIME="$PEAR_NO_RUNTIME$(basename "$pear_rt_app"); "
  fi
done < <(printf '%s\0' "$PEAR_STAGE/$PEAR_APP_NAME"; /usr/bin/find "$PEAR_STAGE/$PEAR_APP_NAME/Contents/Frameworks" -maxdepth 5 -name '*.app' -print0 2>/dev/null)
if [ -z "$PEAR_NO_RUNTIME" ]; then
  pear_say "Hardened Runtime is active on $PEAR_APP_NAME and helpers"
else
  pear_warn "Hardened Runtime flag missing on: $PEAR_NO_RUNTIME - refusing to install"
  exit 1
fi

# Verify CrProductDirName (editing Info.plist after signing would invalidate signature).
PEAR_GOT_PROFILE=$(/usr/bin/defaults read \
  "$PEAR_STAGE/$PEAR_APP_NAME/Contents/Info" CrProductDirName 2>/dev/null || echo "")
if [ "$PEAR_GOT_PROFILE" != "$PEAR_PROFILE_DIR" ]; then
  pear_warn "CrProductDirName is '$PEAR_GOT_PROFILE', expected '$PEAR_PROFILE_DIR'"
  pear_warn "installing would relocate the profile and orphan history/logins - refusing"
  exit 1
fi
pear_say "profile dir pinned correctly on the build box: $PEAR_GOT_PROFILE"

# ------------------------------------------------------- install
PEAR_EXEC="${PEAR_APP_NAME%.app}"
PEAR_EXEC_PATH="$PEAR_INSTALLED_APP/Contents/MacOS/$PEAR_EXEC"
PEAR_EXEC_RE=$(printf '%s' "$PEAR_EXEC_PATH" | /usr/bin/sed 's/[][\.^$*+?(){}|]/\\&/g')
if pgrep -f "^${PEAR_EXEC_RE}( |$)" > /dev/null 2>&1; then
  pear_say "$PEAR_EXEC is running - deferring swap until it exits (next run will retry)"
  pear_ready_set "$PEAR_VERSION"
  PEAR_DEFER_MARK="$PEAR_LOCAL/last-notified-deferred"
  PEAR_REMIND_SECS="${PEAR_REMIND_SECS:-86400}"
  case "$PEAR_REMIND_SECS" in ''|*[!0-9]*) PEAR_REMIND_SECS=86400 ;; esac
  if [ "${PEAR_QUIET_DEFER:-0}" = "1" ]; then
    pear_say "verified and ready - the caller handles the restart"
  else
    pear_marker=$(cat "$PEAR_DEFER_MARK" 2>/dev/null || echo)
    pear_mver=${pear_marker%%$'\t'*}
    case "$pear_marker" in *$'\t'*) pear_mts=${pear_marker#*$'\t'} ;; *) pear_mts=0 ;; esac
    case "$pear_mts" in ''|*[!0-9]*) pear_mts=0 ;; esac
    pear_now=$(date +%s)
    if [ "$pear_mver" != "$PEAR_VERSION" ] || [ $(( pear_now - pear_mts )) -ge "$PEAR_REMIND_SECS" ]; then
      pear_notify update-ready "Pearmium $PEAR_VERSION is ready" \
        "Click to restart Pearmium and install it. Your windows and tabs will reopen." \
        "$PEAR_VERSION is downloaded and verified. Quit $PEAR_EXEC to finish updating."
      pear_defer_tmp=$(/usr/bin/mktemp "$PEAR_LOCAL/last-notified-deferred.XXXXXX") \
        && printf '%s\t%s' "$PEAR_VERSION" "$pear_now" > "$pear_defer_tmp" \
        && mv -f "$pear_defer_tmp" "$PEAR_DEFER_MARK" || rm -f "${pear_defer_tmp:-}"
    else
      pear_say "reminded about $PEAR_VERSION $(( (pear_now - pear_mts) / 60 )) min ago - next reminder after $(( PEAR_REMIND_SECS / 3600 ))h"
    fi
  fi
  exit "${PEAR_DEFER_EXIT:-0}"
fi
rm -f "$PEAR_LOCAL/last-notified-deferred"
# Clear stage/update-ready only after the launch smoke test passes.

pear_say "installing $PEAR_VERSION"
if [ -d "$PEAR_INSTALLED_APP" ]; then
  rm -rf "$PEAR_INSTALLED_APP.pear-old"
  mv "$PEAR_INSTALLED_APP" "$PEAR_INSTALLED_APP.pear-old" || { pear_warn "cannot move old app"; exit 1; }
fi
if ! mv "$PEAR_STAGE/$PEAR_APP_NAME" "$PEAR_INSTALLED_APP"; then
  pear_warn "install failed - rolling back"
  [ -d "$PEAR_INSTALLED_APP.pear-old" ] && mv "$PEAR_INSTALLED_APP.pear-old" "$PEAR_INSTALLED_APP"
  exit 1
fi

# Strip quarantine/provenance xattrs so Gatekeeper does not block launch after swap.
xattr -cr "$PEAR_INSTALLED_APP" 2>/dev/null

# MAC-11: re-verify the installed bundle immediately before launching it using the inline pinned requirement.
if ! /usr/bin/codesign --verify --deep --strict -R "=$pear_want_req_alt" "$PEAR_INSTALLED_APP" 2>&1 \
      | sed 's/^/    /'; then
  pear_warn "PRE-LAUNCH SIGNATURE CHECK FAILED on $PEAR_INSTALLED_APP - refusing to launch"
  if [ -d "$PEAR_INSTALLED_APP.pear-old" ]; then
    rm -rf "$PEAR_INSTALLED_APP"
    mv "$PEAR_INSTALLED_APP.pear-old" "$PEAR_INSTALLED_APP"
    pear_warn "ROLLED BACK to the previous build"
    pear_notify rollback "Pearmium update failed" \
      "$PEAR_VERSION failed signature verification before launch and was rolled back."
  else
    pear_notify rollback "Pearmium $PEAR_VERSION blocked" \
      "It failed signature verification before launch. See the updater log."
  fi
  PEAR_QUIET_FAIL=1
  rm -f "$PEAR_STAGE/$PEAR_FILE"
  exit 1
fi

# Verify the new binary actually starts before clearing rollback/update-ready.
PEAR_SMOKE=$("$PEAR_INSTALLED_APP/Contents/MacOS/$PEAR_EXEC" --version 2>&1)
if [ -n "$PEAR_SMOKE" ] && printf '%s' "$PEAR_SMOKE" | grep -qF "$PEAR_VERSION"; then
  pear_say "smoke test OK: $PEAR_SMOKE"
  if [ -n "$PEAR_BUILT_AT" ] && [ ! -L "$PEAR_LAST_BUILT_FILE" ]; then
    pear_tmp_ts=$(mktemp "$PEAR_LOCAL/last-built-at.XXXXXX") && chmod 600 "$pear_tmp_ts" && printf '%s\n' "$PEAR_BUILT_AT" > "$pear_tmp_ts" && mv -f "$pear_tmp_ts" "$PEAR_LAST_BUILT_FILE"
  fi
  /usr/bin/touch "$PEAR_INSTALLED_APP" 2>/dev/null || true
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$PEAR_INSTALLED_APP" >/dev/null 2>&1 || true
  pear_ready_clear "installed successfully"
  rm -rf "$PEAR_INSTALLED_APP.pear-old"
  rm -f "$PEAR_STAGE/$PEAR_FILE"
  pear_say "updated to $PEAR_VERSION"
  pear_notify installed "Pearmium updated to $PEAR_VERSION" \
    "Installed and verified (was $PEAR_HAVE)."
else
  # Empty output is the AMFI signature: SIGKILL prints nothing at all.
  pear_warn "SMOKE TEST FAILED - the new build does not launch. output: ${PEAR_SMOKE:-<none, which is what an AMFI SIGKILL looks like>}"
  if [ -d "$PEAR_INSTALLED_APP.pear-old" ]; then
    rm -rf "$PEAR_INSTALLED_APP"
    mv "$PEAR_INSTALLED_APP.pear-old" "$PEAR_INSTALLED_APP"
    pear_warn "ROLLED BACK to the previous build"
    # Clear the update-ready marker so the browser does not loop on a broken
    # build on every restart; the next scheduled check will re-evaluate.
    pear_ready_clear "smoke test failed for $PEAR_VERSION"
    pear_notify rollback "Pearmium update failed" \
      "$PEAR_VERSION could not launch. Open System Settings > Privacy & Security and allow it, then try again."
  else
    pear_warn "NO ROLLBACK AVAILABLE - there was no previous install to restore"
    pear_notify rollback "Pearmium $PEAR_VERSION does not start" \
      "It failed its launch test and there was no previous build to restore. See the updater log."
  fi
  PEAR_QUIET_FAIL=1
  rm -f "$PEAR_STAGE/$PEAR_FILE"
  exit 1
fi

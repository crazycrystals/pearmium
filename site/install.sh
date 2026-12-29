#!/bin/sh
# Standalone Pearmium installer for stock macOS (no git, Homebrew, zstd, or Xcode CLT).
# Usage:
#   curl -fsSL https://pearmium.blobfox.org/install.sh | sh
#
# Environment overrides (optional):
#   PEAR_BASEURL      Update/download origin (default: https://pearmium.blobfox.org)
#   PEAR_ARCH         Force "arm64" or "x64" (default: auto-detect native CPU)
#   PEAR_INSTALL_DIR  Destination directory (default: /Applications)
#   PEAR_NO_UPDATER=1 Install Pearmium.app only; skip LaunchAgent setup
set -eu

PEAR_BASEURL="${PEAR_BASEURL:-https://pearmium.blobfox.org}"
PEAR_BASEURL="${PEAR_BASEURL%/}"
PEAR_INSTALL_DIR="${PEAR_INSTALL_DIR:-/Applications}"
PEAR_LOCAL="${PEAR_LOCAL:-$HOME/Library/Application Support/PearChromium}"
PEAR_AGENT_DIR="$HOME/Library/LaunchAgents"
PEAR_PLIST="$PEAR_AGENT_DIR/com.pear.chromium.updater.plist"
PEAR_PROFILE_DIR="${PEAR_PROFILE_DIR:-Chromium}"

PEAR_EXPECT_ID='org.chromium.Chromium'
PEAR_EXPECT_LEAF='26f714531624b1b35f859bfc19188c2ece6608c8'
PEAR_CSREQ_EXPR='identifier "org.chromium.Chromium" and certificate leaf = H"26f714531624b1b35f859bfc19188c2ece6608c8"'
PEAR_MAC_SIGNER_PUBKEY='MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAy1AIzCfkxBlyD8C+Zls8pGC92fR2+q8TKvuSLRcew8h3EuiTbk3h1Tm73y0fJoHaD4/eCfhwbFkgKspDfUgBhvZlNIIg5oHgJfaoIc+6SPpTVWGEdO4g0sKJ0CmK0NvdFWnW4u8IbJrpqJzRK8AD/C8zRjBLP26XktxQGvWvILNygtg/VylCub9mvaUu+2Nf0eXpn9xFDwi1Q4Rsl0Ecd14mNwPF4XtAAJe8l15jNAMAUgsk/qGhgvzSj6rmioqBmK9R9RJSR8kWNXuSCJwlzMqJkDkTFzKgeUsnnT7HTOAeIuo4AJGkiVQu/u1Da/UpCQnbNyejWZ5EuLOUZ9x0vb0ig/8Ob2L+ehaD5f/vKcofsSjVk1JfOpmXEx4ijeKRnjU3rZEJSO6stqGCBl9Xxk1dli3Y0mEaBq0Vm6Gkk61vM/dDEjP/WAfzYO2PynIi5xD2t4MF63QljSA0QPCDFTBb4aXV6uQ+r7N1w3HZMmLiDicKz56BRrOlAHOE+lfdAgMBAAE='

if [ -t 1 ]; then
  say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
  warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
  die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
else
  say()  { printf '==> %s\n' "$*"; }
  warn() { printf '[!] %s\n' "$*"; }
  die()  { printf '[x] %s\n' "$*" >&2; exit 1; }
fi

[ "$(uname -s)" = "Darwin" ] || die "this installer is for macOS only (got $(uname -s))"
printf '%s' "$PEAR_BASEURL" | /usr/bin/grep -Eq '^https://[A-Za-z0-9.-]+(:[0-9]+)?$' \
  || die "PEAR_BASEURL must be https://host[:port] (got '$PEAR_BASEURL')"

for pear_tool in \
  /usr/bin/curl \
  /usr/bin/ditto \
  /usr/bin/shasum \
  /usr/bin/codesign \
  /usr/bin/csreq \
  /usr/bin/defaults \
  /usr/bin/osascript \
  /usr/bin/plutil \
  /usr/bin/xattr \
  /usr/libexec/PlistBuddy \
  /bin/launchctl
do
  [ -x "$pear_tool" ] || die "required stock macOS utility missing: $pear_tool"
done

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
  arm64) PEAR_CHANNEL_PREFIX="" ; PEAR_DEF_MIN_MACOS="13.0" ;;
  x64)   PEAR_CHANNEL_PREFIX="/x64" ; PEAR_DEF_MIN_MACOS="12.0" ;;
  *)     die "PEAR_ARCH must be arm64 or x64 (got '$PEAR_ARCH')" ;;
esac

# Numeric dotted version comparison: returns 0 iff $1 < $2.
pear_ver_lt() {
  /usr/bin/osascript -l JavaScript - "$1" "$2" >/dev/null 2>&1 <<'PEARJXA'
function run(argv) {
  function parse(s) {
    var parts = String(s || "").trim().split(".");
    if (!parts.length) return null;
    var out = [];
    for (var i = 0; i < parts.length; i++) {
      if (!/^[0-9]+$/.test(parts[i])) return null;
      out.push(parseInt(parts[i], 10));
    }
    return out;
  }
  var a = parse(argv[0]), b = parse(argv[1]);
  if (!a || !b) $.exit(1);
  var n = Math.min(a.length, b.length);
  for (var i = 0; i < n; i++) {
    if (a[i] < b[i]) $.exit(0);
    if (a[i] > b[i]) $.exit(1);
  }
  $.exit(a.length < b.length ? 0 : 1);
}
PEARJXA
}

pear_json_get() {
  PEAR_JSON="$1" /usr/bin/osascript -l JavaScript - "$2" "${3:-}" 2>/dev/null <<'PEARJXA'
ObjC.import("Foundation");
function run(argv) {
  var raw = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("PEAR_JSON")) || "";
  var obj = JSON.parse(raw);
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) $.exit(1);
  var val = obj[String(argv[0])];
  var fb = argv.length > 1 ? String(argv[1]) : "";
  if (val === undefined || val === null) {
    if (fb === "__REQ__") $.exit(1);
    return fb;
  }
  if (typeof val === "boolean") return val ? "1" : "0";
  return String(val);
}
PEARJXA
}

pear_valid() {
  case "$1" in
    *"$PEAR_NL"*|'') return 1 ;;
  esac
  printf '%s' "$1" | /usr/bin/grep -Eq "$2"
}
PEAR_NL=$(printf '\n_')
PEAR_NL="${PEAR_NL%_}"

say "Pearmium installer ($PEAR_ARCH, source: $PEAR_BASEURL)"

say "[1/6] fetching & verifying signed manifest"
PEAR_ENV_JSON=$(/usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 30 "$PEAR_BASEURL$PEAR_CHANNEL_PREFIX/manifest.sig.json") \
  || die "cannot fetch $PEAR_BASEURL$PEAR_CHANNEL_PREFIX/manifest.sig.json"
PEAR_ENV_SCHEMA=$(pear_json_get "$PEAR_ENV_JSON" schema 0)
[ "$PEAR_ENV_SCHEMA" = "1" ] || die "unsupported manifest envelope schema '$PEAR_ENV_SCHEMA'"
PEAR_ENV_PAYLOAD=$(pear_json_get "$PEAR_ENV_JSON" payload __REQ__) \
  || die "signed manifest envelope missing payload"
PEAR_ENV_SIG=$(pear_json_get "$PEAR_ENV_JSON" sig __REQ__) \
  || die "signed manifest envelope missing sig"
PEAR_ENV_VER=$(pear_json_get "$PEAR_ENV_JSON" version "")

PEAR_SIG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pear-sig.XXXXXX")
trap 'rm -rf "${PEAR_SIG_DIR:-}" "${PEAR_TMP:-}"' EXIT INT TERM
chmod 700 "$PEAR_SIG_DIR"
printf '%s' "$PEAR_ENV_PAYLOAD" | /usr/bin/base64 -D > "$PEAR_SIG_DIR/payload.json" \
  || { rm -rf "$PEAR_SIG_DIR"; die "invalid base64 manifest payload"; }
printf '%s' "$PEAR_ENV_SIG" | /usr/bin/base64 -D > "$PEAR_SIG_DIR/sig.bin" \
  || { rm -rf "$PEAR_SIG_DIR"; die "invalid base64 manifest signature"; }
printf '%s' "$PEAR_MAC_SIGNER_PUBKEY" | /usr/bin/base64 -D > "$PEAR_SIG_DIR/pub.der" \
  || { rm -rf "$PEAR_SIG_DIR"; die "invalid embedded macOS public key"; }
/usr/bin/openssl pkey -pubin -inform DER -in "$PEAR_SIG_DIR/pub.der" -out "$PEAR_SIG_DIR/pub.pem" >/dev/null 2>&1 \
  || { rm -rf "$PEAR_SIG_DIR"; die "cannot parse embedded macOS public key"; }
/usr/bin/openssl dgst -sha256 -verify "$PEAR_SIG_DIR/pub.pem" -signature "$PEAR_SIG_DIR/sig.bin" "$PEAR_SIG_DIR/payload.json" >/dev/null 2>&1 \
  || { rm -rf "$PEAR_SIG_DIR"; die "manifest signature verification FAILED - refusing"; }
PEAR_MANIFEST=$(/bin/cat "$PEAR_SIG_DIR/payload.json")
rm -rf "$PEAR_SIG_DIR"

PEAR_VERSION=$(pear_json_get "$PEAR_MANIFEST" version __REQ__) \
  || die "manifest is missing version"
[ -z "$PEAR_ENV_VER" ] || [ "$PEAR_ENV_VER" = "$PEAR_VERSION" ] \
  || die "manifest envelope version disagrees with signed payload"
PEAR_BUILT_AT=$(pear_json_get "$PEAR_MANIFEST" built_at __REQ__) \
  || die "manifest is missing required built_at field"
PEAR_EXPIRES_AT=$(pear_json_get "$PEAR_MANIFEST" expires_at __REQ__) \
  || die "manifest is missing required expires_at field"
if ! /usr/bin/python3 -c '
import datetime, sys
exp = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
now = datetime.datetime.now(datetime.timezone.utc)
sys.exit(0 if exp >= now else 1)
' "$PEAR_EXPIRES_AT" 2>/dev/null; then
  die "manifest expired at '$PEAR_EXPIRES_AT' - refusing stale manifest"
fi
PEAR_UPDATER_SH_SHA=$(pear_json_get "$PEAR_MANIFEST" updater_sh_sha256 "")
PEAR_UPDATER_PLIST_SHA=$(pear_json_get "$PEAR_MANIFEST" updater_plist_sha256 "")
pear_valid "$PEAR_UPDATER_SH_SHA" '^[0-9a-f]{64}$' \
  || die "signed manifest missing valid updater_sh_sha256"
pear_valid "$PEAR_UPDATER_PLIST_SHA" '^[0-9a-f]{64}$' \
  || die "signed manifest missing valid updater_plist_sha256"
PEAR_ZIP=$(pear_json_get "$PEAR_MANIFEST" zip_filename "")
PEAR_WANT_SHA=$(pear_json_get "$PEAR_MANIFEST" zip_sha256 "")
PEAR_APP_NAME=$(pear_json_get "$PEAR_MANIFEST" app_name "")
[ -n "$PEAR_APP_NAME" ] || PEAR_APP_NAME="Pearmium.app"
PEAR_MANIFEST_ARCH=$(pear_json_get "$PEAR_MANIFEST" arch "")
PEAR_IS_SIGNED=$(pear_json_get "$PEAR_MANIFEST" signed 0)
PEAR_MIN_MACOS=$(pear_json_get "$PEAR_MANIFEST" min_macos "$PEAR_DEF_MIN_MACOS")

[ -n "$PEAR_ZIP" ] && [ -n "$PEAR_WANT_SHA" ] \
  || die "channel does not publish a .app.zip archive yet (zip_filename missing from manifest)"

pear_valid "$PEAR_VERSION" '^[0-9]+(\.[0-9]+){1,3}$' \
  || die "manifest version is invalid: '$PEAR_VERSION'"
pear_valid "$PEAR_ZIP" '^[A-Za-z0-9][A-Za-z0-9._+-]*\.app\.zip$' \
  || die "manifest zip_filename is invalid: '$PEAR_ZIP'"
pear_valid "$PEAR_WANT_SHA" '^[0-9a-f]{64}$' \
  || die "manifest zip_sha256 is invalid: '$PEAR_WANT_SHA'"
pear_valid "$PEAR_APP_NAME" '^(Pearmium|Chromium)\.app$' \
  || die "manifest app_name is not allowed: '$PEAR_APP_NAME'"

if [ -n "$PEAR_MANIFEST_ARCH" ] && [ "$PEAR_MANIFEST_ARCH" != "$PEAR_ARCH" ]; then
  die "manifest arch is '$PEAR_MANIFEST_ARCH', expected '$PEAR_ARCH'"
fi
[ "$PEAR_IS_SIGNED" = "1" ] \
  || die "manifest indicates an unsigned artifact - refusing"

PEAR_OS_VER=$(/usr/bin/sw_vers -productVersion 2>/dev/null || echo "")
if [ -n "$PEAR_OS_VER" ] && pear_ver_lt "$PEAR_OS_VER" "$PEAR_MIN_MACOS"; then
  die "macOS $PEAR_MIN_MACOS or newer is required for $PEAR_ARCH builds (detected $PEAR_OS_VER)"
fi

mkdir -p "$PEAR_INSTALL_DIR" 2>/dev/null || true
[ -d "$PEAR_INSTALL_DIR" ] && [ -w "$PEAR_INSTALL_DIR" ] \
  || die "cannot write to $PEAR_INSTALL_DIR (check permissions)"

PEAR_INSTALLED_APP="$PEAR_INSTALL_DIR/$PEAR_APP_NAME"
PEAR_EXEC="${PEAR_APP_NAME%.app}"
if [ -L "$PEAR_INSTALLED_APP" ]; then
  die "refusing to overwrite symlink at $PEAR_INSTALLED_APP"
elif [ -d "$PEAR_INSTALLED_APP" ]; then
  PEAR_HAVE=$(/usr/bin/defaults read "$PEAR_INSTALLED_APP/Contents/Info" \
    CFBundleShortVersionString 2>/dev/null || echo "unknown")
  case "$PEAR_HAVE" in
    *[!0-9.]*|''|.*|*.)
      if [ "${PEAR_FORCE:-0}" != "1" ] && [ "${PEAR_ALLOW_DOWNGRADE:-0}" != "1" ]; then
        die "cannot verify installed version ($PEAR_HAVE); refusing install (set PEAR_FORCE=1 to override)"
      fi
      ;;
  esac
  if pear_ver_lt "$PEAR_VERSION" "$PEAR_HAVE"; then
    die "refusing downgrade: installed $PEAR_HAVE is newer than offered $PEAR_VERSION"
  fi
  say "    installed=$PEAR_HAVE -> available=$PEAR_VERSION"
else
  say "    available=$PEAR_VERSION"
fi

if /usr/bin/pgrep -x "$PEAR_EXEC" >/dev/null 2>&1; then
  die "$PEAR_EXEC is currently running; quit it and re-run this installer"
fi

PEAR_TMP=$(mktemp -d "${TMPDIR:-/tmp}/pearmium-install.XXXXXX")
trap 'rm -rf "${PEAR_TMP:-}" "${PEAR_SIG_DIR:-}"' EXIT INT TERM

say "[2/6] downloading $PEAR_ZIP"
PEAR_CURL_UI="-sS"
if [ -t 2 ]; then
  PEAR_CURL_UI="--progress-bar"
fi
/usr/bin/curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 "$PEAR_CURL_UI" --max-time 1800 --retry 2 --retry-delay 3 \
  -o "$PEAR_TMP/$PEAR_ZIP" "$PEAR_BASEURL$PEAR_CHANNEL_PREFIX/$PEAR_ZIP" \
  || die "download failed"

PEAR_GOT_SHA=$(/usr/bin/shasum -a 256 "$PEAR_TMP/$PEAR_ZIP" | /usr/bin/awk '{print $1}')
[ "$PEAR_GOT_SHA" = "$PEAR_WANT_SHA" ] \
  || die "SHA256 mismatch (want=$PEAR_WANT_SHA got=$PEAR_GOT_SHA)"
say "    sha256 verified"

say "[3/6] extracting and verifying code signature"
mkdir -p "$PEAR_TMP/unpack"
/usr/bin/python3 - "$PEAR_TMP/$PEAR_ZIP" <<'PYZIP' || die "archive failed entry validation"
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
/usr/bin/ditto -xk "$PEAR_TMP/$PEAR_ZIP" "$PEAR_TMP/unpack" \
  || die "extraction with ditto failed"
PEAR_STAGE_APP="$PEAR_TMP/unpack/$PEAR_APP_NAME"
[ ! -L "$PEAR_STAGE_APP" ] && [ -d "$PEAR_STAGE_APP" ] || die "archive did not contain regular directory $PEAR_APP_NAME"

mkdir -p "$PEAR_LOCAL" "$PEAR_LOCAL/stage"
chmod 700 "$PEAR_LOCAL"
PEAR_CSREQ="$PEAR_LOCAL/pearmium-designated.csreq"
/usr/bin/csreq -r="$PEAR_CSREQ_EXPR" -b "$PEAR_CSREQ.tmp" \
  || die "failed to compile designated requirement"
pear_req=$(/usr/bin/csreq -r "$PEAR_CSREQ.tmp" -t 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//') \
  || die "failed to inspect compiled designated requirement"
pear_want_req="designated => identifier \"$PEAR_EXPECT_ID\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
pear_want_req_alt="identifier \"$PEAR_EXPECT_ID\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
if [ "$pear_req" != "$pear_want_req" ] && [ "$pear_req" != "$pear_want_req_alt" ]; then
  die "csreq mismatch: $pear_req"
fi
mv -f "$PEAR_CSREQ.tmp" "$PEAR_CSREQ"
chmod 600 "$PEAR_CSREQ"

/usr/bin/codesign --verify --deep --strict "$PEAR_STAGE_APP" >/dev/null \
  || die "codesign --verify --deep --strict failed"
/usr/bin/codesign --verify -R "$PEAR_CSREQ" "$PEAR_STAGE_APP" >/dev/null \
  || die "bundle does not satisfy pinned designated requirement"

PEAR_JIT_MISSING=""
PEAR_JIT_OK=0
while IFS= read -r pear_helper; do
  [ -n "$pear_helper" ] || continue
  case "$(basename "$pear_helper")" in
    *Renderer*|*GPU*) ;;
    *) continue ;;
  esac
  pear_helper_base=$(basename "$pear_helper")
  pear_exec_path="$pear_helper/Contents/MacOS/${pear_helper_base%.app}"
  [ -f "$pear_exec_path" ] || pear_exec_path="$pear_helper"
  if /usr/bin/codesign -d --entitlements - --xml "$pear_exec_path" 2>/dev/null \
       | /usr/bin/grep -q 'com.apple.security.cs.allow-jit'; then
    PEAR_JIT_OK=$((PEAR_JIT_OK + 1))
  else
    PEAR_JIT_MISSING="${PEAR_JIT_MISSING}${pear_helper_base}; "
  fi
done <<PEARHELPERS
$(/usr/bin/find "$PEAR_STAGE_APP/Contents/Frameworks" -maxdepth 5 -name '*.app' 2>/dev/null)
PEARHELPERS
[ -z "$PEAR_JIT_MISSING" ] \
  || die "renderer/GPU helpers missing allow-jit entitlement: $PEAR_JIT_MISSING"
[ "$PEAR_JIT_OK" -gt 0 ] \
  || die "no renderer/GPU helpers found under Frameworks"

PEAR_BAD_ENT=""
while IFS= read -r pear_check_app; do
  [ -n "$pear_check_app" ] && [ -d "$pear_check_app" ] || continue
  pear_check_xml=$(/usr/bin/codesign -d --entitlements - --xml "$pear_check_app" 2>/dev/null || true)
  for pear_forbid in \
      com.apple.security.get-task-allow \
      com.apple.security.cs.allow-dyld-environment-variables \
      com.apple.security.cs.allow-unsigned-executable-memory \
      com.apple.security.cs.disable-executable-page-protection; do
    if printf '%s' "$pear_check_xml" | /usr/bin/grep -qF "$pear_forbid"; then
      PEAR_BAD_ENT="$PEAR_BAD_ENT$(basename "$pear_check_app"):$pear_forbid; "
    fi
  done
done <<PEARENTS
$PEAR_STAGE_APP
$(/usr/bin/find "$PEAR_STAGE_APP/Contents/Frameworks" -maxdepth 5 -name '*.app' 2>/dev/null)
PEARENTS
[ -z "$PEAR_BAD_ENT" ] || die "bundle contains forbidden entitlements: $PEAR_BAD_ENT"
while IFS= read -r pear_rt_app; do
  [ -n "$pear_rt_app" ] && [ -d "$pear_rt_app" ] || continue
  /usr/bin/codesign -dv "$pear_rt_app" 2>&1 | /usr/bin/grep -q 'flags=.*runtime' \
    || die "Hardened Runtime flag is not set on $(basename "$pear_rt_app")"
done <<PEARRT
$PEAR_STAGE_APP
$(/usr/bin/find "$PEAR_STAGE_APP/Contents/Frameworks" -maxdepth 5 -name '*.app' 2>/dev/null)
PEARRT

PEAR_GOT_PROFILE=$(/usr/bin/defaults read "$PEAR_STAGE_APP/Contents/Info" CrProductDirName 2>/dev/null || echo "")
[ "$PEAR_GOT_PROFILE" = "$PEAR_PROFILE_DIR" ] \
  || die "CrProductDirName is '$PEAR_GOT_PROFILE', expected '$PEAR_PROFILE_DIR'"
say "    signature, designated requirement, $PEAR_JIT_OK JIT helpers, Hardened Runtime, and profile pin verified"

say "[4/6] installing into $PEAR_INSTALLED_APP"
if [ -d "$PEAR_INSTALLED_APP" ]; then
  rm -rf "$PEAR_INSTALLED_APP.pear-old"
  mv "$PEAR_INSTALLED_APP" "$PEAR_INSTALLED_APP.pear-old" \
    || die "could not move existing $PEAR_INSTALLED_APP aside"
fi
if ! mv "$PEAR_STAGE_APP" "$PEAR_INSTALLED_APP"; then
  [ -d "$PEAR_INSTALLED_APP.pear-old" ] && mv "$PEAR_INSTALLED_APP.pear-old" "$PEAR_INSTALLED_APP"
  die "failed to install $PEAR_INSTALLED_APP"
fi

/usr/bin/xattr -cr "$PEAR_INSTALLED_APP" 2>/dev/null || true
if ! /usr/bin/codesign --verify --deep --strict -R "=$pear_want_req_alt" "$PEAR_INSTALLED_APP" >/dev/null 2>&1; then
  warn "post-move signature verification failed - rolling back"
  rm -rf "$PEAR_INSTALLED_APP"
  [ -d "$PEAR_INSTALLED_APP.pear-old" ] && mv "$PEAR_INSTALLED_APP.pear-old" "$PEAR_INSTALLED_APP"
  die "post-move signature verification failed for $PEAR_VERSION"
fi

PEAR_SMOKE=$("$PEAR_INSTALLED_APP/Contents/MacOS/$PEAR_EXEC" --version 2>&1 || true)
if [ -z "$PEAR_SMOKE" ] || ! printf '%s' "$PEAR_SMOKE" | /usr/bin/grep -qF "$PEAR_VERSION"; then
  warn "smoke test failed (${PEAR_SMOKE:-no output}) - rolling back"
  rm -rf "$PEAR_INSTALLED_APP"
  [ -d "$PEAR_INSTALLED_APP.pear-old" ] && mv "$PEAR_INSTALLED_APP.pear-old" "$PEAR_INSTALLED_APP"
  die "smoke test failed for $PEAR_VERSION"
fi
rm -rf "$PEAR_INSTALLED_APP.pear-old"
say "    smoke test OK: $PEAR_SMOKE"

if [ "${PEAR_NO_UPDATER:-0}" = "1" ]; then
  say "[5/6] auto-updater skipped (PEAR_NO_UPDATER=1)"
  say "[6/6] done"
  echo
  say "PEARMIUM $PEAR_VERSION INSTALLED: $PEAR_INSTALLED_APP"
  exit 0
fi

say "[5/6] installing standalone auto-updater"
/usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 30 "$PEAR_BASEURL/updater/pear-updater.sh" \
  -o "$PEAR_TMP/pear-updater.sh" || die "failed to fetch pear-updater.sh"
/usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 30 "$PEAR_BASEURL/updater/com.pear.chromium.updater.plist" \
  -o "$PEAR_TMP/com.pear.chromium.updater.plist" || die "failed to fetch updater LaunchAgent plist"

/usr/bin/head -n1 "$PEAR_TMP/pear-updater.sh" | /usr/bin/grep -q '^#!' \
  || die "fetched pear-updater.sh is invalid"
/usr/bin/plutil -lint "$PEAR_TMP/com.pear.chromium.updater.plist" >/dev/null \
  || die "fetched LaunchAgent plist template is invalid"
PEAR_GOT_UPDATER_SH=$(/usr/bin/shasum -a 256 "$PEAR_TMP/pear-updater.sh" | /usr/bin/awk '{print $1}')
[ "$PEAR_GOT_UPDATER_SH" = "$PEAR_UPDATER_SH_SHA" ] \
  || die "pear-updater.sh sha256 mismatch (got $PEAR_GOT_UPDATER_SH, want $PEAR_UPDATER_SH_SHA)"
PEAR_GOT_UPDATER_PLIST=$(/usr/bin/shasum -a 256 "$PEAR_TMP/com.pear.chromium.updater.plist" | /usr/bin/awk '{print $1}')
[ "$PEAR_GOT_UPDATER_PLIST" = "$PEAR_UPDATER_PLIST_SHA" ] \
  || die "com.pear.chromium.updater.plist sha256 mismatch (got $PEAR_GOT_UPDATER_PLIST, want $PEAR_UPDATER_PLIST_SHA)"

pear_atomic_install() {
  _pear_ai_src="$1"
  _pear_ai_dst="$2"
  _pear_ai_mode="$3"
  [ ! -L "$_pear_ai_dst" ] || rm -f "$_pear_ai_dst"
  _pear_ai_tmp=$(/usr/bin/mktemp "$(dirname "$_pear_ai_dst")/.pear-tmp.XXXXXX") || die "mktemp failed for $_pear_ai_dst"
  cp -f "$_pear_ai_src" "$_pear_ai_tmp" && chmod "$_pear_ai_mode" "$_pear_ai_tmp" && mv -f "$_pear_ai_tmp" "$_pear_ai_dst" \
    || { rm -f "$_pear_ai_tmp"; die "failed to install $_pear_ai_dst"; }
}
pear_atomic_install "$PEAR_TMP/pear-updater.sh" "$PEAR_LOCAL/pear-updater.sh" 700

PEAR_IDENTITY=""
if [ -f "$PEAR_LOCAL/updater.conf" ] && [ ! -L "$PEAR_LOCAL/updater.conf" ]; then
  PEAR_IDENTITY=$(/usr/bin/sed -n 's/^PEAR_IDENTITY="\(.*\)"$/\1/p' "$PEAR_LOCAL/updater.conf" | tail -1)
  case "$PEAR_IDENTITY" in
    *'"'*|*'`'*|*'$'*|*'\\'*|*$PEAR_NL*) PEAR_IDENTITY="" ;;
  esac
fi
cat > "$PEAR_TMP/updater.conf.new" <<PEARCONF
# Configuration for pear-updater.sh
PEAR_BASEURL="$PEAR_BASEURL"
PEAR_IDENTITY="$PEAR_IDENTITY"
PEARCONF
pear_atomic_install "$PEAR_TMP/updater.conf.new" "$PEAR_LOCAL/updater.conf" 600

printf '%s\n' "$PEAR_BUILT_AT" > "$PEAR_TMP/last-built-at.new"
pear_atomic_install "$PEAR_TMP/last-built-at.new" "$PEAR_LOCAL/last-built-at" 600

PEAR_LAUNCHER="$PEAR_LOCAL/Pearmium Updater"
cat > "$PEAR_TMP/Pearmium Updater.new" <<'PEARLAUNCH'
#!/bin/bash
# Pearmium Updater - run hourly by ~/Library/LaunchAgents/com.pear.chromium.updater.plist
exec /bin/bash "$(dirname "$0")/pear-updater.sh"
PEARLAUNCH
pear_atomic_install "$PEAR_TMP/Pearmium Updater.new" "$PEAR_LAUNCHER" 700

PEAR_HELPER="$PEAR_LOCAL/Pearmium Updater.app"
PEAR_HELPER_EXE="$PEAR_HELPER/Contents/MacOS/Pearmium Updater"
PEAR_HELPER_ID="com.pear.pearmium.updater"
PEAR_HELPER_REQ="identifier \"$PEAR_HELPER_ID\" and certificate leaf = H\"$PEAR_EXPECT_LEAF\""
if [ -x "$PEAR_HELPER_EXE" ] \
   && /usr/bin/codesign --verify --deep --strict "$PEAR_HELPER" >/dev/null 2>&1 \
   && /usr/bin/codesign --verify -R "=$PEAR_HELPER_REQ" "$PEAR_HELPER" >/dev/null 2>&1; then
  PEAR_PROGRAM="$PEAR_HELPER_EXE"
else
  PEAR_PROGRAM="$PEAR_LAUNCHER"
fi

say "[6/6] registering hourly LaunchAgent"
mkdir -p "$PEAR_AGENT_DIR"
case "$PEAR_PROGRAM$PEAR_LOCAL" in
  *'|'*|*'&'*|*'<'*|*'>'*|*'"'*|*"'"*|*'\'*|*'$'*|*$PEAR_NL*)
    die "install path contains unsafe characters for LaunchAgent plist: $PEAR_LOCAL" ;;
esac
/usr/bin/sed \
  -e "s|PEAR_PROGRAM_PATH|$PEAR_PROGRAM|g" \
  -e "s|PEAR_LOG_PATH|$PEAR_LOCAL/launchd.log|g" \
  "$PEAR_TMP/com.pear.chromium.updater.plist" > "$PEAR_TMP/launchagent.plist"
if [ "$PEAR_PROGRAM" = "$PEAR_HELPER_EXE" ]; then
  /usr/libexec/PlistBuddy -c "Add :AssociatedBundleIdentifiers array" \
    -c "Add :AssociatedBundleIdentifiers:0 string $PEAR_HELPER_ID" "$PEAR_TMP/launchagent.plist" >/dev/null 2>&1 || true
fi
/usr/bin/plutil -lint "$PEAR_TMP/launchagent.plist" >/dev/null || die "generated LaunchAgent plist invalid"
pear_atomic_install "$PEAR_TMP/launchagent.plist" "$PEAR_PLIST" 644
/bin/launchctl bootout "gui/$(/usr/bin/id -u)" "$PEAR_PLIST" >/dev/null 2>&1 \
  || /bin/launchctl unload "$PEAR_PLIST" >/dev/null 2>&1 || true
/bin/launchctl bootstrap "gui/$(/usr/bin/id -u)" "$PEAR_PLIST" >/dev/null 2>&1 \
  || /bin/launchctl load "$PEAR_PLIST" \
  || warn "launchctl bootstrap failed (expected in headless SSH/sandbox)"

echo
say "PEARMIUM $PEAR_VERSION INSTALLED"
echo "  app     : $PEAR_INSTALLED_APP"
echo "  updater : $PEAR_LOCAL/pear-updater.sh"
echo "  agent   : $PEAR_PLIST"
echo "  log     : $PEAR_LOCAL/updater.log"

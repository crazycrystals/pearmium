#!/usr/bin/env bash
# Unattended rebuild pipeline driven by systemd timer.
# Tracks Trivalent's latest Chromium tag and rebuilds macOS (arm64, x64) + Windows (x64, arm64).
set -uo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_SRC="$PEAR_ROOT/chromium/src-trivalent"
PEAR_LOGS="$PEAR_ROOT/logs"
PEAR_STATE="$PEAR_ROOT/state"
PEAR_LOG="$PEAR_LOGS/autobuild-$(date +%Y%m%d-%H%M%S).log"
PEAR_TRIVALENT_URL="${PEAR_TRIVALENT_URL:-https://github.com/secureblue/Trivalent.git}"
PEAR_TRIVALENT_GIT="$PEAR_ROOT/trivalent"
PEAR_JOBS="${PEAR_JOBS:-$(pear_default_jobs)}"

mkdir -p "$PEAR_LOGS" "$PEAR_STATE"
exec > >(tee -a "$PEAR_LOG") 2>&1

echo "############ pear autobuild $(date -Is) ############"

pear_fail() {
  PEAR_OUTCOME="failed"
  echo "AUTOBUILD FAILED: $*"
  local pear_streak=1 pear_pv pear_ps
  if [ -f "$PEAR_STATE/last-failure" ]; then
    pear_pv=$(sed -n 's/^version=//p' "$PEAR_STATE/last-failure")
    pear_ps=$(sed -n 's/^streak=//p' "$PEAR_STATE/last-failure")
    case "$pear_ps" in ''|*[!0-9]*) pear_ps=0 ;; esac
    if [ -n "${PEAR_NEW_VERSION:-}" ] && [ "$pear_pv" = "$PEAR_NEW_VERSION" ]; then
      pear_streak=$((pear_ps + 1))
    fi
  fi
  {
    echo "failed_at=$(date -Is)"
    echo "reason=$(printf '%s' "$*" | tr '\r\n' '  ')"
    echo "version=${PEAR_NEW_VERSION:-unknown}"
    echo "streak=$pear_streak"
    echo "log=$PEAR_LOG"
  } > "$PEAR_STATE/last-failure"
  bash "$PEAR_ROOT/17-publish-status.sh" >/dev/null 2>&1 || true
  exit 1
}

# Record every completed run (including no-ops) so clients can distinguish a dead timer from an idle upstream.
PEAR_OUTCOME="unknown"
pear_heartbeat() {
  pear_rc=$?
  {
    echo "ran_at=$(date -Is)"
    echo "outcome=$PEAR_OUTCOME"
    echo "exit=$pear_rc"
    echo "log=$PEAR_LOG"
  } > "$PEAR_STATE/last-run"
  bash "$PEAR_ROOT/17-publish-status.sh" >/dev/null 2>&1 || true
  return "$pear_rc"
}
trap pear_heartbeat EXIT

# Atomic flock guard against overlapping fetch/patch/build/package runs.
exec 9>"$PEAR_STATE/build.lock"
if ! flock -n 9; then
  echo "another Pearmium build holds $PEAR_STATE/build.lock - exiting without changes"
  PEAR_OUTCOME="skipped-build-in-progress"
  exit 0
fi

# Refuse to overlap an active manual/scheduled build (moving $PEAR_SRC breaks running ninja).
if pgrep -f '[0]6-build.sh' >/dev/null 2>&1 || pgrep -f '[n]inja -C' >/dev/null 2>&1; then
  echo "a build is already in progress:"
  pgrep -af '[0]6-build.sh|[n]inja -C' | sed 's/^/    /'
  echo "refusing to move the source tree out from under it - exiting without changes"
  PEAR_OUTCOME="skipped-build-in-progress"
  exit 0
fi

# Honour manual hold marker without marking the run failed.
if [ -f "$PEAR_STATE/HOLD" ] && [ "${PEAR_IGNORE_HOLD:-0}" != "1" ]; then
  echo "=== BUILD IS ON HOLD - not building ==="
  sed 's/^/    /' "$PEAR_STATE/HOLD"
  echo "  (PEAR_IGNORE_HOLD=1 to override, or remove $PEAR_STATE/HOLD to release)"
  PEAR_OUTCOME="held"
  exit 0
fi

# Pin both Chromium version and patch checkout to Trivalent's newest release tag (<ver>-<buildid>).
echo "=== checking Trivalent's newest release tag ==="
PEAR_TAGS=""
for _pear_try in 1 2 3; do
  if PEAR_TAGS=$(git ls-remote --tags --refs "$PEAR_TRIVALENT_URL" | awk '{print $2}' | sed 's|refs/tags/||') \
     && [ -n "$PEAR_TAGS" ]; then
    break
  fi
  PEAR_TAGS=""
  if [ "$_pear_try" -lt 3 ]; then
    echo "  Trivalent tag check failed (attempt $_pear_try/3); retrying in 10s..."
    sleep 10
  fi
done
[ -n "$PEAR_TAGS" ] || pear_fail "could not list Trivalent tags"

# Sort semantically (-V) on version then buildid; strip arch suffix before deduping.
PEAR_TAG=$(printf '%s\n' "$PEAR_TAGS" \
  | sed -E 's/-(aarch64|x86_64)$//' \
  | grep -E '^[0-9]+(\.[0-9]+){3}-[0-9]+$' \
  | LC_ALL=C sort -t- -k1,1V -k2,2n -u \
  | tail -1)
[ -n "$PEAR_TAG" ] || pear_fail "no tag matched <version>-<buildid> (did their scheme change?)"
PEAR_NEW_VERSION="${PEAR_TAG%-*}"

# Clear a recovered pre-version tag-listing failure so status doesn't stay stuck on "unknown".
if [ -f "$PEAR_STATE/last-failure" ] \
   && [ "$(sed -n 's/^version=//p' "$PEAR_STATE/last-failure")" = "unknown" ]; then
  echo "clearing recovered pre-version failure from state/last-failure"
  rm -f "$PEAR_STATE/last-failure"
fi

# Resolve canonical tag back to an actual git ref (unsuffixed, -x86_64, or -aarch64).
PEAR_GIT_TAG="$PEAR_TAG"
if ! printf '%s\n' "$PEAR_TAGS" | grep -qxF "$PEAR_TAG"; then
  for _pear_suffix in x86_64 aarch64; do
    if printf '%s\n' "$PEAR_TAGS" | grep -qxF "$PEAR_TAG-$_pear_suffix"; then
      PEAR_GIT_TAG="$PEAR_TAG-$_pear_suffix"
      break
    fi
  done
fi
echo "trivalent newest tag   : $PEAR_TAG"
echo "  -> chromium version  : $PEAR_NEW_VERSION"

# Additional macOS target CPUs (e.g. macOS 12 x64) built from the same patched
# tree after arm64 is published. Same isolation contract as Windows: failures
# record to state/mac-<cpu>-last-failure and never block arm64.
pear_build_mac_one() {
  local pear_cpu="$1"
  local pear_prefix="$PEAR_STATE/mac-$pear_cpu"
  local pear_retry_hours="${PEAR_MAC_EXTRA_RETRY_HOURS:-20}"
  local pear_stamp pear_problems pear_at pear_age pear_streak=1 pear_pv pear_ps

  if [ "$(cat "$pear_prefix-built-version" 2>/dev/null)" = "$PEAR_NEW_VERSION" ] && [ "${PEAR_FORCE:-0}" != "1" ]; then
    echo "macOS $pear_cpu $PEAR_NEW_VERSION is already published - nothing to do"
    return 0
  fi

  pear_stamp="$PEAR_SRC/.pear-patches-applied"
  pear_problems=$(sed -n 's/^problematic="\(.*\)"$/\1/p' "$pear_stamp" 2>/dev/null | head -1)
  if [ "$pear_problems" != "0" ]; then
    echo "macOS $pear_cpu skipped: tree is not cleanly patched (problematic='${pear_problems:-no stamp}')"
    return 1
  fi

  if [ -f "$pear_prefix-last-failure" ] && [ "${PEAR_FORCE:-0}" != "1" ] \
     && [ "$(sed -n 's/^version=//p' "$pear_prefix-last-failure")" = "$PEAR_NEW_VERSION" ]; then
    pear_at=$(sed -n 's/^failed_at=//p' "$pear_prefix-last-failure")
    pear_age=$(( $(date +%s) - $(date -d "$pear_at" +%s 2>/dev/null || echo 0) ))
    if [ "$pear_age" -lt $((pear_retry_hours * 3600)) ]; then
      echo "macOS $pear_cpu $PEAR_NEW_VERSION failed $((pear_age / 60)) min ago; next attempt after ${pear_retry_hours} h (PEAR_FORCE=1 retries now)"
      return 0
    fi
  fi

  echo "############ pear macOS $pear_cpu build $(date -Is) ############"
  local pear_fail_reason=""
  if ! PEAR_SRC="$PEAR_SRC" PEAR_MAC_CPU="$pear_cpu" bash "$PEAR_ROOT/05-configure.sh"; then
    pear_fail_reason="gn gen failed ($pear_cpu)"
  elif ! PEAR_SRC="$PEAR_SRC" PEAR_MAC_CPU="$pear_cpu" PEAR_JOBS="$PEAR_JOBS" bash "$PEAR_ROOT/06-build.sh"; then
    pear_fail_reason="ninja build failed ($pear_cpu)"
  elif ! PEAR_SRC="$PEAR_SRC" PEAR_MAC_CPU="$pear_cpu" bash "$PEAR_ROOT/07-package.sh"; then
    pear_fail_reason="packaging failed ($pear_cpu)"
  fi

  if [ -n "$pear_fail_reason" ]; then
    echo "MACOS BUILD FAILED ($pear_cpu): $pear_fail_reason"
    if [ -f "$pear_prefix-last-failure" ]; then
      pear_pv=$(sed -n 's/^version=//p' "$pear_prefix-last-failure")
      pear_ps=$(sed -n 's/^streak=//p' "$pear_prefix-last-failure")
      case "$pear_ps" in ''|*[!0-9]*) pear_ps=0 ;; esac
      [ "$pear_pv" = "$PEAR_NEW_VERSION" ] && pear_streak=$((pear_ps + 1))
    fi
    {
      echo "failed_at=$(date -Is)"
      echo "reason=$pear_fail_reason"
      echo "version=${PEAR_NEW_VERSION:-unknown}"
      echo "streak=$pear_streak"
      echo "log=$PEAR_LOG"
    } > "$pear_prefix-last-failure"
    bash "$PEAR_ROOT/17-publish-status.sh" >/dev/null 2>&1 || true
    return 1
  fi

  echo "$PEAR_NEW_VERSION" > "$pear_prefix-built-version"
  rm -f "$pear_prefix-last-failure"
  {
    echo "succeeded_at=$(date -Is)"
    echo "version=$PEAR_NEW_VERSION"
    echo "log=$PEAR_LOG"
  } > "$pear_prefix-last-success"
  bash "$PEAR_ROOT/17-publish-status.sh" >/dev/null 2>&1 || true
  echo "############ MACOS $pear_cpu BUILD COMPLETE: $PEAR_NEW_VERSION ############"
  return 0
}

pear_build_mac_extra() {
  [ -n "${PEAR_MAC_EXTRA_CPUS-x64}" ] || return 0
  local pear_cpu
  for pear_cpu in ${PEAR_MAC_EXTRA_CPUS-x64}; do
    pear_build_mac_one "$pear_cpu" \
      || echo "  macOS $pear_cpu build failed - recorded in state/mac-$pear_cpu-last-failure; arm64 is unaffected"
  done
}

# Windows builds run from the same patched tree; failures do not block macOS.
pear_build_windows() {
  [ -n "${PEAR_WIN_CPUS-x64 arm64}" ] || return 0
  local pear_cpu
  for pear_cpu in ${PEAR_WIN_CPUS-x64 arm64}; do
    PEAR_SRC="$PEAR_SRC" PEAR_JOBS="$PEAR_JOBS" PEAR_WIN_CPU="$pear_cpu" \
      bash "$PEAR_ROOT/23-build-win.sh" \
      || echo "  Windows $pear_cpu build failed - recorded in state/win-$pear_cpu-last-failure; mac is unaffected"
  done
}

PEAR_CUR_VERSION="none"
[ -f "$PEAR_STATE/built-version" ] && PEAR_CUR_VERSION=$(cat "$PEAR_STATE/built-version")
echo "last built version     : $PEAR_CUR_VERSION"

if [ "$PEAR_NEW_VERSION" = "$PEAR_CUR_VERSION" ] && [ "${PEAR_FORCE:-0}" != "1" ]; then
  echo "already up to date - nothing to do (PEAR_FORCE=1 to rebuild anyway)"
  PEAR_OUTCOME="up-to-date"
  # The tree built for mac arm64 is still in place; mac x64 and Windows catch up from it.
  export PEAR_SRC
  pear_build_mac_extra
  pear_build_windows
  exit 0
fi

echo "=== new version detected: $PEAR_CUR_VERSION -> $PEAR_NEW_VERSION ==="

# Exponential backoff (2h..24h) on repeated failures for the same version; PEAR_FORCE=1 overrides.
if [ -f "$PEAR_STATE/last-failure" ] && [ "${PEAR_FORCE:-0}" != "1" ]; then
  pear_fv=$(sed -n 's/^version=//p' "$PEAR_STATE/last-failure")
  pear_fs=$(sed -n 's/^streak=//p' "$PEAR_STATE/last-failure")
  pear_fa=$(sed -n 's/^failed_at=//p' "$PEAR_STATE/last-failure")
  case "$pear_fs" in ''|*[!0-9]*) pear_fs=0 ;; esac
  [ "$pear_fs" -gt 6 ] && pear_fs=6     # 1<<5 already exceeds the 24h cap
  if [ "$pear_fv" = "$PEAR_NEW_VERSION" ] && [ "$pear_fs" -ge 2 ]; then
    pear_wait=$(( 3600 * (1 << (pear_fs - 1)) ))
    [ "$pear_wait" -gt 86400 ] && pear_wait=86400
    # An unparseable timestamp must never block a security build: fail OPEN.
    pear_then=$(date -d "$pear_fa" +%s 2>/dev/null || echo 0)
    pear_age=$(( $(date +%s) - pear_then ))
    if [ "$pear_age" -lt "$pear_wait" ]; then
      echo "=== backing off: $PEAR_NEW_VERSION has failed $pear_fs times in a row ==="
      echo "  last failure $(( pear_age / 60 )) min ago; next attempt after $(( pear_wait / 3600 )) h"
      echo "  (PEAR_FORCE=1 retries now; a new upstream version resets the streak)"
      PEAR_OUTCOME="backoff"
      exit 0
    fi
  fi
fi

# Prefer upstream tarball when published, else fall back to git tag clone.
PEAR_WANT_TAR="$PEAR_ROOT/tarball/chromium-$PEAR_NEW_VERSION.tar.xz"
PEAR_WANT_URL="https://commondatastorage.googleapis.com/chromium-browser-official/chromium-$PEAR_NEW_VERSION.tar.xz"
PEAR_SOURCE_MODE=tarball
if [ -s "$PEAR_WANT_TAR" ]; then
  echo "tarball already cached locally: $PEAR_WANT_TAR"
else
  echo "=== checking upstream tarball is published ==="
  PEAR_TAR_CODE=$(curl -s --proto '=https' --proto-redir '=https' --tlsv1.2 -o /dev/null -w '%{http_code}' --max-time 60 -r 0-0 "$PEAR_WANT_URL" || echo "000")
  echo "  HTTP $PEAR_TAR_CODE for chromium-$PEAR_NEW_VERSION.tar.xz"
  case "$PEAR_TAR_CODE" in
    200|206)
      echo "  published - proceeding"
      ;;
    000)
      pear_fail "could not reach the tarball host at all (network/DNS) for $PEAR_NEW_VERSION"
      ;;
    *)
      echo "  tarball unavailable (HTTP $PEAR_TAR_CODE) - falling back to git"
      PEAR_SOURCE_MODE=git
      ;;
  esac
fi

echo "=== checking out Trivalent @ $PEAR_TAG (git ref: $PEAR_GIT_TAG) ==="
if [ -d "$PEAR_TRIVALENT_GIT/.git" ]; then
  git -C "$PEAR_TRIVALENT_GIT" fetch --depth 1 origin "refs/tags/$PEAR_GIT_TAG:refs/tags/$PEAR_GIT_TAG" \
    || pear_fail "could not fetch Trivalent tag $PEAR_GIT_TAG"
else
  git clone --depth 1 --branch "$PEAR_GIT_TAG" "$PEAR_TRIVALENT_URL" "$PEAR_TRIVALENT_GIT" \
    || pear_fail "Trivalent clone failed"
fi
git -C "$PEAR_TRIVALENT_GIT" checkout -f "refs/tags/$PEAR_GIT_TAG" >/dev/null 2>&1 \
  || pear_fail "could not check out Trivalent tag $PEAR_GIT_TAG"
echo "  commit  : $(git -C "$PEAR_TRIVALENT_GIT" rev-parse --short HEAD)"
echo "  patches : $(find "$PEAR_TRIVALENT_GIT/patches" -name '*.patch' 2>/dev/null | wc -l)"

# Dry-reconcile upstream patches before moving the previous good tree aside.
echo "=== reconciling the patch set (dry) ==="
PEAR_RECON=$(PEAR_SRC="$PEAR_SRC" PEAR_TRIVALENT="$PEAR_TRIVALENT_GIT" \
  bash -c 'cd "$1" && PEAR_HAVE=$(bash 04-apply-patches.sh --list) &&
           PEAR_KNOWN=$(grep -v "^#" patches/trivalent-known-patches.txt | grep -v "^[[:space:]]*$") &&
           diff <(printf "%s\n" "$PEAR_KNOWN" | LC_ALL=C sort) <(printf "%s\n" "$PEAR_HAVE" | LC_ALL=C sort)' _ "$PEAR_ROOT" 2>&1) \
  || {
    echo "  upstream patch set differs from patches/trivalent-known-patches.txt:"
    printf '%s\n' "$PEAR_RECON" | grep -E '^[<>]' | sed 's/^/    /'
    pear_fail "Trivalent added/removed patches at $PEAR_TAG - classify them in 04-apply-patches.sh, regenerate patches/trivalent-known-patches.txt, and re-deploy"
  }
echo "  patch set matches the manifest"

echo "=== refreshing Widevine CDM ==="
bash "$PEAR_ROOT/02-fetch-widevine.sh" || pear_fail "widevine CDM extraction failed"

# Only rotate a tree that produced a published artifact (.pear-built-ok) into .prev.
echo "=== moving old source aside ==="
PEAR_PREV="$PEAR_SRC.prev"
if [ -d "$PEAR_SRC" ]; then
  if [ -f "$PEAR_SRC/.pear-built-ok" ]; then
    echo "  $(basename "$PEAR_SRC") built $(cat "$PEAR_SRC/.pear-built-ok") - keeping it as $(basename "$PEAR_PREV")"
    rm -rf "$PEAR_PREV"
    mv "$PEAR_SRC" "$PEAR_PREV" || pear_fail "could not move old src"
  else
    echo "  $(basename "$PEAR_SRC") never produced an artifact - discarding it"
    echo "  $(basename "$PEAR_PREV") is left untouched"
    rm -rf "$PEAR_SRC" || pear_fail "could not remove the unbuilt src"
  fi
fi

export PEAR_SRC

echo "=== fetching $PEAR_NEW_VERSION into $(basename "$PEAR_SRC") (mode: $PEAR_SOURCE_MODE) ==="
PEAR_VERSION="$PEAR_NEW_VERSION" PEAR_SOURCE_MODE="$PEAR_SOURCE_MODE" \
  bash "$PEAR_ROOT/01-fetch-source.sh" || pear_fail "fetch failed"

PEAR_GOT=$(sed -n 's/^\([A-Z]*\)=\(.*\)$/\2/p' "$PEAR_SRC/chrome/VERSION" 2>/dev/null | paste -sd. -)
[ "$PEAR_GOT" = "$PEAR_NEW_VERSION" ] \
  || pear_fail "fetched tree is $PEAR_GOT but we asked for $PEAR_NEW_VERSION"
echo "  verified $PEAR_SRC/chrome/VERSION = $PEAR_GOT"

echo "=== fetching mac-gated deps ==="
python3 "$PEAR_ROOT/fetch_mac_deps.py" || pear_fail "mac dep fetch failed"

# Must run after 01-fetch-source.sh (tools/clang/scripts/update.py replaces llvm-build).
echo "=== toolchain / hermetic SDK ==="
bash "$PEAR_ROOT/03-setup-toolchain.sh" || pear_fail "toolchain setup failed"

echo "=== applying patches ==="
PEAR_TRIVALENT="$PEAR_TRIVALENT_GIT" bash "$PEAR_ROOT/04-apply-patches.sh" \
  || pear_fail "patching failed for $PEAR_NEW_VERSION at $PEAR_TAG - needs a human rebase"

# Read synchronous patch stamp rather than grepping the async tee log.
PEAR_STAMP="$PEAR_SRC/.pear-patches-applied"
[ -f "$PEAR_STAMP" ] || pear_fail "04-apply-patches.sh left no stamp file at $PEAR_STAMP"
pear_stamp_get() {
  sed -n "s/^$1=\"\\(.*\\)\"\$/\\1/p" "$PEAR_STAMP" | head -1
}
PEAR_PROBLEMS=$(pear_stamp_get problematic)
PEAR_FAILED_LIST=$(pear_stamp_get failed_list)
echo "  patch stamp: clean=$(pear_stamp_get clean) skipped=$(pear_stamp_get skipped) problematic=$PEAR_PROBLEMS"
case "$PEAR_PROBLEMS" in
  ''|*[!0-9]*) pear_fail "unreadable problematic= in $PEAR_STAMP" ;;
esac
if [ "$PEAR_PROBLEMS" -gt 0 ]; then
  pear_fail "$PEAR_PROBLEMS patch(es) problematic on $PEAR_NEW_VERSION (${PEAR_FAILED_LIST:-unknown}) - needs a human rebase"
fi
if find "$PEAR_SRC" -name '*.rej' 2>/dev/null | grep -q .; then
  pear_fail "reject files present after patching - needs a human rebase"
fi

echo "=== configure ==="
bash "$PEAR_ROOT/05-configure.sh" || pear_fail "gn gen failed"

echo "=== build (this is the long pear) ==="
PEAR_JOBS="$PEAR_JOBS" bash "$PEAR_ROOT/06-build.sh" || pear_fail "ninja build failed"

echo "=== package ==="
bash "$PEAR_ROOT/07-package.sh" || pear_fail "packaging failed"

# ------------------------------------------------- publish
echo "$PEAR_NEW_VERSION" > "$PEAR_STATE/built-version"
# The ONLY place a tree is marked good. The rotation above keys on it.
printf '%s' "$PEAR_NEW_VERSION" > "$PEAR_SRC/.pear-built-ok"
rm -f "$PEAR_STATE/last-failure"
{
  echo "succeeded_at=$(date -Is)"
  echo "version=$PEAR_NEW_VERSION"
  echo "log=$PEAR_LOG"
} > "$PEAR_STATE/last-success"
bash "$PEAR_ROOT/17-publish-status.sh" >/dev/null 2>&1 || true

PEAR_OUTCOME="built"

echo "=== cleaning up previous source tree ==="
rm -rf "$PEAR_SRC.prev"

echo "############ AUTOBUILD COMPLETE: $PEAR_NEW_VERSION ############"
cat "$PEAR_ROOT/dist/manifest.json"

echo "=== macOS extra arch(s) ==="
pear_build_mac_extra

echo "=== Windows ==="
pear_build_windows

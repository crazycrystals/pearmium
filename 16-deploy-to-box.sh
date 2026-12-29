#!/usr/bin/env bash
# Deploy committed changes to the build box over SSH git, fast-forward the remote
# checkout, mirror macOS updater files to site/updater/, and verify HEAD & checksums.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

PEAR_GIT_REMOTE="${PEAR_GIT_REMOTE:-box}"
[ -n "${PEAR_BOX:-}" ] || die "set PEAR_BOX (e.g. user@buildbox) in environment or pear.conf (see pear.conf.example)"
if [ -z "${PEAR_REMOTE:-}" ]; then
  case "$PEAR_BOX" in
    root@*) PEAR_REMOTE="/root/pearbuild" ;;
    *)      die "set PEAR_REMOTE (checkout path on $PEAR_BOX) in environment or pear.conf" ;;
  esac
fi
PEAR_GIT_URL="${PEAR_GIT_URL:-ssh://$PEAR_BOX$PEAR_REMOTE.git}"

cd "$PEAR_REPO"

PEAR_BRANCH=$(git rev-parse --abbrev-ref HEAD)
[ "$PEAR_BRANCH" != "HEAD" ] || die "detached HEAD; check out a branch first"

say "[1/4] preflight: clean local + remote git trees"
if [ -n "$(git status --porcelain)" ]; then
  warn "local working tree has uncommitted changes; commit first before deploying:"
  git status --short >&2
  exit 1
fi

if ! git remote get-url "$PEAR_GIT_REMOTE" >/dev/null 2>&1; then
  git remote add "$PEAR_GIT_REMOTE" "$PEAR_GIT_URL"
  echo "  added SSH git remote $PEAR_GIT_REMOTE -> $PEAR_GIT_URL"
fi

pear_box_dirty=$(ssh "$PEAR_BOX" bash -s -- "$PEAR_REMOTE" <<'REMOTE_CHECK'
set -euo pipefail
remote="$1"
if [ ! -d "$remote/.git" ]; then
  echo MISSING_GIT
else
  git -C "$remote" status --porcelain
fi
REMOTE_CHECK
)
if [ "$pear_box_dirty" = "MISSING_GIT" ]; then
  die "$PEAR_BOX:$PEAR_REMOTE is not initialized as a git checkout yet"
elif [ -n "$pear_box_dirty" ]; then
  warn "refusing to overwrite uncommitted changes on $PEAR_BOX:$PEAR_REMOTE:"
  printf '%s\n' "$pear_box_dirty" >&2
  die "commit or inspect them on the box first (ssh $PEAR_BOX git -C $PEAR_REMOTE diff)"
fi
echo "  local ($PEAR_BRANCH) & remote working trees clean"

say "[2/4] push & fast-forward over SSH git ($PEAR_GIT_REMOTE -> $PEAR_REMOTE)"
git push "$PEAR_GIT_REMOTE" "$PEAR_BRANCH"
ssh "$PEAR_BOX" bash -s -- "$PEAR_REMOTE" "$PEAR_BRANCH" <<'REMOTE_DEPLOY'
set -euo pipefail
remote="$1"
branch="$2"
cd "$remote"
git pull --ff-only origin "$branch"
rm -rf site/updater.new site/updater.old
mkdir -p site/updater.new
git ls-files -z 'pear-*.sh' 'com.pear.*.plist' | xargs -0 -I{} cp -f '{}' site/updater.new/
chmod -R a+rX site/updater.new
if [ -d site/updater ]; then
  mv site/updater site/updater.old
fi
mv site/updater.new site/updater
rm -rf site/updater.old
chmod -R a+rX site
REMOTE_DEPLOY

say "[3/4] verify commit & checksum parity"
pear_local_head=$(git rev-parse HEAD)
pear_remote_head=$(ssh "$PEAR_BOX" bash -s -- "$PEAR_REMOTE" <<< 'git -C "$1" rev-parse HEAD')
if [ "$pear_local_head" = "$pear_remote_head" ]; then
  echo "  HEAD commit   : $pear_local_head (matched)"
else
  die "HEAD mismatch (local=$pear_local_head remote=$pear_remote_head)"
fi

pear_local_sums=$(git ls-files -z | xargs -0 sha256sum | LC_ALL=C sort)
pear_remote_sums=$(ssh "$PEAR_BOX" bash -s -- "$PEAR_REMOTE" <<< 'cd "$1" && git ls-files -z | xargs -0 sha256sum | LC_ALL=C sort')
if [ "$pear_remote_sums" = "$pear_local_sums" ]; then
  echo "  tracked files : $(printf '%s\n' "$pear_local_sums" | wc -l | tr -d ' ') files byte-identical"
else
  warn "drift remains after deploy:"
  diff <(printf '%s\n' "$pear_local_sums") <(printf '%s\n' "$pear_remote_sums") >&2 || true
  die "checksum verification failed"
fi

pear_local_upd=$(git ls-files -z 'pear-*.sh' 'com.pear.*.plist' | xargs -0 sha256sum | LC_ALL=C sort)
pear_remote_upd=$(ssh "$PEAR_BOX" bash -s -- "$PEAR_REMOTE" <<'PEAREOF'
set -eu
cd -- "$1/site/updater" && sha256sum -- * | LC_ALL=C sort
PEAREOF
)
if [ "$pear_remote_upd" = "$pear_local_upd" ]; then
  echo "  site/updater  : $(printf '%s\n' "$pear_local_upd" | wc -l | tr -d ' ') files byte-identical"
else
  warn "site/updater drift remains after deploy:"
  diff <(printf '%s\n' "$pear_local_upd") <(printf '%s\n' "$pear_remote_upd") >&2 || true
  die "site/updater verification failed"
fi

say "[4/4] upstream patch source on the box"
pear_triv=$(ssh "$PEAR_BOX" bash -s -- "$PEAR_REMOTE" 2>/dev/null <<'PEAREOF' || echo MISSING
if [ -d "$1/trivalent/.git" ]; then
  printf '%s %s %s' \
    "$(git -C "$1/trivalent" rev-parse --short HEAD)" \
    "$(git -C "$1/trivalent" rev-parse --abbrev-ref HEAD)" \
    "$(find "$1/trivalent/patches" -name '*.patch' | wc -l)"
else
  printf 'MISSING'
fi
PEAREOF
)
if [ "$pear_triv" = "MISSING" ]; then
  warn "no Trivalent checkout at $PEAR_REMOTE/trivalent (10-autobuild.sh will clone it on next run)"
else
  IFS=' ' read -r pear_t_sha pear_t_branch pear_t_count <<EOF
$pear_triv
EOF
  printf "  trivalent checkout : %s on %s, %s patches\n" "$pear_t_sha" "$pear_t_branch" "$pear_t_count"
fi
printf "  known manifest     : %s patches\n" "$(grep -vc '^#\|^[[:space:]]*$' patches/trivalent-known-patches.txt)"

say "DEPLOY COMPLETE"

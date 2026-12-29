#!/usr/bin/env bash
# Publish dist/status.json from state/ so clients can detect build failures, stalls, or holds.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_STATE="$PEAR_ROOT/state"
PEAR_DIST="$PEAR_ROOT/dist"

mkdir -p "$PEAR_DIST"

# Written to a temp file and moved into place so a client can never read a
# half-written status.json. Same-filesystem rename is atomic.
python3 - "$PEAR_STATE" "$PEAR_DIST/status.json" <<'PEARPY'
import json, os, sys, tempfile

state, out = sys.argv[1], sys.argv[2]

def kv(name):
    """Parse a key=value state file. Values may contain '='; keys may not."""
    p = os.path.join(state, name)
    if not os.path.isfile(p):
        return None
    d = {}
    with open(p) as fh:
        for line in fh:
            line = line.rstrip("\n")
            if "=" in line:
                k, v = line.split("=", 1)
                d[k] = v
    return d

built = None
bv = os.path.join(state, "built-version")
if os.path.isfile(bv):
    with open(bv) as fh:
        built = fh.read().strip() or None

payload = {
    "built_version": built,
    "last_success":  kv("last-success"),
    "last_failure":  (lambda d: ({**d, "log": os.path.basename(d["log"])} if d and "log" in d else d))(kv("last-failure")),
    # last-run is written by 10-autobuild.sh's EXIT trap on EVERY completed run,
    # including the ones that correctly build nothing. It answers "is the
    # pipeline alive", which is the question staleness should ask; last_success
    # answers "when did we last build", which legitimately goes weeks between
    # upstream releases. Keeping both lets the Mac report them separately
    # instead of inferring a dead pipeline from a quiet upstream.
    "last_run":      kv("last-run"),
    # Manual hold reason (non-empty surfaces in client notifications).
    "hold":          kv("HOLD"),
    # Per-arch macOS status (top-level fields retained for arm64 backward compat).
    "mac": {
        "arm64": {
            "built_version": built,
            "last_success":  kv("last-success"),
            "last_failure":  (lambda d: ({**d, "log": os.path.basename(d["log"])} if d and "log" in d else d))(kv("last-failure")),
        },
        **({"x64": {
            "built_version": (
                (lambda p: (open(p).close() if False else None) or __import__("pathlib").Path(p).read_text().strip() or None)(os.path.join(state, "mac-x64-built-version"))
                if os.path.isfile(os.path.join(state, "mac-x64-built-version")) else None
            ),
            "last_success": kv("mac-x64-last-success"),
            "last_failure": kv("mac-x64-last-failure"),
        }} if any(os.path.isfile(os.path.join(state, "mac-x64-%s" % f))
                 for f in ("built-version", "last-success", "last-failure")) else {}),
    },
    # Windows (23-build-win.sh) keeps its own state files, so a Windows failure
    # is reported to Windows clients without marking the mac pipeline failed.
    # A cpu appears here once 23 has run for it at least once.
    "win": {cpu: {
        "built_version": (
            __import__("pathlib").Path(os.path.join(state, "win-%s-built-version" % cpu)).read_text().strip() or None
            if os.path.isfile(os.path.join(state, "win-%s-built-version" % cpu)) else None
        ),
        "last_success": kv("win-%s-last-success" % cpu),
        "last_failure": kv("win-%s-last-failure" % cpu),
    } for cpu in ("x64", "arm64")
      if any(os.path.isfile(os.path.join(state, "win-%s-%s" % (cpu, f)))
             for f in ("built-version", "last-success", "last-failure"))},
}

d = os.path.dirname(out)
fd, tmp = tempfile.mkstemp(dir=d, prefix=".status.", suffix=".json")
try:
    with os.fdopen(fd, "w") as fh:
        json.dump(payload, fh, indent=2)
        fh.write("\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, out)
except Exception:
    os.unlink(tmp)
    raise
print("wrote %s" % out)
PEARPY

cat "$PEAR_DIST/status.json"

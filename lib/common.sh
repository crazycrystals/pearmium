# Shared paths, configuration, logging, and host-capacity helpers for Pearmium scripts.
# Usage (from repo root scripts):
#   . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

pear_common_init() {
  local lib_dir repo_dir conf_file
  lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  repo_dir="$(cd "$lib_dir/.." && pwd)"
  export PEAR_REPO="${PEAR_REPO:-$repo_dir}"

  conf_file="${PEAR_CONF:-$PEAR_REPO/pear.conf}"
  if [ -f "$conf_file" ]; then
    # shellcheck source=/dev/null
    . "$conf_file"
  fi

  export PEAR_ROOT="${PEAR_ROOT:-$PEAR_REPO}"
  export PEAR_DOMAIN="${PEAR_DOMAIN:-pearmium.blobfox.org}"
  export PEAR_BASEURL="${PEAR_BASEURL:-https://$PEAR_DOMAIN}"
  PEAR_BASEURL="${PEAR_BASEURL%/}"
  export PEAR_SERVER_NAME="${PEAR_SERVER_NAME:-$PEAR_DOMAIN}"
  export PEAR_BOX="${PEAR_BOX:-}"
}
pear_common_init

if [ -t 1 ]; then
  say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
  warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
  die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
else
  say()  { printf '==> %s\n' "$*"; }
  warn() { printf '[!] %s\n' "$*"; }
  die()  { printf '[x] %s\n' "$*" >&2; exit 1; }
fi

pear_say()  { say "$@"; }
pear_warn() { warn "$@"; }
pear_die()  { die "$@"; }

# Effective host RAM in GiB (honors cgroup v2/v1 container caps when set).
pear_mem_gib() {
  local limit="" raw=""
  if [ -r /sys/fs/cgroup/memory.max ]; then
    raw=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
    if [ "$raw" != "max" ]; then
      case "$raw" in ''|*[!0-9]*) ;; *) limit=$((raw / 1073741824)) ;; esac
    fi
  elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    raw=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)
    case "$raw" in ''|*[!0-9]*) ;; *)
      if [ "$raw" -lt 1125899906842624 ]; then
        limit=$((raw / 1073741824))
      fi
      ;;
    esac
  fi
  if [ -n "$limit" ] && [ "$limit" -gt 0 ]; then
    echo "$limit"
    return 0
  fi
  if [ -r /proc/meminfo ]; then
    awk '/^MemTotal:/ { printf "%d\n", int($2 / 1048576) }' /proc/meminfo
  elif command -v sysctl >/dev/null 2>&1; then
    echo $(( $(sysctl -n hw.memsize 2>/dev/null || echo 17179869184) / 1073741824 ))
  else
    echo 16
  fi
}

pear_nproc() {
  nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4
}

# Derive default Ninja jobs from CPU count and available RAM (~1.25 GiB/job).
pear_default_jobs() {
  local cpus mem cap jobs
  cpus=$(pear_nproc)
  mem=$(pear_mem_gib)
  cap=$((mem * 4 / 5))
  [ "$cap" -lt 2 ] && cap=2
  jobs=$((cpus < cap ? cpus : cap))
  [ "$jobs" -lt 1 ] && jobs=1
  echo "$jobs"
}

# Blink/mojom Python codegen peaks ~1.5-2.5 GiB/action; reserve ~8 GiB/slot.
pear_default_action_pool() {
  local mem pool
  mem=$(pear_mem_gib)
  pool=$((mem / 8))
  [ "$pool" -lt 1 ] && pool=1
  [ "$pool" -gt 16 ] && pool=16
  echo "$pool"
}

pear_default_thinlto_jobs() {
  local jobs
  jobs=$(pear_default_jobs)
  [ "$jobs" -gt 16 ] && jobs=16
  echo "$jobs"
}

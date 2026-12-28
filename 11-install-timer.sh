#!/usr/bin/env bash
# Install the systemd timer that drives unattended rebuilds. RUNS ON THE BUILD BOX.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

PEAR_SYSTEMD_USER="${PEAR_SYSTEMD_USER:-0}"
PEAR_SERVICE_USER="${PEAR_SERVICE_USER:-$(id -un)}"
PEAR_SERVICE_HOME="${PEAR_SERVICE_HOME:-$HOME}"

if [ "$PEAR_SYSTEMD_USER" = "1" ]; then
  PEAR_UNIT_DIR="${PEAR_SYSTEMD_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
  PEAR_SYSTEMCTL=(systemctl --user)
  PEAR_TARGET="default.target"
else
  PEAR_UNIT_DIR="${PEAR_SYSTEMD_DIR:-/etc/systemd/system}"
  PEAR_SYSTEMCTL=(systemctl)
  PEAR_TARGET="timers.target"
fi

PEAR_MEM_LINES=""
if [ "$PEAR_SYSTEMD_USER" != "1" ] && [ "${PEAR_SYSTEMD_MEM_MAX:-}" != "none" ]; then
  PEAR_MEM_GIB=$(pear_mem_gib)
  if [ "$PEAR_MEM_GIB" -ge 8 ]; then
    PEAR_SYSTEMD_MEM_MAX="${PEAR_SYSTEMD_MEM_MAX:-$((PEAR_MEM_GIB > 2 ? PEAR_MEM_GIB - 1 : PEAR_MEM_GIB))G}"
    PEAR_SYSTEMD_MEM_HIGH="${PEAR_SYSTEMD_MEM_HIGH:-$((PEAR_MEM_GIB * 89 / 100))G}"
  fi
  if [ -n "${PEAR_SYSTEMD_MEM_HIGH:-}" ] && [ "${PEAR_SYSTEMD_MEM_HIGH:-}" != "none" ]; then
    PEAR_MEM_LINES="MemoryHigh=${PEAR_SYSTEMD_MEM_HIGH}"
  fi
  if [ -n "${PEAR_SYSTEMD_MEM_MAX:-}" ]; then
    PEAR_MEM_LINES="${PEAR_MEM_LINES:+${PEAR_MEM_LINES}$'\n'}MemoryMax=${PEAR_SYSTEMD_MEM_MAX}"
  fi
fi

PEAR_USER_LINE=""
if [ "$PEAR_SYSTEMD_USER" != "1" ] && [ "$PEAR_SERVICE_USER" != "root" ]; then
  PEAR_USER_LINE="User=$PEAR_SERVICE_USER"
fi

say "writing systemd units in $PEAR_UNIT_DIR"
mkdir -p "$PEAR_UNIT_DIR"

cat > "$PEAR_UNIT_DIR/pear-chromium-build.service" <<PEAREOF
[Unit]
Description=Rebuild Pearmium (Trivalent-patched Chromium)
Documentation=file://$PEAR_ROOT/README.md
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
${PEAR_USER_LINE}
ExecStart=/bin/bash $PEAR_ROOT/10-autobuild.sh
WorkingDirectory=$PEAR_ROOT

# HOME and GOCACHE may be unset in oneshot units and are required by Chromium's Go tools (e.g. dawn/tint).
Environment=HOME=$PEAR_SERVICE_HOME
Environment=GOCACHE=$PEAR_SERVICE_HOME/.cache/go-build

TimeoutStartSec=infinity

Nice=5
IOSchedulingClass=best-effort
IOSchedulingPriority=6
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=$PEAR_ROOT $PEAR_SERVICE_HOME

${PEAR_MEM_LINES}

StandardOutput=journal
StandardError=journal
PEAREOF

cat > "$PEAR_UNIT_DIR/pear-chromium-build.timer" <<PEAREOF
[Unit]
Description=Check for a new Trivalent release and rebuild Pearmium

[Timer]
# Every 2h; no-op ticks exit after checking Trivalent's remote tags.
OnCalendar=*-*-* 00/2:07:00
Persistent=true
RandomizedDelaySec=300
Unit=pear-chromium-build.service

[Install]
WantedBy=$PEAR_TARGET
PEAREOF

say "enabling timer"
"${PEAR_SYSTEMCTL[@]}" daemon-reload
"${PEAR_SYSTEMCTL[@]}" enable pear-chromium-build.timer
"${PEAR_SYSTEMCTL[@]}" start pear-chromium-build.timer

say "status"
"${PEAR_SYSTEMCTL[@]}" list-timers pear-chromium-build.timer --no-pager || true
echo
echo "manual run:   ${PEAR_SYSTEMCTL[*]} start pear-chromium-build.service"
echo "follow logs:  journalctl $([ "$PEAR_SYSTEMD_USER" = "1" ] && echo --user ) -u pear-chromium-build.service -f"
echo "force build:  PEAR_FORCE=1 bash $PEAR_ROOT/10-autobuild.sh"

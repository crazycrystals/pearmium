#!/usr/bin/env bash
# Periodic watchdog timer ensuring bind mounts, nginx, and sshd stay active after container boots.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_WWW="${PEAR_WWW:-/var/www/pearmium}"
PEAR_WWW_WIN="${PEAR_WWW_WIN:-/var/www/pearmiumwin/win}"
PEAR_WWW_SITE="${PEAR_WWW_SITE:-/var/www/pearmiumsite}"
PEAR_MOUNT_MAIN="$(systemd-escape -p --suffix=mount "$PEAR_WWW")"
PEAR_MOUNT_WIN="$(systemd-escape -p --suffix=mount "$PEAR_WWW_WIN")"
PEAR_MOUNT_SITE="$(systemd-escape -p --suffix=mount "$PEAR_WWW_SITE")"
PEAR_UNITS="${PEAR_UNITS:-$PEAR_MOUNT_MAIN $PEAR_MOUNT_WIN $PEAR_MOUNT_SITE nginx.service sshd.service}"
PEAR_BOOTSEC="${PEAR_BOOTSEC:-20s}"
PEAR_EVERY="${PEAR_EVERY:-5min}"

case "$PEAR_UNITS" in
  *[!A-Za-z0-9@._\ -]*|'')
    echo "FATAL: unsafe characters in PEAR_UNITS: $PEAR_UNITS" >&2
    exit 1
    ;;
esac

PEAR_WATCHDOG_BIN="/usr/local/sbin/pear-channel-ensure.sh"
echo "=== [1/4] install the check script ==="
install -d -m 755 -o root -g root /usr/local/sbin
cat > "$PEAR_WATCHDOG_BIN" <<PEAREOF
#!/usr/bin/env bash
# Assert the update-channel units are active; start any that are not.
# Installed by 19-setup-channel-watchdog.sh. See that file for the why.
set -uo pipefail

PEAR_UNITS="\${PEAR_UNITS:-$PEAR_UNITS}"
PEAR_WWW="\${PEAR_WWW:-$PEAR_WWW}"
PEAR_MOUNT_MAIN="$PEAR_MOUNT_MAIN"
PEAR_REPAIRED=0

for pear_unit in \$PEAR_UNITS; do
  # Only ever act on units that are SUPPOSED to be running. If someone
  # deliberately disabled or masked one, leave it alone — a watchdog that
  # fights an operator is worse than no watchdog.
  pear_enabled=\$(systemctl is-enabled "\$pear_unit" 2>/dev/null || true)
  case "\$pear_enabled" in
    enabled|enabled-runtime|static|indirect) ;;
    *) continue ;;
  esac

  [ "\$(systemctl is-active "\$pear_unit" 2>/dev/null)" = "active" ] && continue

  echo "REPAIR: \$pear_unit is \$(systemctl is-active "\$pear_unit" 2>/dev/null) but enabled=\$pear_enabled - starting"
  if systemctl start "\$pear_unit" 2>&1; then
    PEAR_REPAIRED=\$((PEAR_REPAIRED + 1))
  else
    echo "REPAIR FAILED: \$pear_unit"
  fi
done

# Also check docroot content in case the mount came up empty.
if [ ! -s "\$PEAR_WWW/manifest.json" ]; then
  echo "REPAIR: \$PEAR_WWW/manifest.json missing or empty - remounting docroot"
  systemctl restart "\$PEAR_MOUNT_MAIN" 2>&1 || echo "REPAIR FAILED: remount"
  PEAR_REPAIRED=\$((PEAR_REPAIRED + 1))
fi

if [ "\$PEAR_REPAIRED" -gt 0 ]; then
  echo "channel watchdog repaired \$PEAR_REPAIRED item(s)"
  exit 0
fi
echo "channel healthy - nothing to repair"
PEAREOF
chown root:root "$PEAR_WATCHDOG_BIN"
chmod 700 "$PEAR_WATCHDOG_BIN"
echo "  installed $PEAR_WATCHDOG_BIN"

echo "=== [2/4] service unit ==="
cat > /etc/systemd/system/pear-channel-ensure.service <<PEAREOF
[Unit]
Description=Ensure the Pearmium update channel is serving
Documentation=file://$PEAR_ROOT/19-setup-channel-watchdog.sh
# Deliberately NO After=/Requires= on the units it repairs: this must run even
# when their jobs were never enqueued, which is the whole failure it addresses.

[Service]
Type=oneshot
ExecStart=$PEAR_WATCHDOG_BIN
NoNewPrivileges=yes
ProtectHome=yes
PrivateTmp=yes
# No Restart=: the timer is what re-arms. A failed repair should be visible in
# the journal, not hidden behind a retry loop.
PEAREOF
echo "  wrote /etc/systemd/system/pear-channel-ensure.service"

echo "=== [3/4] timer unit ==="
cat > /etc/systemd/system/pear-channel-ensure.timer <<PEAREOF
[Unit]
Description=Periodically ensure the Pearmium update channel is serving

[Timer]
OnBootSec=$PEAR_BOOTSEC
OnUnitActiveSec=$PEAR_EVERY
# Fire on activation too, so enabling the timer repairs immediately rather than
# waiting a full interval.
OnActiveSec=1s
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
PEAREOF
echo "  wrote /etc/systemd/system/pear-channel-ensure.timer"

systemctl daemon-reload
systemctl enable --now pear-channel-ensure.timer
echo "  timer: $(systemctl is-enabled pear-channel-ensure.timer) / $(systemctl is-active pear-channel-ensure.timer)"

echo "=== [4/4] self-test: break the channel, prove the watchdog fixes it ==="
# Stop the timer during the test so its 1s OnActiveSec does not race systemctl stop.
systemctl stop pear-channel-ensure.timer
systemctl stop nginx
systemctl stop "$PEAR_MOUNT_MAIN" "$PEAR_MOUNT_SITE" ${PEAR_MOUNT_WIN:+"$PEAR_MOUNT_WIN"} 2>/dev/null || true
echo "  after stop:   mount=$(systemctl is-active "$PEAR_MOUNT_MAIN") sitemount=$(systemctl is-active "$PEAR_MOUNT_SITE")${PEAR_MOUNT_WIN:+ winmount=$(systemctl is-active "$PEAR_MOUNT_WIN")} nginx=$(systemctl is-active nginx)"
# Prove we actually broke it, or the "repair" below proves nothing.
if [ "$(systemctl is-active nginx)" = "active" ]; then
  echo "  SELF-TEST INVALID - could not stop nginx, so a later 'active' means nothing"
  systemctl start pear-channel-ensure.timer
  exit 1
fi
systemctl start pear-channel-ensure.service
sleep 1
systemctl start pear-channel-ensure.timer
PEAR_M=$(systemctl is-active "$PEAR_MOUNT_MAIN")
PEAR_S=$(systemctl is-active "$PEAR_MOUNT_SITE")
PEAR_W="active"
if [ -n "${PEAR_MOUNT_WIN:-}" ]; then
  PEAR_W=$(systemctl is-active "$PEAR_MOUNT_WIN")
fi
PEAR_N=$(systemctl is-active nginx)
echo "  after repair: mount=$PEAR_M sitemount=$PEAR_S${PEAR_MOUNT_WIN:+ winmount=$PEAR_W} nginx=$PEAR_N"
if [ "$PEAR_M" = "active" ] && [ "$PEAR_S" = "active" ] && [ "$PEAR_W" = "active" ] && [ "$PEAR_N" = "active" ] && [ -s "$PEAR_WWW/manifest.json" ]; then
  echo "  SELF-TEST PASS - watchdog restored the channel and the docroot is populated"
else
  echo "  SELF-TEST FAIL - mount=$PEAR_M sitemount=$PEAR_S${PEAR_MOUNT_WIN:+ winmount=$PEAR_W} nginx=$PEAR_N manifest=$([ -s "$PEAR_WWW/manifest.json" ] && echo present || echo MISSING)"
  exit 1
fi

echo
echo "=== WATCHDOG READY ==="
echo "  boot delay : $PEAR_BOOTSEC"
echo "  interval   : $PEAR_EVERY"
echo "  units      : $PEAR_UNITS"
echo "  inspect    : journalctl -u pear-channel-ensure.service | grep REPAIR"

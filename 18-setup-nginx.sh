#!/usr/bin/env bash
# Configure read-only nginx update channel + landing site via bind mounts and HTTP 302 redirects.
# Clients verify bundle signatures/manifests locally; HTTP serves only read-only GET/HEAD.
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_DIST="$PEAR_ROOT/dist"
PEAR_WWW="${PEAR_WWW:-/var/www/pearmium}"
# Separate mount root from dist/ (dist/ is mounted read-only).
PEAR_DIST_WIN="$PEAR_ROOT/dist-win/pub"
PEAR_WWW_WIN_ROOT="${PEAR_WWW_WIN_ROOT:-/var/www/pearmiumwin}"
PEAR_WWW_WIN="$PEAR_WWW_WIN_ROOT/win"
PEAR_SITE="$PEAR_ROOT/site"
PEAR_WWW_SITE="${PEAR_WWW_SITE:-/var/www/pearmiumsite}"
PEAR_NGINX_DIR="${PEAR_NGINX_DIR:-/etc/nginx}"
PEAR_REDIRECTS_MAC="$PEAR_NGINX_DIR/pearmium-redirects.conf"
PEAR_REDIRECTS_WIN="$PEAR_NGINX_DIR/pearmium-win-redirects.conf"

# Generate /etc/nginx/pearmium{,-win}-redirects.conf from the published
# manifests so stable download URLs (e.g. /Pearmium-arm64.app.zip) return an
# uncached HTTP 302 to the current versioned archive.
pear_write_redirects() {
  python3 - "$PEAR_DIST" "$PEAR_DIST_WIN" "$PEAR_REDIRECTS_MAC" "$PEAR_REDIRECTS_WIN" <<'PEARPY'
import base64
import json
import os
import sys

dist_mac, dist_win, out_mac, out_win = sys.argv[1:5]

import re
SAFE_NAME = re.compile(r"^[A-Za-z0-9._+-]+$")

def load_mac_zip(manifest_path, base_dir):
    if not os.path.isfile(manifest_path):
        return ""
    try:
        with open(manifest_path) as f:
            d = json.load(f)
        name = str(d.get("zip_filename") or "")
        if not SAFE_NAME.fullmatch(name) or ".." in name or not name.endswith(".app.zip"):
            return ""
        if not os.path.isfile(os.path.join(base_dir, name)):
            return ""
        return name
    except Exception:
        return ""

def load_win_zip(manifest_path, base_dir):
    if not os.path.isfile(manifest_path):
        return ""
    try:
        with open(manifest_path) as f:
            env = json.load(f)
        payload = json.loads(base64.b64decode(env["payload"]).decode())
        name = str(payload.get("filename") or "")
        if not SAFE_NAME.fullmatch(name) or ".." in name or not name.endswith(".zip"):
            return ""
        if not os.path.isfile(os.path.join(base_dir, name)):
            return ""
        return name
    except Exception:
        return ""

def redirect_block(route, target):
    return (
        f"location = {route} {{\n"
        f"    add_header Cache-Control \"no-store\" always;\n"
        f"    add_header Strict-Transport-Security \"max-age=31536000; includeSubDomains\" always;\n"
        f"    add_header Content-Security-Policy \"default-src 'none'; base-uri 'none'; frame-ancestors 'none'\" always;\n"
        f"    add_header X-Content-Type-Options \"nosniff\" always;\n"
        f"    add_header X-Frame-Options \"DENY\" always;\n"
        f"    add_header Referrer-Policy \"no-referrer\" always;\n"
        f"    return 302 {target};\n"
        f"}}\n"
    )

mac_lines = ["# Managed by 18-setup-nginx.sh (--update-redirects). Do not edit by hand.\n"]
arm_zip = load_mac_zip(os.path.join(dist_mac, "manifest.json"), dist_mac)
if arm_zip:
    mac_lines.append(redirect_block("/Pearmium-arm64.app.zip", f"/{arm_zip}"))
    mac_lines.append(redirect_block("/latest/Pearmium-arm64.app.zip", f"/{arm_zip}"))
x64_zip = load_mac_zip(os.path.join(dist_mac, "x64", "manifest.json"), os.path.join(dist_mac, "x64"))
if x64_zip:
    mac_lines.append(redirect_block("/Pearmium-x64.app.zip", f"/x64/{x64_zip}"))
    mac_lines.append(redirect_block("/x64/Pearmium-x64.app.zip", f"/x64/{x64_zip}"))
    mac_lines.append(redirect_block("/latest/Pearmium-x64.app.zip", f"/x64/{x64_zip}"))

win_lines = ["# Managed by 18-setup-nginx.sh (--update-redirects). Do not edit by hand.\n"]
win_zips = {}
for cpu in ("x64", "arm64"):
    wzip = load_win_zip(os.path.join(dist_win, cpu, "manifest.json"), os.path.join(dist_win, cpu))
    win_zips[cpu] = wzip
    if wzip:
        win_lines.append(redirect_block(f"/win/Pearmium-win-{cpu}.zip", f"/win/{cpu}/{wzip}"))
        win_lines.append(redirect_block(f"/win/{cpu}/Pearmium-win-{cpu}.zip", f"/win/{cpu}/{wzip}"))

import tempfile
for path, lines in ((out_mac, mac_lines), (out_win, win_lines)):
    fd, tmp = tempfile.mkstemp(prefix=".pear-redir-", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w") as f:
            f.writelines(lines)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except Exception:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise

print(
    f"  redirects: mac_arm64={arm_zip or 'none'} mac_x64={x64_zip or 'none'} "
    f"win_x64={win_zips['x64'] or 'none'} win_arm64={win_zips['arm64'] or 'none'}"
)
PEARPY
}

if [[ ! "$PEAR_SERVER_NAME" =~ ^[A-Za-z0-9._-]+([[:space:]]+[A-Za-z0-9._-]+)*$ ]]; then
  echo "FATAL: invalid PEAR_SERVER_NAME: '$PEAR_SERVER_NAME'" >&2
  exit 1
fi

if [ "${1:-}" = "--update-redirects" ]; then
  pear_bak=$(mktemp -d /tmp/pear-nginx-bak.XXXXXX)
  trap 'rm -rf "$pear_bak"' EXIT
  for f in "$PEAR_NGINX_DIR"/pearmium*-redirects.conf; do
    [ -f "$f" ] && cp -a "$f" "$pear_bak/"
  done
  pear_write_redirects
  if command -v nginx >/dev/null 2>&1 && [ -f "$PEAR_NGINX_DIR/conf.d/pearmium.conf" ]; then
    if ! nginx -t >/dev/null 2>&1; then
      echo "FATAL: nginx -t failed after redirect update; restoring previous redirect configs" >&2
      for f in "$pear_bak"/pearmium*-redirects.conf; do
        [ -f "$f" ] && cp -a "$f" "$PEAR_NGINX_DIR/"
      done
      exit 1
    fi
    systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true
  fi
  exit 0
fi

echo "=== [1/6] install nginx ==="
if ! command -v nginx >/dev/null 2>&1; then
  dnf -y -q install nginx
fi
nginx -v 2>&1 | sed 's/^/  /'

echo "=== [2/6] read-only bind mounts into nginx docroot ==="
PEAR_MOUNT_UNITS=()
pear_setup_ro_mount() {
  local src="$1" dst="$2" desc="$3" unit
  mkdir -p "$src" "$dst"
  unit="$(systemd-escape -p --suffix=mount "$dst")"
  PEAR_MOUNT_UNITS+=("$unit")
  cat > "/etc/systemd/system/$unit" <<PEAREOF
[Unit]
Description=$desc
After=local-fs.target

[Mount]
What=$src
Where=$dst
Type=none
Options=bind,ro

[Install]
WantedBy=multi-user.target
PEAREOF
  cat >> /etc/systemd/system/nginx.service.d/10-pear-docroot.conf <<PEAREOF
RequiresMountsFor=$dst
PEAREOF
  if ! grep -Fq " $dst " /etc/fstab 2>/dev/null; then
    printf '%s\n' "$src $dst none bind,ro 0 0" >> /etc/fstab
  fi
}

mkdir -p /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/10-pear-docroot.conf <<'PEAREOF'
[Unit]
PEAREOF
pear_setup_ro_mount "$PEAR_DIST" "$PEAR_WWW" "Bind dist/ into the nginx docroot (read-only)"
pear_setup_ro_mount "$PEAR_DIST_WIN" "$PEAR_WWW_WIN" "Bind dist-win/pub into the nginx docroot (read-only)"
pear_setup_ro_mount "$PEAR_SITE" "$PEAR_WWW_SITE" "Bind site/ into the nginx landing root (read-only)"

systemctl daemon-reload
systemctl enable --now "${PEAR_MOUNT_UNITS[@]}"
for _pear_dst in "$PEAR_WWW" "$PEAR_WWW_WIN" "$PEAR_WWW_SITE"; do
  findmnt -n "$_pear_dst" | sed 's/^/  /'
done

# Prove the consumer-side dependency actually works, rather than assuming it.
# Pause the channel watchdog timer for this brief test so it cannot race the stop,
# and do not abort if a mount is busy (e.g. an operator shell with cwd inside it).
pear_wd_active=0
if systemctl is-active --quiet pear-channel-ensure.timer 2>/dev/null; then
  pear_wd_active=1
  systemctl stop pear-channel-ensure.timer
fi
systemctl stop nginx 2>/dev/null || true
if systemctl stop "${PEAR_MOUNT_UNITS[@]}" 2>/dev/null; then
  systemctl restart nginx 2>/dev/null || true
  sleep 1
  pear_all_active=1
  for _pear_u in "${PEAR_MOUNT_UNITS[@]}"; do
    [ "$(systemctl is-active "$_pear_u")" = "active" ] || pear_all_active=0
  done
  if [ "$pear_all_active" = 1 ]; then
    echo "  verified: restarting nginx brings the mount up on demand"
  else
    echo "  WARNING: nginx did NOT pull the mount up - docroot may be empty at boot"
  fi
else
  echo "  skipped unmount self-test (mount busy; continuing nginx setup)"
  systemctl start "${PEAR_MOUNT_UNITS[@]}" 2>/dev/null || true
  systemctl restart nginx 2>/dev/null || true
fi
[ "$pear_wd_active" = 1 ] && systemctl start pear-channel-ensure.timer 2>/dev/null || true

echo "=== [3/6] stand down Fedora's default server ==="
# Fedora ships a `listen 80 default_server;` block in nginx.conf. Two
# default_servers on the same port is a hard config error, so demote theirs
# rather than fight it. Backed up once, and idempotent.
if grep -qE '^\s*listen\s+80 default_server;' "$PEAR_NGINX_DIR/nginx.conf"; then
  cp -n "$PEAR_NGINX_DIR/nginx.conf" "$PEAR_NGINX_DIR/nginx.conf.pear-orig"
  sed -i 's/^\(\s*\)listen\s\+80 default_server;/\1listen       80;/' "$PEAR_NGINX_DIR/nginx.conf"
  sed -i 's/^\(\s*\)listen\s\+\[::\]:80 default_server;/\1listen       [::]:80;/' "$PEAR_NGINX_DIR/nginx.conf"
  echo "  demoted the stock default_server"
else
  echo "  already demoted"
fi

echo "=== [4/6] write the pearmium server block + redirect maps ==="
pear_write_redirects
cat > "$PEAR_NGINX_DIR/conf.d/pearmium.conf" <<PEAREOF
server {
    listen      80 default_server;
    listen [::]:80 default_server;
    # NOT "$PEAR_SERVER_NAME _" -- 'default_server' on the listen lines already
    # catches every unmatched Host, and adding '_' as well collides with the stock
    # server block, producing a permanent
    #   nginx: [warn] conflicting server name "_" on 0.0.0.0:80, ignored
    # on every reload. A warning that is always there is a warning nobody reads.
    server_name $PEAR_SERVER_NAME;

    root $PEAR_WWW;
    autoindex off;
    # TLS is terminated upstream by the reverse proxy, so keep 302 Location headers relative.
    absolute_redirect off;
    server_tokens off;
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "no-referrer" always;
    add_header Content-Security-Policy "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; base-uri 'none'; frame-ancestors 'none'" always;
    access_log /var/log/nginx/pearmium.access.log;
    error_log  /var/log/nginx/pearmium.error.log;

    # Read-only endpoint.
    if (\$request_method !~ ^(GET|HEAD)\$) { return 405; }

    # Uncached HTTP 302s for permanent .app.zip download URLs.
    include $PEAR_REDIRECTS_MAC;

    # The manifest and status must never be cached: a stale manifest hides a new
    # build, and a stale status hides a FAILED build, which is precisely the
    # silent-failure mode this whole channel exists to avoid.
    # Note: nginx drops server-level add_header inside any location that sets its own.
    location = /manifest.json {
        default_type application/json;
        add_header Cache-Control "no-store" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
    }
    location = /manifest.sig.json {
        default_type application/json;
        add_header Cache-Control "no-store" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
    }
    location ~ "^/(x64|arm64)/manifest\.json\$" {
        default_type application/json;
        add_header Cache-Control "no-store" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
    }
    location ~ "^/(x64|arm64)/manifest\.sig\.json\$" {
        default_type application/json;
        add_header Cache-Control "no-store" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
    }
    location = /status.json {
        default_type application/json;
        add_header Cache-Control "no-store" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
    }

    # Artifacts matched by extension so brand changes don't break serving.
    location ~ "^/[A-Za-z0-9._/-]+\.tar\.zst\$" {
        default_type application/zstd;
        add_header Cache-Control "public, max-age=86400" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
    }
    location ~ "^/[A-Za-z0-9._/-]+\.app\.zip\$" {
        default_type application/zip;
        add_header Cache-Control "public, max-age=86400" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
    }

    # Windows channel (/win/x64, /win/arm64, installer, redirects).
    location ^~ /win/ {
        root $PEAR_WWW_WIN_ROOT;
        include $PEAR_REDIRECTS_WIN;
        location ~ "^/win/(x64|arm64)/manifest\.json\$" {
            default_type application/json;
            add_header Cache-Control "no-store" always;
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        }
        location ~ "^/win/(x64|arm64)/manifest\.sig\.json\$" {
            default_type application/json;
            add_header Cache-Control "no-store" always;
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
            add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        }
        # The front doors (21-package-win.py). install.ps1 MUST be text/plain:
        # Invoke-RestMethod returns bytes, not a string, for other types, and
        # irm ... | iex then fails. no-store so a fixed installer is live at once.
        location = /win/install.ps1 {
            default_type "text/plain; charset=us-ascii";
            add_header Cache-Control "no-store" always;
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
        }
        location = /win/PearmiumSetup.exe {
            default_type application/vnd.microsoft.portable-executable;
            add_header Cache-Control "no-store" always;
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
        }
        location ~ "^/win/(x64|arm64)/[^/]+\.zip\$" {
            default_type application/zip;
            add_header Cache-Control "public, max-age=86400" always;
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "DENY" always;
            add_header Referrer-Policy "no-referrer" always;
        }
        return 404;
    }

    # Any other path under /x64/ or /arm64/ (such as a directory request).
    location ~ "^/(x64|arm64)/" { return 404; }

    location = /install.sh {
        root $PEAR_WWW_SITE;
        default_type "text/plain; charset=utf-8";
        add_header Cache-Control "no-store" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header Content-Security-Policy "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
    }

    # Landing site (site/ deployed via 16-deploy-to-box.sh, ro bind-mounted).
    # Explicit update-channel routes above take precedence; unknown paths 404.
    location / {
        root $PEAR_WWW_SITE;
        index index.html;
        try_files \$uri \$uri/index.html =404;
        add_header Cache-Control "no-cache" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "no-referrer" always;
        add_header Content-Security-Policy "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" always;
    }
}
PEAREOF

echo "=== [5/6] validate config ==="
nginx -t 2>&1 | sed 's/^/  /'

echo "=== [6/6] enable + start ==="
systemctl enable --now nginx
systemctl reload nginx || systemctl restart nginx
sleep 1
systemctl is-active nginx | sed 's/^/  nginx: /'

echo "=== smoke test (localhost) ==="
for path in /manifest.json /status.json /x64/manifest.json / /install.sh /__pear_nope__ /Pearmium-arm64.app.zip /Pearmium-x64.app.zip; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1$path" || echo ERR)
  printf "  %-24s -> %s\n" "$path" "$code"
done
art=$(python3 -c "import json;print(json.load(open('$PEAR_DIST/manifest.json'))['filename'])" 2>/dev/null || echo '')
if [ -n "$art" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -r 0-1023 "http://127.0.0.1/$art" || echo ERR)
  printf "  %-24s -> %s (ranged probe)\n" "artifact" "$code"
fi
art_x64=$(python3 -c "import json;print(json.load(open('$PEAR_DIST/x64/manifest.json'))['filename'])" 2>/dev/null || echo '')
if [ -n "$art_x64" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -r 0-1023 "http://127.0.0.1/x64/$art_x64" || echo ERR)
  printf "  %-24s -> %s (ranged probe x64)\n" "artifact-x64" "$code"
fi
for path in /win/x64/manifest.json /win/arm64/manifest.json /win/install.ps1 /win/PearmiumSetup.exe /win/Pearmium-win-x64.zip /win/Pearmium-win-arm64.zip /win/ /win/x64/ /win/arm64/; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1$path" || echo ERR)
  printf "  %-24s -> %s\n" "$path" "$code"
done
for cpu in x64 arm64; do
  art_win=$(python3 -c "import base64,json;e=json.load(open('$PEAR_DIST_WIN/$cpu/manifest.json'));p=json.loads(base64.b64decode(e['payload'])) if 'payload' in e else e;print(p.get('filename',''))" 2>/dev/null || echo '')
  if [ -n "$art_win" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' -r 0-1023 "http://127.0.0.1/win/$cpu/$art_win" || echo ERR)
    printf "  %-24s -> %s (ranged probe win-%s)\n" "artifact-win-$cpu" "$code" "$cpu"
  fi
done
echo "  expect: 200 200 [200] 200 [200] 404 [302] [302/404] 206 [206], then 200 [200] 200 200 [302] [302] 404 404 404 [206] [206]"
echo
echo "=== NGINX SETUP COMPLETE ==="
echo "  point $PEAR_SERVER_NAME at this box, terminate TLS in front of it,"
echo "  then set PEAR_BASEURL=\"https://$PEAR_SERVER_NAME\" in updater.conf on the Mac."

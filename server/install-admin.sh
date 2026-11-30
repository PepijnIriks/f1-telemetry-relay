#!/usr/bin/env bash
# =====================================================================================================
#  F1 admin panel - web-01 and web-02 (App tier, Ubuntu 24.04 / 26.04)
#
#  Installs ONLY the admin panel of the infra team (admin/app.py): a read-only page that shows what comes in
#  from the simulator and where it is stored. The website of the dashboard group comes later, on port 3000;
#  this script does not touch that.
#
#    - service "f1-admin" (systemd) on port 3001, as its own user without a login shell
#    - reads the database with the account f1_monitor (statistics + SELECT, cannot change anything),
#      encrypted (sslmode=require); the password is asked once and kept in /etc/f1-admin/admin.env (chmod 600)
#    - firewall (ufw): port 3001 only from the DMZ (caddy-01), port 3000 already open for the website later,
#      SSH only via caddy-01 (ssh -J ubuntu@10.1.1.10 ubuntu@<this server>), the VPC VPN and the Mgmt tier;
#      fail2ban against SSH guessing
#
#  Run it from the repository folder on the web server:
#      sudo bash server/install-admin.sh
#  The f1_monitor password is on pg-01:   sudo bash install-educloud.sh --show
#  Run again after an update of the repository (keeps the password):   sudo bash server/install-admin.sh
#  Other password:                                                   sudo bash server/install-admin.sh --new-password
# =====================================================================================================
set -euo pipefail

DB_HOST="${DB_HOST:-10.10.2.20}"            # pg-01 in the App tier
DB_NAME="${DB_NAME:-f1}"
MONITOR="${MONITOR:-f1_monitor}"
PORT="${PORT:-3001}"
SITE_PORT="${SITE_PORT:-3000}"              # the website of the dashboard group (later)
DMZ_NET="${DMZ_NET:-10.10.1.0/24}"          # caddy-01
MGMT_NET="${MGMT_NET:-10.10.3.0/24}"        # mon-01
ADMIN_NET="${ADMIN_NET:-10.20.0.0/24}"      # VPC VPN clients (not used now, kept for later)
JUMP_HOST="${JUMP_HOST:-10.10.1.10}"        # caddy-01: admins come in via the Educloud VPN and jump from there
STORAGE_GB="${STORAGE_GB:-48}"              # disk of pg-01
APP_DIR=/opt/f1-admin
ENV_DIR=/etc/f1-admin
ENV_FILE=$ENV_DIR/admin.env
SVC_USER=f1admin

say() { printf '\n== %s\n' "$*"; }

[ "$(id -u)" = 0 ] || { echo "Run with sudo:  sudo bash $0"; exit 1; }
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for f in admin/app.py admin/index.html src/f1_format.py; do
    [ -f "$REPO/$f" ] || { echo "Missing $REPO/$f - run this from the repository folder (git clone / ZIP)."; exit 1; }
done

say "1/5  Packages (Python, aiohttp, psycopg2, firewall)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q python3 python3-aiohttp python3-psycopg2 postgresql-client ufw fail2ban

say "2/5  Program in $APP_DIR (user $SVC_USER)"
id -u "$SVC_USER" >/dev/null 2>&1 || useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$SVC_USER"
install -d -m 755 -o root -g root "$APP_DIR"
install -m 644 -o root -g root "$REPO/admin/app.py" "$REPO/admin/index.html" "$REPO/src/f1_format.py" "$APP_DIR/"

say "3/5  Database login ($MONITOR @ $DB_HOST)"
install -d -m 750 -o root -g "$SVC_USER" "$ENV_DIR"
if [ ! -f "$ENV_FILE" ] || [ "${1:-}" = "--new-password" ]; then
    echo "Password of $MONITOR (on pg-01: sudo bash install-educloud.sh --show). It is not shown while typing."
    read -r -s -p "Password: " PW; echo
    [ -n "$PW" ] || { echo "No password given."; exit 1; }
    case "$PW" in *[!0-9a-zA-Z]*) echo "Only letters and digits expected (the script on pg-01 only allows those)."; exit 1;; esac
    umask 077
    cat > "$ENV_FILE" <<EOF
# F1 admin panel - made by install-admin.sh. Contains a password: only root and $SVC_USER can read it.
F1_ADMIN_DB_URL=postgresql://$MONITOR:$PW@$DB_HOST:5432/$DB_NAME?sslmode=require
F1_STORAGE_GB=$STORAGE_GB
F1_ADMIN_PORT=$PORT
F1_ADMIN_HOST=0.0.0.0
EOF
    unset PW
fi
chown root:"$SVC_USER" "$ENV_FILE"
chmod 640 "$ENV_FILE"

say "4/5  Service f1-admin (port $PORT)"
cat > /etc/systemd/system/f1-admin.service <<EOF
[Unit]
Description=F1 admin panel (infra team, read-only)
After=network-online.target
Wants=network-online.target

[Service]
User=$SVC_USER
Group=$SVC_USER
EnvironmentFile=$ENV_FILE
WorkingDirectory=$APP_DIR
ExecStart=/usr/bin/python3 $APP_DIR/app.py
Restart=always
RestartSec=3
# hardening: the panel only needs to read its own files and talk to the network
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
CapabilityBoundingSet=
AmbientCapabilities=

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable f1-admin >/dev/null 2>&1
systemctl restart f1-admin

say "5/5  Firewall"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow from "$DMZ_NET" to any port "$PORT" proto tcp comment 'Admin panel via caddy-01' >/dev/null
ufw allow from "$DMZ_NET" to any port "$SITE_PORT" proto tcp comment 'Website via caddy-01 (later)' >/dev/null
ufw allow from "$JUMP_HOST" to any port 22 proto tcp comment 'Admins via caddy-01 (ssh -J)' >/dev/null
ufw allow from "$ADMIN_NET" to any port 22 proto tcp comment 'Admins via VPC VPN' >/dev/null
ufw allow from "$MGMT_NET" comment 'Mgmt tier (monitoring)' >/dev/null
ufw --force enable >/dev/null
systemctl enable --now fail2ban >/dev/null 2>&1 || true

say "Check"
ok=0
for _ in $(seq 1 15); do
    if curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then ok=1; break; fi
    sleep 1
done
if [ "$ok" = 1 ]; then
    echo "Panel runs:   $(curl -fsS "http://127.0.0.1:$PORT/health")"
    if curl -fsS "http://127.0.0.1:$PORT/api/overview" -o /tmp/f1-admin-check.json 2>/dev/null; then
        echo "Database:     reachable (f1_monitor login works)"
    else
        echo "Database:     NOT reachable - see:  sudo journalctl -u f1-admin -n 30"
        echo "              (pg-01: run install-educloud.sh again so f1_monitor may log in from the App tier)"
    fi
    rm -f /tmp/f1-admin-check.json
else
    echo "Panel does not start - see:  sudo journalctl -u f1-admin -n 30"
fi
echo "Firewall:     $(ufw status verbose 2>/dev/null | head -n 1)"
echo "Open in the browser (with the Educloud VPN):  https://10.1.1.10/admin/"

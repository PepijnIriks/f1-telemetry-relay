#!/usr/bin/env bash
# =====================================================================================================
#  F1 telemetry collector - database server pg-01 on Fontys Educloud (Ubuntu 24.04 / 26.04)
#
#  pg-01 sits in two networks (docs/EDUCLOUD.md):
#    - App tier of the VPC F1-VPC   10.10.2.20   (the dashboard group's website on web-01/02, monitoring)
#    - LAN                          10.1.1.20    (the game PC and the infra team, through the Educloud VPN
#                                                 on 145.220.72.237, VPN clients get 10.1.2.x)
#
#  Sets up, in one go and safe to run again:
#    - PostgreSQL (the version of Ubuntu itself) and, when available, TimescaleDB for compression
#    - database "f1" with the login "f1_relay" (long random password, made here) for the collector
#    - "f1_monitor": read-only + statistics, for the admin panel on web-01/02 and Grafana on mon-01 (docs/ADMIN.md)
#    - encrypted connections only (TLS), password login only (scram-sha-256), no remote superuser,
#      and every account only from its own network:
#          f1_relay    from the VPN clients (game PC)              RIG_NET
#          f1_reader   from the VPN clients and the App tier       RIG_NET, WEB_NET  (made with tools.bat > 7)
#          f1_monitor  from the App tier (admin panel) and Mgmt    WEB_NET, MGMT_NET
#    - firewall (ufw): PostgreSQL only from those networks, SSH only from the Educloud VPN (RIG_NET, the
#      admins), the VPC VPN (ADMIN_NET) and the Mgmt tier; fail2ban against SSH guessing
#    - a backup of the whole database every night (/var/backups/f1, the last 14 are kept); a copy goes to bk-01
#    - archive (server/f1_archive.py, docs/EDUCLOUD.md "bk-01"): packets of runs older than 30 days are written to
#      compressed files in /var/lib/f1-archive/outbox, the backup server bk-01 (10.10.3.30) fetches them and confirms,
#      then they are removed from the database. The website can bring a race back (f1_restore_requests).
#      Accounts: "f1archive" (SSH, can only READ the outbox, only from bk-01) and "f1_archiver" (database, from
#      bk-01 only: confirm copies and put packets back, nothing else)
#
#  Run it on pg-01 (as a user that may use sudo):
#      sudo bash install-educloud.sh
#      sudo bash install-educloud.sh --show              shows the logins again
#      sudo bash install-educloud.sh --new-password      new passwords for f1_relay AND f1_monitor
#      sudo bash install-educloud.sh --monitor-password  choose an own password for f1_monitor only
#      sudo bash install-educloud.sh --archive-key 'ssh-ed25519 AAAA...'   the key that install-backup.sh printed on bk-01
#  Keep fewer backups on pg-01 itself (once bk-01 has them):   sudo KEEP_DAYS=3 bash install-educloud.sh
#  Other networks/addresses: set them in front, e.g.  sudo RIG_NET=10.1.2.0/24 bash install-educloud.sh
# =====================================================================================================
set -euo pipefail

DB=f1
ROLE=f1_relay
MONITOR=f1_monitor
READER=f1_reader
ARCHIVER=f1_archiver
RIG_NET="${RIG_NET:-10.1.2.0/24}"          # Educloud VPN clients (VPN on 145.220.72.237): game PC, infra team
WEB_NET="${WEB_NET:-10.10.2.0/24}"         # App tier: web-01 / web-02
MGMT_NET="${MGMT_NET:-10.10.3.0/24}"       # Mgmt tier: mon-01 (Prometheus / Loki / Grafana)
ADMIN_NET="${ADMIN_NET:-10.20.0.0/24}"     # VPC VPN clients (VPN on 10.53.15.64): SSH for admins
BACKUP_HOST="${BACKUP_HOST:-10.10.3.30}"   # bk-01 (Mgmt tier): fetches the archive and the backups
ARCHIVE_DAYS="${ARCHIVE_DAYS:-30}"         # packets stay this many days in the database, then go to bk-01
LISTEN="${LISTEN:-localhost,10.10.2.20,10.1.1.20}"
RIG_HOST="${RIG_HOST:-10.1.1.20}"          # the address the game PC uses (pg-01 in LAN)
BACKUP_DIR=/var/backups/f1
LOGIN_FILE=/root/f1-database-login.txt
MONITOR_FILE=/root/f1-monitor-login.txt
ARCHIVER_FILE=/root/f1-archiver-login.txt
KEEP_DAYS="${KEEP_DAYS:-14}"
ARCHIVE_DIR=/var/lib/f1-archive
OUTBOX=$ARCHIVE_DIR/outbox
ARCHIVE_USER=f1archive
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

say()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[X] %s\033[0m\n' "$*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run this with sudo:  sudo bash $0"
[ -r /etc/os-release ] && . /etc/os-release
[ "${ID:-}" = "ubuntu" ] || warn "This script is made for Ubuntu (found: ${PRETTY_NAME:-unknown}); trying anyway."

show_logins() {
    for f in "$LOGIN_FILE" "$MONITOR_FILE" "$ARCHIVER_FILE"; do
        if [ -f "$f" ]; then
            echo; echo "================================================================================"
            cat "$f"
            echo "================================================================================"
        fi
    done
    [ -f "$LOGIN_FILE" ] || warn "No login saved yet: run the script without --show first."
}

if [ "${1:-}" = "--show" ]; then show_logins; exit 0; fi

# The SSH key of bk-01: it may only READ the archive outbox (rrsync -ro), only from bk-01, nothing else
# (no shell, no port forwarding). Printed by server/install-backup.sh on bk-01.
if [ "${1:-}" = "--archive-key" ]; then
    PUB="${2:-}"
    [[ "$PUB" =~ ^(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] \
        || die "That is not an SSH public key. Copy the whole line that install-backup.sh printed on bk-01."
    id -u "$ARCHIVE_USER" >/dev/null 2>&1 || die "Run  sudo bash install-educloud.sh  once first."
    RRSYNC="$(command -v rrsync || true)"
    [ -n "$RRSYNC" ] || RRSYNC=/usr/share/doc/rsync/scripts/rrsync
    [ -x "$RRSYNC" ] || die "rrsync not found (package rsync)."
    install -d -m 700 -o "$ARCHIVE_USER" -g "$ARCHIVE_USER" "$ARCHIVE_DIR/.ssh"
    KEYFILE="$ARCHIVE_DIR/.ssh/authorized_keys"
    KEYTYPE="${PUB%% *}"; REST="${PUB#* }"; KEYDATA="${REST%% *}"
    echo "restrict,from=\"$BACKUP_HOST\",command=\"$RRSYNC -ro $OUTBOX\" $KEYTYPE $KEYDATA bk-01" > "$KEYFILE"
    chown "$ARCHIVE_USER:$ARCHIVE_USER" "$KEYFILE"
    chmod 600 "$KEYFILE"
    echo "bk-01 ($BACKUP_HOST) may now read $OUTBOX (read-only). Test on bk-01:  sudo f1-backup-fetch"
    exit 0
fi

# Own password for f1_monitor (admin panel / Grafana), easier to type on a console. f1_relay does not change.
if [ "${1:-}" = "--monitor-password" ]; then
    echo "New password for $MONITOR: at least 16 letters/digits, nothing else. It is not shown while typing."
    read -r -s -p "Password: " MP; echo
    read -r -s -p "Again:    " MP2; echo
    [ "$MP" = "$MP2" ] || die "Not the same."
    [ "${#MP}" -ge 16 ] || die "Too short (at least 16)."
    case "$MP" in *[!0-9a-zA-Z]*) die "Only letters and digits.";; esac
    sudo -u postgres psql -qtA -v ON_ERROR_STOP=1 -c "ALTER ROLE $MONITOR WITH PASSWORD '$MP'" >/dev/null \
        || die "Could not change it (has the script run once on this server?)"
    umask 077
    cat > "$MONITOR_FILE" <<EOF
F1 database on pg-01 (changed $(date '+%Y-%m-%d %H:%M')) - login of the ADMIN PANEL (web-01/02) and Grafana

  Host:      10.10.2.20          (pg-01 in the App tier)
  Port:      5432
  Database:  $DB
  User:      $MONITOR
  Password:  $MP
  TLS/SSL:   require

Read only: it can see all F1 data and the server statistics, but change nothing (docs/ADMIN.md).
EOF
    unset MP MP2
    echo "Done. Now on web-01 and web-02:  sudo bash server/install-admin.sh --new-password  (same password)"
    exit 0
fi
NEW_PASSWORD=0
[ "${1:-}" = "--new-password" ] && NEW_PASSWORD=1

export DEBIAN_FRONTEND=noninteractive
pg_restart() { systemctl restart postgresql 2>/dev/null || pg_ctlcluster "$PG" main restart; }

# ----------------------------------------------------------------------------- 1. packages
say "1/9  Packages (PostgreSQL, firewall, fail2ban)"
apt-get update -q
apt-get install -y -q postgresql openssl ufw fail2ban curl gnupg lsb-release zstd rsync python3-psycopg2
PG="$(ls /etc/postgresql | sort -V | tail -n 1)"
CONF_DIR="/etc/postgresql/$PG/main"
[ -d "$CONF_DIR" ] || die "PostgreSQL configuration not found in $CONF_DIR"
echo "PostgreSQL $PG"

# TimescaleDB (compression of the raw packets) is optional: without it everything works, the data just takes
# more space. Its repository does not always support the newest Ubuntu yet; then it is skipped.
TIMESCALE=0
if ! dpkg -s "timescaledb-2-postgresql-$PG" >/dev/null 2>&1; then
    CODENAME="$(lsb_release -cs)"
    if curl -fsSL https://packagecloud.io/timescale/timescaledb/gpgkey -o /tmp/timescaledb.key 2>/dev/null; then
        gpg --dearmor --yes -o /etc/apt/trusted.gpg.d/timescaledb.gpg /tmp/timescaledb.key
        echo "deb https://packagecloud.io/timescale/timescaledb/ubuntu/ $CODENAME main" \
            > /etc/apt/sources.list.d/timescaledb.list
        if ! apt-get update -q >/dev/null 2>&1 || ! apt-get install -y -q "timescaledb-2-postgresql-$PG" >/dev/null 2>&1; then
            rm -f /etc/apt/sources.list.d/timescaledb.list
            apt-get update -q >/dev/null 2>&1 || true
            warn "TimescaleDB is not available for Ubuntu $CODENAME / PostgreSQL $PG; continuing without compression."
        fi
    fi
fi
dpkg -s "timescaledb-2-postgresql-$PG" >/dev/null 2>&1 && TIMESCALE=1

# ----------------------------------------------------------------------------- 2. TLS certificate
say "2/9  TLS certificate (all connections are encrypted)"
CERT="$CONF_DIR/f1-server.crt"
KEY="$CONF_DIR/f1-server.key"
if [ ! -f "$CERT" ]; then
    openssl req -x509 -nodes -newkey rsa:3072 -days 3650 -subj "/CN=pg-01" \
        -keyout "$KEY" -out "$CERT" 2>/dev/null
    chown postgres:postgres "$CERT" "$KEY"
    chmod 600 "$KEY"
fi

# ----------------------------------------------------------------------------- 3. PostgreSQL settings
say "3/9  PostgreSQL settings (listening on $LISTEN)"
PRELOAD=""
[ "$TIMESCALE" = 1 ] && PRELOAD="shared_preload_libraries = 'timescaledb'"
install -d -o postgres -g postgres "$CONF_DIR/conf.d"
cat > "$CONF_DIR/conf.d/f1.conf" <<EOF
# Made by install-educloud.sh (F1 telemetry collector). Changes here are overwritten when it runs again.
ssl = on
ssl_cert_file = '$CERT'
ssl_key_file = '$KEY'
ssl_min_protocol_version = 'TLSv1.2'
password_encryption = 'scram-sha-256'
max_connections = 100
log_connections = on
log_disconnections = on
$PRELOAD
EOF
# listen_addresses with ALTER SYSTEM (postgresql.auto.conf wins over every other file)
sudo -u postgres psql -qtA -c "ALTER SYSTEM SET listen_addresses = '$LISTEN'" >/dev/null

# Who may log in from outside: only the F1 accounts, only to the f1 database, only encrypted, only with a
# password, and each only from its own network. The superuser "postgres" only works on pg-01 itself.
# The block between the markers is written again every run; older F1 lines (also the ones made by hand,
# and the old "everyone from everywhere" lines of v1.3) are removed first.
HBA="$CONF_DIR/pg_hba.conf"
cp -n "$HBA" "$HBA.before-f1" 2>/dev/null || true
python3 - "$HBA" <<'PY'
import re, sys
path = sys.argv[1]
out, mode = [], None
for line in open(path).read().splitlines():
    s = line.strip()
    if s.startswith("# ---- F1 BEGIN"):
        mode = "block"                                     # our own block of an earlier run
        continue
    if mode == "block":
        if s.startswith("# ---- F1 END"):
            mode = None
        continue
    if s.startswith("# ---- F1 telemetry relay"):
        mode = "old"                                       # the block of v1.3 (everyone from everywhere)
        continue
    if mode == "old":
        if s.startswith(("hostssl", "hostnossl")):
            continue
        mode = None
    if re.match(r"^host(ssl)?\s+f1\s+f1_(relay|reader|readonly|monitor|archiver)\b", s):
        continue                                           # F1 lines made by hand
    out.append(line)
while out and out[-1].strip() == "":
    out.pop()
open(path, "w").write("\n".join(out) + "\n")
PY
cat >> "$HBA" <<EOF

# ---- F1 BEGIN (install-educloud.sh: written again every run, change the networks in the script)
hostnossl all  all          0.0.0.0/0     reject
hostnossl all  all          ::/0          reject
hostssl   $DB   $ROLE      $RIG_NET   scram-sha-256
hostssl   $DB   $READER     $RIG_NET   scram-sha-256
hostssl   $DB   $READER     $WEB_NET  scram-sha-256
hostssl   $DB   $MONITOR    $MGMT_NET  scram-sha-256
hostssl   $DB   $MONITOR    $WEB_NET   scram-sha-256
hostssl   $DB   $ARCHIVER   $BACKUP_HOST/32   scram-sha-256
# ---- F1 END
EOF

systemctl enable postgresql >/dev/null 2>&1 || true
pg_restart
for _ in $(seq 1 30); do
    sudo -u postgres pg_isready -q && break
    sleep 1
done
sudo -u postgres pg_isready -q || die "PostgreSQL did not start: see  sudo journalctl -u postgresql@$PG-main"

# ----------------------------------------------------------------------------- 4. database and logins
say "4/9  Database '$DB', login '$ROLE' (collector) and '$MONITOR' (admin dashboard)"
psql_su() { sudo -u postgres psql -v ON_ERROR_STOP=1 -qtA "$@"; }

ROLE_EXISTS="$(psql_su -c "SELECT 1 FROM pg_roles WHERE rolname = '$ROLE'")"
PASSWORD=""
if [ -z "$ROLE_EXISTS" ] || [ "$NEW_PASSWORD" = 1 ] || [ ! -f "$LOGIN_FILE" ]; then
    PASSWORD="$(openssl rand -hex 24)"          # 48 characters, only 0-9 and a-f: safe in a URL
fi
if [ -z "$ROLE_EXISTS" ]; then
    # CREATEROLE: the collector's tools can make the read-only account for the dashboard group (tools.bat > 7)
    psql_su -c "CREATE ROLE $ROLE WITH LOGIN CREATEROLE PASSWORD '$PASSWORD'"
elif [ -n "$PASSWORD" ]; then
    psql_su -c "ALTER ROLE $ROLE WITH LOGIN CREATEROLE PASSWORD '$PASSWORD'"
else
    psql_su -c "ALTER ROLE $ROLE WITH LOGIN CREATEROLE"
fi
if [ -z "$(psql_su -c "SELECT 1 FROM pg_database WHERE datname = '$DB'")" ]; then
    psql_su -c "CREATE DATABASE $DB OWNER $ROLE"
fi
psql_su -c "ALTER DATABASE $DB OWNER TO $ROLE"
psql_su -d "$DB" -c "ALTER SCHEMA public OWNER TO $ROLE"
# May read server settings (e.g. whether TimescaleDB is loaded), but not change them
psql_su -c "GRANT pg_read_all_settings TO $ROLE"
if [ "$TIMESCALE" = 1 ]; then
    # Needs the superuser once; after this the collector can make compressed tables itself
    psql_su -d "$DB" -c "CREATE EXTENSION IF NOT EXISTS timescaledb" \
        && psql_su -d "$DB" -c "ALTER EXTENSION timescaledb UPDATE" >/dev/null 2>&1 || true
fi

# f1_monitor: may read everything in f1 and the server statistics (who is connected, rows per table, sizes),
# but can never change or delete anything. Used by the admin dashboard in Grafana on mon-01.
MON_PASSWORD=""
if [ -z "$(psql_su -c "SELECT 1 FROM pg_roles WHERE rolname = '$MONITOR'")" ]; then
    MON_PASSWORD="$(openssl rand -hex 24)"
    psql_su -c "CREATE ROLE $MONITOR WITH LOGIN PASSWORD '$MON_PASSWORD'"
elif [ "$NEW_PASSWORD" = 1 ] || [ ! -f "$MONITOR_FILE" ]; then
    MON_PASSWORD="$(openssl rand -hex 24)"
    psql_su -c "ALTER ROLE $MONITOR WITH LOGIN PASSWORD '$MON_PASSWORD'"
fi
psql_su -c "GRANT pg_monitor TO $MONITOR"
psql_su -c "GRANT CONNECT ON DATABASE $DB TO $MONITOR"
psql_su -d "$DB" -c "GRANT USAGE ON SCHEMA public TO $MONITOR"
psql_su -d "$DB" -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO $MONITOR"
psql_su -d "$DB" -c "ALTER DEFAULT PRIVILEGES FOR ROLE $ROLE IN SCHEMA public GRANT SELECT ON TABLES TO $MONITOR"
psql_su -d "$DB" -c "REVOKE CREATE ON SCHEMA public FROM $MONITOR"

umask 077
if [ -n "$PASSWORD" ]; then
    cat > "$LOGIN_FILE" <<EOF
F1 database on pg-01 (made $(date '+%Y-%m-%d %H:%M')) - login of the COLLECTOR on the game PC

  Host:      $RIG_HOST          (pg-01 in LAN: only through the Educloud VPN, F1-EduCloud-LAN)
  Port:      5432
  Database:  $DB
  User:      $ROLE
  Password:  $PASSWORD

Login line for the collector (start.bat asks for it the first time, or tools.bat > 6):

  postgresql://$ROLE:$PASSWORD@$RIG_HOST:5432/$DB?sslmode=require

Keep this secret: never put it in GitHub, a chat or an e-mail. Shown again with:
  sudo bash install-educloud.sh --show
EOF
fi
if [ -n "$MON_PASSWORD" ]; then
    cat > "$MONITOR_FILE" <<EOF
F1 database on pg-01 (made $(date '+%Y-%m-%d %H:%M')) - login of the ADMIN DASHBOARD (Grafana on mon-01)

  Host:      10.10.2.20          (pg-01 in the App tier, reached from the Mgmt tier)
  Port:      5432
  Database:  $DB
  User:      $MONITOR
  Password:  $MON_PASSWORD
  TLS/SSL:   require

Read only: it can see all F1 data and the server statistics, but change nothing (docs/ADMIN.md).
EOF
fi
chmod 600 "$LOGIN_FILE" "$MONITOR_FILE" 2>/dev/null || true
umask 022

# ----------------------------------------------------------------------------- 5. firewall
say "5/9  Firewall: PostgreSQL and SSH only from the F1 networks"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
# Rules of older versions that let everyone in
ufw --force delete allow 5432/tcp >/dev/null 2>&1 || true
ufw --force delete allow OpenSSH >/dev/null 2>&1 || true
ufw allow from "$RIG_NET" to any port 5432 proto tcp comment 'F1 rig via VPN' >/dev/null
ufw allow from "$WEB_NET" to any port 5432 proto tcp comment 'Web tier' >/dev/null
ufw allow from "$MGMT_NET" comment 'Mgmt tier' >/dev/null
ufw --force delete allow from "$RIG_NET" to any port 22 proto tcp >/dev/null 2>&1 || true
ufw allow from "$RIG_NET" to any port 22 proto tcp comment 'Admins via Educloud VPN' >/dev/null
ufw allow from "$ADMIN_NET" to any port 22 proto tcp comment 'Admins via VPC VPN' >/dev/null
ufw --force enable >/dev/null
systemctl enable --now fail2ban >/dev/null 2>&1 || true

# ----------------------------------------------------------------------------- 6. nightly backup
say "6/9  Nightly backup to $BACKUP_DIR (last $KEEP_DAYS kept)"
install -d -m 700 -o postgres -g postgres "$BACKUP_DIR"
cat > /usr/local/bin/f1-backup <<EOF
#!/usr/bin/env bash
# Backup of the F1 database (made by install-educloud.sh). Run by hand:  sudo f1-backup
set -euo pipefail
FILE="$BACKUP_DIR/f1-\$(date +%Y-%m-%d_%H%M).dump"
START=\$(date +%s)
# one line in f1_backup_log for the admin panel (only when the table exists; never stops the backup)
note() {
    # psql only fills in :'variables' in SQL it reads, not in -c, so the SQL goes in through stdin
    printf '%s\n' "INSERT INTO f1_backup_log (host, job, ok, duration_s, bytes, message) SELECT 'pg-01', 'dump', :'ok'::boolean, :'dur'::real, NULLIF(:'size', '')::bigint, :'msg' WHERE to_regclass('f1_backup_log') IS NOT NULL;" \
        | sudo -u postgres psql -qd $DB -v ok="\$1" -v dur="\$((\$(date +%s) - START))" -v size="\$2" -v msg="\$3" >/dev/null 2>&1 || true
}
trap 'note false "" "pg_dump failed"' ERR
sudo -u postgres pg_dump --format=custom --file="\$FILE" $DB
note true "\$(stat -c %s "\$FILE")" "\$(basename "\$FILE")"
find "$BACKUP_DIR" -name 'f1-*.dump' -mtime +$KEEP_DAYS -delete
# a copy for bk-01 (it fetches it at 05:00 and keeps it there); only the last 3 stay in the outbox
if [ -d "$OUTBOX/dumps" ]; then
    install -m 640 -o postgres -g $ARCHIVE_USER "\$FILE" "$OUTBOX/dumps/"
    find "$OUTBOX/dumps" -name 'f1-*.dump' -mtime +3 -delete
fi
echo "Backup: \$FILE (\$(du -h "\$FILE" | cut -f1))"
EOF
chmod 755 /usr/local/bin/f1-backup
cat > /etc/cron.d/f1-backup <<EOF
# Every night at 04:15: backup of the F1 database (install-educloud.sh)
15 4 * * * root /usr/local/bin/f1-backup >> /var/log/f1-backup.log 2>&1
EOF
chmod 644 /etc/cron.d/f1-backup

# ----------------------------------------------------------------------------- 7. archive (bk-01)
say "7/9  Archive: packets older than $ARCHIVE_DAYS days go compressed to bk-01 ($BACKUP_HOST)"
if [ ! -f "$SCRIPT_DIR/f1_archive.py" ]; then
    warn "f1_archive.py is not next to this script ($SCRIPT_DIR): archive skipped. Run it from the repository folder."
else
    # SSH account for bk-01: no password, can only use rrsync -ro on the outbox (key added with --archive-key)
    id -u "$ARCHIVE_USER" >/dev/null 2>&1 \
        || useradd --system --home-dir "$ARCHIVE_DIR" --no-create-home --shell /bin/sh "$ARCHIVE_USER"
    passwd -l "$ARCHIVE_USER" >/dev/null 2>&1 || true
    install -d -m 755 -o root -g root "$ARCHIVE_DIR"
    # the outbox: postgres writes, group f1archive (bk-01) may only read; setgid keeps the group on new files
    for d in "$OUTBOX" "$OUTBOX/runs" "$OUTBOX/dumps"; do
        install -d -m 2750 -o postgres -g "$ARCHIVE_USER" "$d"
    done
    usermod -a -G "$ARCHIVE_USER" postgres

    install -d -m 755 /usr/local/lib/f1
    install -m 755 "$SCRIPT_DIR/f1_archive.py" /usr/local/lib/f1/f1_archive.py
    cat > /usr/local/bin/f1-archive <<EOF
#!/usr/bin/env bash
# Archive of old race data (made by install-educloud.sh). sudo f1-archive [--status | --dry-run | --setup]
cd /tmp
exec runuser -u postgres -- env ARCHIVE_DAYS=$ARCHIVE_DAYS ARCHIVE_OUTBOX=$OUTBOX ARCHIVE_GROUP=$ARCHIVE_USER \
    python3 /usr/local/lib/f1/f1_archive.py "\$@"
EOF
    chmod 755 /usr/local/bin/f1-archive

    # f1_archiver: the database login of bk-01 (only from bk-01; rights are set by f1-archive --setup)
    ARCH_PASSWORD=""
    if [ -z "$(psql_su -c "SELECT 1 FROM pg_roles WHERE rolname = '$ARCHIVER'")" ]; then
        ARCH_PASSWORD="$(openssl rand -hex 24)"
        psql_su -c "CREATE ROLE $ARCHIVER WITH LOGIN PASSWORD '$ARCH_PASSWORD'"
    elif [ "$NEW_PASSWORD" = 1 ] || [ ! -f "$ARCHIVER_FILE" ]; then
        ARCH_PASSWORD="$(openssl rand -hex 24)"
        psql_su -c "ALTER ROLE $ARCHIVER WITH LOGIN PASSWORD '$ARCH_PASSWORD'"
    fi
    if [ -n "$ARCH_PASSWORD" ]; then
        umask 077
        cat > "$ARCHIVER_FILE" <<EOF
F1 database on pg-01 (made $(date '+%Y-%m-%d %H:%M')) - login of the BACKUP SERVER bk-01

  Host:      10.10.2.20          (pg-01 in the App tier, only from bk-01 $BACKUP_HOST)
  Database:  $DB
  User:      $ARCHIVER
  Password:  $ARCH_PASSWORD

On bk-01, install-backup.sh asks for this password. It can only confirm archive files and put archived
races back for the website; it cannot read or delete race data.
EOF
        chmod 600 "$ARCHIVER_FILE"
        umask 022
    fi

    f1-archive --setup

    cat > /etc/systemd/system/f1-archive.service <<EOF
[Unit]
Description=F1: archive races older than $ARCHIVE_DAYS days for bk-01, remove the ones bk-01 has confirmed
After=postgresql.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/f1-archive
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
EOF
    cat > /etc/systemd/system/f1-archive.timer <<EOF
[Unit]
Description=F1: archive old races every night at 03:30

[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now f1-archive.timer >/dev/null
    if [ -s "$ARCHIVE_DIR/.ssh/authorized_keys" ]; then
        echo "bk-01 key: present"
    else
        warn "bk-01 can not fetch yet: run server/install-backup.sh on bk-01, then here the --archive-key command it prints."
    fi
fi

# ----------------------------------------------------------------------------- 7. network check
say "8/9  Network check"
if ip route get "${RIG_NET%/*}" 2>/dev/null | grep -q "via 10.1.1.1"; then
    echo "Route to the VPN clients ($RIG_NET) goes through LAN (10.1.1.1): OK"
else
    warn "Answers to the VPN clients ($RIG_NET) don't go through LAN. Add the route in netplan"
    warn "(docs/EDUCLOUD.md, 'pg-01'), otherwise the game PC can't reach the database."
fi

# ----------------------------------------------------------------------------- 8. check
say "9/9  Check"
TS_TEXT="no (works without, data is not compressed)"
[ "$TIMESCALE" = 1 ] && TS_TEXT="$(psql_su -d "$DB" -c "SELECT 'yes, version ' || extversion FROM pg_extension WHERE extname = 'timescaledb'")"
echo "PostgreSQL:   $(psql_su -c 'SHOW server_version')"
echo "Listening on: $(psql_su -c 'SHOW listen_addresses')"
echo "TimescaleDB:  ${TS_TEXT:-no}"
echo "TLS:          $(psql_su -c 'SHOW ssl')"
if [ -x /usr/local/bin/f1-archive ]; then
    echo "Archive:      after $ARCHIVE_DAYS days to bk-01 ($BACKUP_HOST), timer $(systemctl is-enabled f1-archive.timer 2>/dev/null || echo off)"
fi
echo "Disk free:    $(df -h --output=avail /var/lib/postgresql | tail -n 1 | tr -d ' ')"
echo "Firewall:     $(ufw status | head -n 1)"

if [ -n "$PASSWORD" ] || [ -n "$MON_PASSWORD" ] || [ -n "${ARCH_PASSWORD:-}" ]; then
    show_logins
    echo
    echo "Next: on the game PC, double-click start.bat (or tools.bat > 6) and paste the collector's"
    echo "login line when it asks for it. Give the f1_monitor login to whoever sets up Grafana on mon-01."
    echo "The f1_archiver password is for bk-01: server/install-backup.sh asks for it."
else
    echo
    echo "Everything was already set up; the passwords did not change. Show the logins with:"
    echo "  sudo bash $0 --show"
fi

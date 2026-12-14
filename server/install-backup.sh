#!/usr/bin/env bash
# =====================================================================================================
#  F1 backup server bk-01 - Mgmt tier of F1-VPC, 10.10.3.30 (Ubuntu 24.04 / 26.04)
#
#  Keeps, outside pg-01:
#    - every race older than 30 days, compressed (zstd), forever: pg-01 removes the packets from the database
#      only after bk-01 has checked its copy. The website can bring a race back (f1_restore_requests).
#    - the nightly database dumps of pg-01: 14 daily + 8 weekly
#
#  bk-01 PULLS: it logs in on pg-01 with an SSH key that can only read the folder /var/lib/f1-archive/outbox
#  (rrsync -ro). pg-01 has no way into bk-01, so a broken-into pg-01 cannot delete the backups.
#
#  Sets up, safe to run again:
#    - the data disk (the extra Educloud volume) as /srv/f1-archive (formatted ONLY when it is empty)
#    - the program in /usr/local/lib/f1 with the commands f1-backup-fetch / f1-backup-restore / f1-backup-status
#    - the database login f1_archiver (asked once, kept in /etc/f1-backup/backup.env, chmod 600)
#    - an SSH key for pg-01 (/etc/f1-backup/id_ed25519); prints the command to run on pg-01
#    - timers: fetch every night at 05:00, restore requests every minute
#    - firewall (ufw): only SSH, only from caddy-01 (jump host for admins) and the Mgmt tier; fail2ban
#
#  Run it from the repository folder on bk-01:
#      sudo bash server/install-backup.sh
#      sudo bash server/install-backup.sh --new-password     other f1_archiver password
#  The f1_archiver password is on pg-01:   sudo bash install-educloud.sh --show
# =====================================================================================================
set -euo pipefail

PG_HOST="${PG_HOST:-10.10.2.20}"            # pg-01 in the App tier
MOUNT="${MOUNT:-/srv/f1-archive}"
DATA_DISK="${DATA_DISK:-}"                  # e.g. /dev/vdb; empty = find the empty extra disk by itself
JUMP_HOST="${JUMP_HOST:-10.10.1.10}"        # caddy-01: admins come in via the Educloud VPN and jump from there
MGMT_NET="${MGMT_NET:-10.10.3.0/24}"        # mon-01
RIG_NET="${RIG_NET:-10.1.2.0/24}"           # Educloud VPN clients (only if a route to the VPC is ever added)
CONF_DIR=/etc/f1-backup
ENV_FILE=$CONF_DIR/backup.env
KEY=$CONF_DIR/id_ed25519
LIB=/usr/local/lib/f1

say()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[X] %s\033[0m\n' "$*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run this with sudo:  sudo bash $0"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -f "$REPO/server/f1_backup.py" ] || die "Missing $REPO/server/f1_backup.py - run this from the repository folder."

# ----------------------------------------------------------------------------- 1. packages
say "1/7  Packages (Python, psycopg2, rsync, zstd, firewall)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q python3 python3-psycopg2 rsync zstd openssh-client e2fsprogs ufw fail2ban

# ----------------------------------------------------------------------------- 2. data disk
say "2/7  Data disk on $MOUNT"
if findmnt -rno TARGET "$MOUNT" >/dev/null 2>&1; then
    echo "Already mounted: $(findmnt -rno SOURCE "$MOUNT")"
else
    if [ -z "$DATA_DISK" ]; then
        LABELED="$(blkid -L f1-archive 2>/dev/null || true)"
        if [ -n "$LABELED" ]; then
            DATA_DISK="$LABELED"
        else
            ROOT_SRC="$(findmnt -rno SOURCE /)"
            ROOT_DISK="/dev/$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n 1)"
            FOUND=()
            for d in $(lsblk -dnpo NAME,TYPE | awk '$2 == "disk" {print $1}'); do
                [ "$d" = "$ROOT_DISK" ] && continue
                [ "$(lsblk -no NAME "$d" | wc -l)" -eq 1 ] || continue        # has partitions: not ours
                [ -z "$(blkid -o value -s TYPE "$d" 2>/dev/null)" ] || continue # has a file system: not ours
                FOUND+=("$d")
            done
            [ "${#FOUND[@]}" -eq 1 ] || die "Found ${#FOUND[@]} empty extra disks (${FOUND[*]:-none}). Attach ONE volume in Educloud, or say which: sudo DATA_DISK=/dev/vdb bash $0"
            DATA_DISK="${FOUND[0]}"
        fi
    fi
    [ -b "$DATA_DISK" ] || die "$DATA_DISK is not a disk"
    if [ -z "$(blkid -o value -s TYPE "$DATA_DISK" 2>/dev/null)" ]; then
        echo "Formatting the empty disk $DATA_DISK ($(lsblk -dno SIZE "$DATA_DISK")) as ext4, label f1-archive"
        mkfs.ext4 -q -L f1-archive -m 1 "$DATA_DISK"
    fi
    UUID="$(blkid -o value -s UUID "$DATA_DISK")"
    install -d -m 755 "$MOUNT"
    grep -q "$UUID" /etc/fstab || echo "UUID=$UUID $MOUNT ext4 defaults,nofail,noatime 0 2" >> /etc/fstab
    systemctl daemon-reload
    mount "$MOUNT"
fi
install -d -m 750 "$MOUNT/runs" "$MOUNT/dumps" "$MOUNT/dumps/daily" "$MOUNT/dumps/weekly"
echo "Free: $(df -h --output=avail "$MOUNT" | tail -n 1 | tr -d ' ')"

# ----------------------------------------------------------------------------- 3. program
say "3/7  Program in $LIB"
install -d -m 755 "$LIB"
install -m 755 "$REPO/server/f1_backup.py" "$LIB/f1_backup.py"
for a in fetch restore status; do
    cat > "/usr/local/bin/f1-backup-$a" <<EOF
#!/usr/bin/env bash
# made by install-backup.sh
set -a; . $ENV_FILE; set +a
exec python3 $LIB/f1_backup.py $a "\$@"
EOF
    chmod 755 "/usr/local/bin/f1-backup-$a"
done

# ----------------------------------------------------------------------------- 4. database login
say "4/7  Database login (f1_archiver @ $PG_HOST)"
install -d -m 700 "$CONF_DIR"
if [ ! -f "$ENV_FILE" ] || [ "${1:-}" = "--new-password" ]; then
    echo "Password of f1_archiver (on pg-01: sudo bash install-educloud.sh --show). It is not shown while typing."
    read -r -s -p "Password: " PW; echo
    [ -n "$PW" ] || die "Empty password."
    umask 077
    cat > "$ENV_FILE" <<EOF
# bk-01 settings (install-backup.sh). Only root can read this file.
PG_HOST=$PG_HOST
BACKUP_ROOT=$MOUNT
DB_USER=f1_archiver
DB_PASSWORD=$PW
EOF
    umask 022
    unset PW
fi
chmod 600 "$ENV_FILE"

# ----------------------------------------------------------------------------- 5. SSH key for pg-01
say "5/7  SSH key for pg-01"
if [ ! -f "$KEY" ]; then
    ssh-keygen -q -t ed25519 -N "" -C "bk-01 f1 archive" -f "$KEY"
fi
touch "$CONF_DIR/known_hosts"
chmod 600 "$KEY" "$CONF_DIR/known_hosts"

# ----------------------------------------------------------------------------- 6. timers
say "6/7  Timers (fetch 05:00 every night, restore requests every minute)"
cat > /etc/systemd/system/f1-backup-fetch.service <<EOF
[Unit]
Description=F1: fetch race archive and database dumps from pg-01
After=network-online.target
Wants=network-online.target
RequiresMountsFor=$MOUNT

[Service]
Type=oneshot
ExecStart=/usr/local/bin/f1-backup-fetch
Nice=10
IOSchedulingClass=idle
EOF
cat > /etc/systemd/system/f1-backup-fetch.timer <<EOF
[Unit]
Description=F1: fetch from pg-01 every night

[Timer]
OnCalendar=*-*-* 05:00:00
RandomizedDelaySec=300
Persistent=true

[Install]
WantedBy=timers.target
EOF
cat > /etc/systemd/system/f1-backup-restore.service <<EOF
[Unit]
Description=F1: put archived races back in the database when the website asks
After=network-online.target
RequiresMountsFor=$MOUNT

[Service]
Type=oneshot
ExecStart=/usr/local/bin/f1-backup-restore
EOF
cat > /etc/systemd/system/f1-backup-restore.timer <<EOF
[Unit]
Description=F1: check for restore requests every minute

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now f1-backup-fetch.timer f1-backup-restore.timer >/dev/null

# ----------------------------------------------------------------------------- 7. firewall
say "7/7  Firewall: only SSH, only from caddy-01 and the Mgmt tier"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow from "$JUMP_HOST" to any port 22 proto tcp comment 'Admins via caddy-01' >/dev/null
ufw allow from "$MGMT_NET" to any port 22 proto tcp comment 'Mgmt tier' >/dev/null
ufw allow from "$RIG_NET" to any port 22 proto tcp comment 'Admins via Educloud VPN' >/dev/null
ufw --force enable >/dev/null
systemctl enable --now fail2ban >/dev/null 2>&1 || true

# ----------------------------------------------------------------------------- check
echo
echo "================================================================================"
echo " Last step, on pg-01 (once): let this key read the archive outbox. Run there:"
echo
echo "   sudo bash install-educloud.sh --archive-key '$(cat "$KEY.pub")'"
echo
echo " Then test here, on bk-01:   sudo f1-backup-fetch     and   sudo f1-backup-status"
echo "================================================================================"
if f1-backup-status >/tmp/f1-backup-status.txt 2>&1; then
    cat /tmp/f1-backup-status.txt
fi
rm -f /tmp/f1-backup-status.txt

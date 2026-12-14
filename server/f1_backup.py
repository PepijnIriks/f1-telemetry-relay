#!/usr/bin/env python3
"""
Backup server bk-01 (installed by server/install-backup.sh).

bk-01 PULLS from pg-01; pg-01 can never reach bk-01. If pg-01 were ever broken into, the copies here stay safe.

    f1-backup-fetch     (timer, every night at 05:00, after the export at 03:30 and the dump at 04:15)
        - fetches the compressed race files and the nightly database dumps from pg-01 (rsync over SSH, with an
          account that can only READ the outbox folder on pg-01)
        - checks every race file (zstd test + sha256, compared with the database) and only then tells pg-01
          "I have it" (f1_archive.confirmed_at); pg-01 deletes the packets from the database the night after
        - makes the race files unchangeable (chattr +i): they are kept forever
        - keeps the database dumps: every day for DAILY_DAYS (14) days, and one per week for WEEKS (8) weeks

    f1-backup-restore   (timer, every minute)
        - the website asks for an archived race in f1_restore_requests; this puts its packets back in
          f1_telemetry_restored on pg-01 (pg-01 removes them again after 7 days; the file here stays)

    f1-backup-status    what is here, how much space is left, open requests
"""
import argparse
import datetime as dt
import glob
import hashlib
import json
import os
import shutil
import subprocess
import sys

ROOT = os.environ.get("BACKUP_ROOT", "/srv/f1-archive")
RUNS = os.path.join(ROOT, "runs")
DAILY = os.path.join(ROOT, "dumps", "daily")
WEEKLY = os.path.join(ROOT, "dumps", "weekly")
PG_HOST = os.environ.get("PG_HOST", "10.10.2.20")
SSH_USER = os.environ.get("SSH_USER", "f1archive")
SSH_KEY = os.environ.get("SSH_KEY", "/etc/f1-backup/id_ed25519")
KNOWN_HOSTS = os.environ.get("KNOWN_HOSTS", "/etc/f1-backup/known_hosts")
DB_NAME = os.environ.get("DB_NAME", "f1")
DB_PORT = int(os.environ.get("DB_PORT", "5432"))
DB_USER = os.environ.get("DB_USER", "f1_archiver")
DB_PASSWORD = os.environ.get("DB_PASSWORD", "")
DB_SSLMODE = os.environ.get("DB_SSLMODE", "require")
DAILY_DAYS = int(os.environ.get("DAILY_DAYS", "14"))
WEEKS = int(os.environ.get("WEEKS", "8"))
IMMUTABLE = os.environ.get("IMMUTABLE", "1") == "1"

COLS = "id, received_at, driver, session_uid, packet_id, frame, session_time, player_idx, payload, run_id"


def log(*a):
    print(dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


def db():
    import psycopg2
    return psycopg2.connect(host=PG_HOST, port=DB_PORT, dbname=DB_NAME, user=DB_USER, password=DB_PASSWORD,
                            sslmode=DB_SSLMODE, connect_timeout=15, application_name="bk-01")


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def chattr(flag, *paths):
    if IMMUTABLE:
        subprocess.run(["chattr", flag, *paths], check=False, stderr=subprocess.DEVNULL)


def rsync(remote, local):
    """Copies new files from pg-01 (the SSH key may only read the outbox there)."""
    os.makedirs(local, exist_ok=True)
    ssh = (f"ssh -i {SSH_KEY} -o BatchMode=yes -o IdentitiesOnly=yes -o UserKnownHostsFile={KNOWN_HOSTS} "
           f"-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15")
    cmd = ["rsync", "-rt", "--ignore-existing", "--exclude=*.tmp", "--partial-dir=.rsync-partial",
           "--chmod=F640,D750", "-e", ssh, f"{SSH_USER}@{PG_HOST}:{remote}", local + "/"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode not in (0, 24):              # 24 = a file vanished on pg-01 while copying: fine
        raise RuntimeError(f"rsync {remote}: {(r.stderr or r.stdout).strip()[:300]}")


# ------------------------------------------------------------------------------------------------ fetch
def verify_runs(conn):
    """Checks every fetched race file that is not confirmed yet, and confirms the good ones to pg-01."""
    ok = bad = 0
    for jpath in sorted(glob.glob(os.path.join(RUNS, "*.json"))):
        zpath = jpath[:-5] + ".zst"
        mark = jpath[:-5] + ".confirmed"
        if os.path.exists(mark):
            continue
        try:
            meta = json.load(open(jpath))
        except (OSError, ValueError) as e:
            log(f"[!] {os.path.basename(jpath)}: unreadable ({e}); fetched again next time")
            os.remove(jpath)
            continue
        if not os.path.exists(zpath):
            continue                              # the file itself comes next time
        with conn, conn.cursor() as cur:
            cur.execute("SELECT sha256, rows, confirmed_at FROM f1_archive WHERE run_id = %s AND part = %s",
                        (meta["run_id"], meta["part"]))
            row = cur.fetchone()
        problem = None
        if not row:
            problem = "not known in f1_archive on pg-01"
        elif row[0] != meta["sha256"]:
            problem = "sha256 in the .json differs from the database"
        elif sha256_of(zpath) != row[0]:
            problem = "file damaged (sha256 does not match)"
        elif subprocess.run(["zstd", "-t", "-q", zpath]).returncode != 0:
            problem = "file damaged (zstd test failed)"
        if problem:
            bad += 1
            log(f"[X] {meta['file']}: {problem}; removed here, fetched again next time")
            for p in (zpath, jpath):
                chattr("-i", p)
                os.remove(p)
            continue
        if row[2] is None:
            with conn, conn.cursor() as cur:
                cur.execute("""UPDATE f1_archive SET confirmed_at = now()
                               WHERE run_id = %s AND part = %s AND sha256 = %s AND confirmed_at IS NULL""",
                            (meta["run_id"], meta["part"], row[0]))
        open(mark, "w").close()
        chattr("+i", zpath, jpath)
        ok += 1
        log(f"{meta['file']}: {meta['rows']:,} packets, OK -> pg-01 may remove them from the database")
    return ok, bad


def keep_dumps():
    """Daily dumps for DAILY_DAYS days; the newest dump of every week (Sunday) for WEEKS weeks."""
    os.makedirs(WEEKLY, exist_ok=True)
    now = dt.datetime.now().timestamp()
    dumps = sorted(glob.glob(os.path.join(DAILY, "f1-*.dump")))
    for d in dumps:
        day = dt.date.fromtimestamp(os.path.getmtime(d))
        if day.weekday() == 6:
            target = os.path.join(WEEKLY, os.path.basename(d))
            if not os.path.exists(target):
                os.link(d, target)
    for d in dumps:
        if now - os.path.getmtime(d) > DAILY_DAYS * 86400:
            os.remove(d)
    weekly = sorted(glob.glob(os.path.join(WEEKLY, "f1-*.dump")), key=os.path.getmtime)
    for d in weekly[:-WEEKS] if len(weekly) > WEEKS else []:
        os.remove(d)


def dump_list(folder):
    out = []
    for d in sorted(glob.glob(os.path.join(folder, "f1-*.dump")), key=os.path.getmtime, reverse=True):
        st = os.stat(d)
        out.append({"name": os.path.basename(d), "bytes": st.st_size, "time": st.st_mtime})
    return out


def note(ok, started, message, details=None):
    """One line in f1_backup_log on pg-01 (admin panel). bk-01 may only INSERT there."""
    try:
        conn = db()
        with conn, conn.cursor() as cur:
            cur.execute("""INSERT INTO f1_backup_log (host, job, ok, duration_s, bytes, message, details)
                           VALUES ('bk-01', 'fetch', %s, %s, %s, %s, %s)""",
                        (ok, round(dt.datetime.now().timestamp() - started, 1), du(ROOT), message,
                         json.dumps(details) if details else None))
        conn.close()
    except Exception as e:
        log(f"[!] could not write f1_backup_log on pg-01: {str(e).strip()[:200]}")


def fetch():
    started = dt.datetime.now().timestamp()
    log(f"Fetching from pg-01 ({PG_HOST})")
    try:
        before = set(os.listdir(DAILY)) if os.path.isdir(DAILY) else set()
        rsync("runs/", RUNS)
        rsync("dumps/", DAILY)
        new_dumps = sorted(set(os.listdir(DAILY)) - before - {".rsync-partial"})
        conn = db()
        ok, bad = verify_runs(conn)
        conn.close()
        keep_dumps()
    except Exception as e:
        log(f"[X] {e}")
        note(False, started, str(e)[:300])
        sys.exit(1)
    u = shutil.disk_usage(ROOT)
    free = u.free / 1024 ** 3
    msg = f"{ok} race file(s) confirmed, {len(new_dumps)} new dump(s)" + (f", {bad} damaged" if bad else "")
    log(f"Done: {ok} new race file(s) confirmed, {bad} damaged, {free:.1f} GB free on {ROOT}")
    if free < 5:
        log("[!] Less than 5 GB free on the archive disk: make the volume bigger in Educloud")
    note(not bad, started, msg, {
        "confirmed": ok, "damaged": bad, "new_dumps": new_dumps,
        "disk_total": u.total, "disk_used": u.used, "disk_free": u.free,
        "race_files": len(glob.glob(os.path.join(RUNS, "*.zst"))), "race_bytes": du(RUNS),
        "daily": dump_list(DAILY), "weekly": dump_list(WEEKLY),
        "keep_daily_days": DAILY_DAYS, "keep_weeks": WEEKS,
    })
    if bad:
        sys.exit(1)


# ------------------------------------------------------------------------------------------------ restore
def restore():
    conn = db()
    with conn, conn.cursor() as cur:
        cur.execute("SELECT id, run_id FROM f1_restore_requests WHERE done_at IS NULL ORDER BY id LIMIT 10")
        requests = cur.fetchall()
    for req_id, run_id in requests:
        def finish(status, message):
            with conn, conn.cursor() as c:
                c.execute("UPDATE f1_restore_requests SET status = %s, message = %s, done_at = now() WHERE id = %s",
                          (status, message, req_id))
            log(f"request {req_id} ({run_id}): {status} - {message}")

        with conn, conn.cursor() as cur:
            cur.execute("UPDATE f1_restore_requests SET status = 'busy' WHERE id = %s", (req_id,))
            cur.execute("SELECT 1 FROM f1_telemetry_restored WHERE run_id = %s LIMIT 1", (run_id,))
            if cur.fetchone():
                already = True
            else:
                already = False
            cur.execute("""SELECT part, file, rows, sha256, deleted_at IS NOT NULL FROM f1_archive
                           WHERE run_id = %s ORDER BY part""", (run_id,))
            parts = cur.fetchall()
        if already:
            finish("done", "already restored")
            continue
        gone = [p for p in parts if p[4]]
        if not parts:
            finish("not archived", "this run has no archive; its packets are still in the database (or it does not exist)")
            continue
        if not gone:
            finish("done", "nothing to restore: the packets are still in the database")
            continue
        try:
            total = 0
            with conn, conn.cursor() as cur:
                for part, fname, rows, digest, _ in gone:
                    path = os.path.join(RUNS, fname)
                    if not os.path.exists(path):
                        raise RuntimeError(f"{fname} is missing on bk-01")
                    if sha256_of(path) != digest:
                        raise RuntimeError(f"{fname} is damaged on bk-01")
                    proc = subprocess.Popen(["zstd", "-d", "-c", "-q", path], stdout=subprocess.PIPE)
                    try:
                        cur.copy_expert(f"COPY f1_telemetry_restored ({COLS}) FROM STDIN (FORMAT binary)", proc.stdout)
                    finally:
                        proc.stdout.close()
                    if proc.wait() != 0:
                        raise RuntimeError(f"{fname}: unpacking failed")
                    if cur.rowcount not in (-1, rows):
                        raise RuntimeError(f"{fname}: {cur.rowcount} packets, expected {rows}")
                    total += rows
                cur.execute("UPDATE f1_restore_requests SET status = 'done', message = %s, done_at = now() WHERE id = %s",
                            (f"{total} packets restored", req_id))
            log(f"request {req_id} ({run_id}): {total:,} packets restored")
        except Exception as e:
            conn.rollback()
            finish("error", str(e)[:300])
    conn.close()


# ------------------------------------------------------------------------------------------------ status
def du(path):
    total = 0
    for dirpath, _, files in os.walk(path):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(dirpath, f))
            except OSError:
                pass
    return total


def status():
    u = shutil.disk_usage(ROOT)
    runs = glob.glob(os.path.join(RUNS, "*.zst"))
    print(f"Archive disk {ROOT}: {u.used / 1024 ** 3:.1f} GB used, {u.free / 1024 ** 3:.1f} GB free")
    print(f"Race files:    {len(runs)} ({du(RUNS) / 1024 ** 3:.2f} GB), "
          f"{len(glob.glob(os.path.join(RUNS, '*.confirmed')))} confirmed")
    print(f"Daily dumps:   {len(glob.glob(os.path.join(DAILY, '*.dump')))} ({du(DAILY) / 1024 ** 3:.2f} GB)")
    print(f"Weekly dumps:  {len(glob.glob(os.path.join(WEEKLY, '*.dump')))}")
    try:
        conn = db()
        with conn, conn.cursor() as cur:
            cur.execute("SELECT count(*) FROM f1_archive WHERE confirmed_at IS NULL")
            print(f"Waiting on pg-01 to be fetched: {cur.fetchone()[0]} parts")
            cur.execute("SELECT count(*) FROM f1_restore_requests WHERE done_at IS NULL")
            print(f"Open restore requests:          {cur.fetchone()[0]}")
        conn.close()
    except Exception as e:
        print(f"Database on pg-01 not reachable: {str(e).strip()[:200]}")


def main():
    p = argparse.ArgumentParser(description="F1 backup server bk-01")
    p.add_argument("action", choices=["fetch", "restore", "status"])
    a = p.parse_args()
    {"fetch": fetch, "restore": restore, "status": status}[a.action]()


if __name__ == "__main__":
    main()

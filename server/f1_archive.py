#!/usr/bin/env python3
"""
Archive of old race data - runs on pg-01 (installed by server/install-educloud.sh as `f1-archive`).

The database keeps every packet of a race for ARCHIVE_DAYS (30) days. After that:

  1. this job writes the packets of that run to one compressed file (zstd) in the outbox
     /var/lib/f1-archive/outbox/runs/  plus a .json with the number of packets and the sha256 of the file,
     and notes it in the table f1_archive;
  2. the backup server bk-01 fetches the file (it pulls, pg-01 can never reach bk-01), checks it and sets
     f1_archive.confirmed_at;
  3. the next night this job deletes those packets from f1_telemetry_raw and removes the file from the outbox.

Nothing is deleted before bk-01 has confirmed that it has a correct copy. The small tables (f1_sessions,
f1_laps, f1_corners, f1_lap_traces) are never touched: the website keeps working for every race.

A packet that arrives late for an old run (data that waited on the game PC) gets a higher id and goes into a
new part of the same run (part 2, 3, ...), so the parts never overlap.

The website can ask for the packets of an archived run again (table f1_restore_requests); bk-01 then puts them
in f1_telemetry_restored. This job removes restored packets again after RESTORE_DAYS (7) days.

Usage (on pg-01):
    sudo f1-archive              the nightly run (also started by the timer f1-archive.timer at 03:30)
    sudo f1-archive --status     what is archived, waiting for bk-01, restored
    sudo f1-archive --dry-run    show what the nightly run would do, change nothing
    sudo f1-archive --setup      make the tables and views and give the accounts their rights
"""
import argparse
import datetime as dt
import grp
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

import psycopg2

DSN = os.environ.get("F1_ARCHIVE_DSN", "dbname=f1")
ARCHIVE_DAYS = int(os.environ.get("ARCHIVE_DAYS", "30"))
RESTORE_DAYS = int(os.environ.get("RESTORE_DAYS", "7"))
OUTBOX = os.environ.get("ARCHIVE_OUTBOX", "/var/lib/f1-archive/outbox")
GROUP = os.environ.get("ARCHIVE_GROUP", "f1archive")        # the account bk-01 logs in with may read the outbox
ZSTD_LEVEL = os.environ.get("ZSTD_LEVEL", "19")
MIN_FREE_GB = float(os.environ.get("MIN_FREE_GB", "3"))     # never fill the disk: a full database stops

RAW = "f1_telemetry_raw"
COLS = "id, received_at, driver, session_uid, packet_id, frame, session_time, player_idx, payload, run_id"

SETUP_SQL = f"""
CREATE TABLE IF NOT EXISTS f1_archive (
    run_id       TEXT NOT NULL,
    part         INTEGER NOT NULL,
    file         TEXT NOT NULL,
    rows         BIGINT NOT NULL,
    bytes        BIGINT NOT NULL,
    sha256       TEXT NOT NULL,
    min_id       BIGINT NOT NULL,
    max_id       BIGINT NOT NULL,
    first_at     TIMESTAMPTZ,
    last_at      TIMESTAMPTZ,
    exported_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    confirmed_at TIMESTAMPTZ,
    deleted_at   TIMESTAMPTZ,
    PRIMARY KEY (run_id, part)
);
CREATE TABLE IF NOT EXISTS f1_telemetry_restored (
    id BIGINT,
    received_at TIMESTAMPTZ,
    driver TEXT,
    session_uid TEXT,
    packet_id SMALLINT,
    frame BIGINT,
    session_time REAL,
    player_idx SMALLINT,
    payload BYTEA,
    run_id TEXT,
    restored_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS f1_telemetry_restored_run_idx ON f1_telemetry_restored (run_id, packet_id, frame);
CREATE TABLE IF NOT EXISTS f1_restore_requests (
    id           BIGSERIAL PRIMARY KEY,
    run_id       TEXT NOT NULL,
    requested_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    requested_by TEXT NOT NULL DEFAULT current_user,
    status       TEXT NOT NULL DEFAULT 'waiting',
    done_at      TIMESTAMPTZ,
    message      TEXT
);
-- at most one open request per run (the website can use INSERT ... ON CONFLICT DO NOTHING)
CREATE UNIQUE INDEX IF NOT EXISTS f1_restore_requests_open ON f1_restore_requests (run_id) WHERE done_at IS NULL;

-- What the backup jobs did and when (admin panel: "Backups & archive")
CREATE TABLE IF NOT EXISTS f1_backup_log (
    id         BIGSERIAL PRIMARY KEY,
    at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    host       TEXT NOT NULL,                -- pg-01 / bk-01
    job        TEXT NOT NULL,                -- archive / dump / fetch
    ok         BOOLEAN NOT NULL,
    duration_s REAL,
    bytes      BIGINT,
    message    TEXT,
    details    JSONB
);
CREATE INDEX IF NOT EXISTS f1_backup_log_at_idx ON f1_backup_log (at);
DELETE FROM f1_backup_log WHERE at < now() - interval '90 days';

-- Every packet, whether it is still in the database or was brought back from the archive
CREATE OR REPLACE VIEW f1_telemetry_all AS
    SELECT {COLS}, false AS restored FROM {RAW}
    UNION ALL
    SELECT {COLS}, true AS restored FROM f1_telemetry_restored;

-- Per run: where are its packets?
CREATE OR REPLACE VIEW f1_run_storage AS
    SELECT s.run_id,
           EXISTS (SELECT 1 FROM f1_archive a WHERE a.run_id = s.run_id AND a.deleted_at IS NOT NULL) AS archived,
           EXISTS (SELECT 1 FROM f1_telemetry_restored r WHERE r.run_id = s.run_id) AS restored,
           (SELECT max(r.restored_at) FROM f1_telemetry_restored r WHERE r.run_id = s.run_id)
               + interval '{RESTORE_DAYS} days' AS restored_until,
           (SELECT q.status FROM f1_restore_requests q WHERE q.run_id = s.run_id ORDER BY q.id DESC LIMIT 1)
               AS last_request
    FROM f1_sessions s;
"""

# Rights. Roles that do not exist (yet) are skipped; run --setup again after making them.
GRANTS = {
    # read-only accounts (dashboard group, admin panel, Grafana) may see everything about the archive
    "f1_reader": [
        "GRANT SELECT ON f1_archive, f1_telemetry_restored, f1_restore_requests, f1_telemetry_all, f1_run_storage TO {r}",
        "GRANT SELECT ON f1_backup_log TO {r}",
        # ... and ask for an archived run (only the run_id column, nothing else)
        "GRANT INSERT (run_id) ON f1_restore_requests TO {r}",
        "GRANT USAGE ON SEQUENCE f1_restore_requests_id_seq TO {r}",
    ],
    "f1_monitor": [
        "GRANT SELECT ON f1_archive, f1_telemetry_restored, f1_restore_requests, f1_telemetry_all, f1_run_storage TO {r}",
        "GRANT SELECT ON f1_backup_log TO {r}",
    ],
    "f1_relay": [
        "GRANT SELECT ON f1_archive, f1_telemetry_restored, f1_restore_requests, f1_telemetry_all, f1_run_storage TO {r}",
    ],
    # bk-01: confirms copies and puts packets back, nothing else (it cannot read or delete race data)
    "f1_archiver": [
        "GRANT CONNECT ON DATABASE f1 TO {r}",
        "GRANT USAGE ON SCHEMA public TO {r}",
        "GRANT SELECT ON f1_archive TO {r}",
        "GRANT UPDATE (confirmed_at) ON f1_archive TO {r}",
        "GRANT SELECT ON f1_restore_requests TO {r}",
        "GRANT UPDATE (status, done_at, message) ON f1_restore_requests TO {r}",
        "GRANT SELECT (run_id), INSERT ON f1_telemetry_restored TO {r}",
        "GRANT INSERT ON f1_backup_log TO {r}",                # bk-01 notes its nightly fetch
        "GRANT USAGE ON SEQUENCE f1_backup_log_id_seq TO {r}",
    ],
}


def log(*a):
    print(dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


def gb(n):
    return f"{(n or 0) / 1024 ** 3:.2f} GB"


def connect():
    conn = psycopg2.connect(DSN)
    conn.autocommit = False
    return conn


def setup(conn):
    with conn, conn.cursor() as cur:
        cur.execute(SETUP_SQL)
        for role, stmts in GRANTS.items():
            cur.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (role,))
            if not cur.fetchone():
                continue
            for s in stmts:
                cur.execute(s.format(r=role))


def note(conn, job, ok, duration_s, nbytes=None, message=None, details=None):
    """One line in f1_backup_log (shown in the admin panel). Never stops the job when it fails."""
    try:
        with conn, conn.cursor() as cur:
            cur.execute("""INSERT INTO f1_backup_log (host, job, ok, duration_s, bytes, message, details)
                           VALUES ('pg-01', %s, %s, %s, %s, %s, %s)""",
                        (job, ok, duration_s, nbytes, message, json.dumps(details) if details else None))
    except Exception as e:
        conn.rollback()
        log(f"[!] could not write f1_backup_log: {e}")


def file_name(run_id, part):
    """Safe and unique file name for a run (run ids can contain any character)."""
    safe = re.sub(r"[^A-Za-z0-9._-]", "_", run_id)[:80]
    h = hashlib.sha1(run_id.encode()).hexdigest()[:8]
    return f"run_{safe}_{h}_p{part}.zst"


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def runs_dir():
    return os.path.join(OUTBOX, "runs")


def give_to_group(path):
    """The file may be read by the account bk-01 uses (group f1archive), nobody else."""
    os.chmod(path, 0o640)
    try:
        os.chown(path, -1, grp.getgrnam(GROUP).gr_gid)
    except (KeyError, PermissionError):
        pass                                    # the outbox has the setgid bit: the group is already right


# ------------------------------------------------------------------------------------------------ steps
def name_old_rows(conn, cutoff, dry):
    """Very old packets without run_id get run_id = session_uid (the same rule as in schema.py)."""
    with conn, conn.cursor() as cur:
        cur.execute(f"SELECT 1 FROM {RAW} WHERE run_id IS NULL LIMIT 1")
        if not cur.fetchone():
            return
        if dry:
            log("would give old packets without run_id the run_id = session_uid")
            return
        cur.execute(f"UPDATE {RAW} SET run_id = session_uid WHERE run_id IS NULL AND received_at < %s", (cutoff,))
        log(f"{cur.rowcount:,} old packets got run_id = session_uid")


def delete_confirmed(conn, dry):
    """Packets whose file bk-01 has confirmed leave the database (and the file leaves the outbox)."""
    with conn, conn.cursor() as cur:
        cur.execute("""SELECT run_id, part, file, rows, min_id, max_id FROM f1_archive
                       WHERE confirmed_at IS NOT NULL AND deleted_at IS NULL ORDER BY run_id, part""")
        todo = cur.fetchall()
    deleted = 0
    for run_id, part, fname, rows, lo, hi in todo:
        if dry:
            log(f"would delete {rows:,} packets of {run_id} part {part} (bk-01 has the file)")
            continue
        with conn, conn.cursor() as cur:
            cur.execute(f"DELETE FROM {RAW} WHERE run_id = %s AND id BETWEEN %s AND %s", (run_id, lo, hi))
            n = cur.rowcount
            cur.execute("UPDATE f1_archive SET deleted_at = now() WHERE run_id = %s AND part = %s", (run_id, part))
        if n != rows:
            log(f"[!] {run_id} part {part}: deleted {n:,} packets, the archive has {rows:,}")
        deleted += n
        for f in (fname, fname[:-4] + ".json"):
            try:
                os.remove(os.path.join(runs_dir(), f))
            except FileNotFoundError:
                pass
        log(f"{run_id} part {part}: {n:,} packets removed from the database (copy on bk-01)")
    return deleted


def clean_restored(conn, dry):
    with conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) FROM f1_telemetry_restored WHERE restored_at < now() - %s * interval '1 day'",
                    (RESTORE_DAYS,))
        n = cur.fetchone()[0]
        if n and not dry:
            cur.execute("DELETE FROM f1_telemetry_restored WHERE restored_at < now() - %s * interval '1 day'",
                        (RESTORE_DAYS,))
    if n:
        log(f"{'would remove' if dry else 'removed'} {n:,} restored packets older than {RESTORE_DAYS} days")
    return 0 if dry else n


def vacuum(conn, tables):
    """After deleting, PostgreSQL reuses the freed space for new races (the database stops growing)."""
    old = conn.autocommit
    conn.autocommit = True
    with conn.cursor() as cur:
        for t in tables:
            cur.execute(f"VACUUM (ANALYZE) {t}")
    conn.autocommit = old


def candidates(conn, cutoff):
    """Runs that ended before the cutoff and still have packets that are not in a file yet."""
    out = []
    with conn, conn.cursor() as cur:
        cur.execute("SELECT run_id FROM f1_sessions WHERE run_id IS NOT NULL AND last_seen_at < %s ORDER BY last_seen_at",
                    (cutoff,))
        runs = [r[0] for r in cur.fetchall()]
        for run_id in runs:
            cur.execute("SELECT coalesce(max(max_id), 0), coalesce(max(part), 0) FROM f1_archive WHERE run_id = %s",
                        (run_id,))
            done_id, last_part = cur.fetchone()
            cur.execute(f"""SELECT count(*), min(id), max(id), max(received_at) FROM {RAW}
                            WHERE run_id = %s AND id > %s""", (run_id, done_id))
            n, lo, hi, last_at = cur.fetchone()
            if not n:
                continue
            if last_at and last_at >= cutoff:
                continue                       # part of it is still young (late data): wait
            out.append((run_id, last_part + 1, n, lo, hi))
    return out


def free_bytes(path):
    return shutil.disk_usage(path).free


def export(conn, run_id, part, n, lo, hi):
    """Writes the packets lo..hi of one run to <outbox>/runs/<file>.zst and notes it in f1_archive."""
    fname = file_name(run_id, part)
    path = os.path.join(runs_dir(), fname)
    tmp = path + ".tmp"
    conn.set_session(isolation_level="REPEATABLE READ")
    try:
        with conn, conn.cursor() as cur:
            cur.execute(f"""SELECT count(*), min(received_at), max(received_at) FROM {RAW}
                            WHERE run_id = %s AND id BETWEEN %s AND %s""", (run_id, lo, hi))
            rows, first_at, last_at = cur.fetchone()
            proc = subprocess.Popen(["zstd", f"-{ZSTD_LEVEL}", "-T0", "-q", "-f", "-o", tmp], stdin=subprocess.PIPE)
            try:
                query = cur.mogrify(f"SELECT {COLS} FROM {RAW} WHERE run_id = %s AND id BETWEEN %s AND %s ORDER BY id",
                                    (run_id, lo, hi)).decode()
                cur.copy_expert(f"COPY ({query}) TO STDOUT (FORMAT binary)", proc.stdin)
            finally:
                proc.stdin.close()
            if proc.wait() != 0:
                raise RuntimeError("zstd failed")
            copied = cur.rowcount
            if copied not in (-1, rows):
                raise RuntimeError(f"copied {copied} packets, expected {rows}")
            if subprocess.run(["zstd", "-t", "-q", tmp]).returncode != 0:
                raise RuntimeError("the compressed file does not test OK")
            size = os.path.getsize(tmp)
            digest = sha256_of(tmp)
            os.replace(tmp, path)
            give_to_group(path)
            meta = {"run_id": run_id, "part": part, "file": fname, "rows": rows, "bytes": size, "sha256": digest,
                    "min_id": lo, "max_id": hi, "first_at": first_at.isoformat() if first_at else None,
                    "last_at": last_at.isoformat() if last_at else None, "columns": COLS,
                    "format": "PostgreSQL COPY binary, zstd", "exported_at": dt.datetime.now(dt.timezone.utc).isoformat()}
            jpath = path[:-4] + ".json"
            with open(jpath + ".tmp", "w") as f:
                json.dump(meta, f, indent=1)
            os.replace(jpath + ".tmp", jpath)
            give_to_group(jpath)
            cur.execute("""INSERT INTO f1_archive (run_id, part, file, rows, bytes, sha256, min_id, max_id, first_at, last_at)
                           VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                        (run_id, part, fname, rows, size, digest, lo, hi, first_at, last_at))
        return rows, size
    except BaseException:
        for p in (tmp, path, path[:-4] + ".json"):
            try:
                os.remove(p)
            except FileNotFoundError:
                pass
        raise
    finally:
        conn.set_session(isolation_level="READ COMMITTED")


def nightly(conn, dry):
    started = dt.datetime.now().timestamp()
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=ARCHIVE_DAYS)
    log(f"Archive run: packets of runs that ended before {cutoff:%Y-%m-%d %H:%M} UTC ({ARCHIVE_DAYS} days)")
    setup(conn)
    os.makedirs(runs_dir(), exist_ok=True)
    name_old_rows(conn, cutoff, dry)

    removed = delete_confirmed(conn, dry)
    removed_restored = clean_restored(conn, dry)
    if not dry:
        tables = ([RAW] if removed else []) + (["f1_telemetry_restored"] if removed_restored else [])
        if tables:
            vacuum(conn, tables)

    todo = candidates(conn, cutoff)
    if not todo:
        log("No new runs to archive.")
    total_rows = total_bytes = 0
    errors = []
    exported = []
    for run_id, part, n, lo, hi in todo:
        if dry:
            log(f"would archive {run_id} part {part}: {n:,} packets")
            continue
        if free_bytes(OUTBOX) < MIN_FREE_GB * 1024 ** 3:
            log(f"[!] Less than {MIN_FREE_GB:g} GB free: stopping (the rest waits until bk-01 has fetched the files)")
            break
        try:
            rows, size = export(conn, run_id, part, n, lo, hi)
        except Exception as e:
            log(f"[X] {run_id} part {part}: {e}")
            errors.append(f"{run_id} part {part}: {e}")
            continue
        total_rows += rows
        total_bytes += size
        exported.append({"run": run_id, "part": part, "rows": rows, "bytes": size})
        log(f"{run_id} part {part}: {rows:,} packets -> {size / 1024 ** 2:.1f} MB, waiting for bk-01")
    if total_rows:
        log(f"Exported {total_rows:,} packets into {gb(total_bytes)} of files.")
    if not dry:
        msg = (f"{len(exported)} part(s) exported, {removed:,} packets removed from the database"
               + (f", {len(errors)} error(s)" if errors else ""))
        note(conn, "archive", not errors, round(dt.datetime.now().timestamp() - started, 1), total_bytes, msg,
             {"exported": exported[:50], "removed_packets": removed, "removed_restored": removed_restored,
              "errors": errors[:20], "archive_days": ARCHIVE_DAYS})
    log("Done.")


def status(conn):
    with conn, conn.cursor() as cur:
        cur.execute(f"SELECT pg_total_relation_size('{RAW}')")
        raw_size = cur.fetchone()[0]
        cur.execute("""SELECT count(*) FILTER (WHERE confirmed_at IS NULL),
                              count(*) FILTER (WHERE confirmed_at IS NOT NULL AND deleted_at IS NULL),
                              count(*) FILTER (WHERE deleted_at IS NOT NULL),
                              coalesce(sum(rows) FILTER (WHERE deleted_at IS NOT NULL), 0),
                              coalesce(sum(bytes) FILTER (WHERE deleted_at IS NOT NULL), 0),
                              max(confirmed_at)
                       FROM f1_archive""")
        waiting, confirmed, done, done_rows, done_bytes, last_conf = cur.fetchone()
        cur.execute("SELECT count(DISTINCT run_id), count(*) FROM f1_telemetry_restored")
        r_runs, r_rows = cur.fetchone()
        cur.execute("SELECT count(*) FROM f1_restore_requests WHERE done_at IS NULL")
        open_req = cur.fetchone()[0]
    print(f"Raw packets in the database:   {gb(raw_size)}")
    print(f"Archived on bk-01:             {done} parts, {done_rows:,} packets, {gb(done_bytes)} compressed")
    print(f"Waiting for bk-01 to fetch:    {waiting} parts (files in {runs_dir()})")
    print(f"Fetched, removed tonight:      {confirmed} parts")
    print(f"Last confirmation by bk-01:    {last_conf or 'never'}")
    print(f"Restored for the website:      {r_runs} runs, {r_rows:,} packets (removed after {RESTORE_DAYS} days)")
    print(f"Open restore requests:         {open_req}")
    print(f"Free space in the outbox:      {gb(free_bytes(OUTBOX) if os.path.isdir(OUTBOX) else 0)}")


def main():
    p = argparse.ArgumentParser(description="Archive of old F1 race data (pg-01)")
    p.add_argument("--setup", action="store_true", help="make tables/views and set the rights")
    p.add_argument("--status", action="store_true", help="show what is archived")
    p.add_argument("--dry-run", action="store_true", help="show what would happen, change nothing")
    a = p.parse_args()
    try:
        conn = connect()
    except psycopg2.Error as e:
        sys.exit(f"Cannot reach the database: {str(e).strip()}")
    if a.setup:
        setup(conn)
        print("Tables, views and rights are in place.")
    elif a.status:
        setup(conn)
        status(conn)
    else:
        nightly(conn, a.dry_run)
    conn.close()


if __name__ == "__main__":
    main()

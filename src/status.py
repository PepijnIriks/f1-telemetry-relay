"""
Heartbeat of the collector for the infra team (and the dashboard group): one row in the table f1_status,
updated every 30 seconds while the collector runs. It says whether game data is coming in, who drives, how much
is in the database and how much is still waiting on the game PC. The admin dashboard (docs/ADMIN.md) shows it.

    SELECT updated_at, info FROM f1_status WHERE name = 'relay';

If updated_at is older than a minute, the collector is not running (or can't reach the database).
"""
import json
import platform
import time

from shared import VERSION, session_info, state

INTERVAL_S = 30


def packets_today(cur):
    cur.execute("""SELECT coalesce(sum(packets), 0), count(*) FROM f1_sessions
                   WHERE started_at >= date_trunc('day', now())""")
    p, runs = cur.fetchone()
    return int(p), int(runs)


_rate = {"t": 0.0, "total": 0}


def info(extra=None):
    """What the collector knows right now, as a dict (also shown on http://127.0.0.1:8000/api/status)."""
    now = time.time()
    dt = now - _rate["t"] if _rate["t"] else 0
    rate = round((state["total"] - _rate["total"]) / dt, 1) if dt > 0 else None
    _rate["t"], _rate["total"] = now, state["total"]
    out = {
        "collector_version": VERSION, "pc": platform.node(), "updated": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "game_data": now - state.get("last_pkt", 0) < 5,
        "last_packet_age_s": round(now - state["last_pkt"]) if state.get("last_pkt") else None,
        "packets_per_s": rate, "driver": state["driver"],
        "track": session_info.get("track"), "session": session_info.get("type"),
        "packets_this_run": state["total"], "written_to_db": state["db"].get("written", 0),
        "waiting_on_pc": state["db"].get("spooled", 0), "db_size_gb": state["db"].get("size_gb"),
        "db_connected": state["db"].get("connected", False), "db_error": state["db"].get("error", ""),
        "uptime_s": round(now - state["started"]),
    }
    out.update(extra or {})
    return out


def write(cur, extra=None):
    cur.execute("""INSERT INTO f1_status (name, updated_at, info) VALUES ('relay', now(), %s)
                   ON CONFLICT (name) DO UPDATE SET updated_at = now(), info = EXCLUDED.info""",
                (json.dumps(info(extra)),))

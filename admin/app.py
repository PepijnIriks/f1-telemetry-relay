"""
F1 admin panel for the infra team: what comes in from the simulator, from where, and where it is stored.

Runs on web-01 and web-02 (port 3001) behind Caddy on caddy-01 (https://10.1.1.10/admin/ with the VPN, with a login).
It only READS, with the account f1_monitor (statistics + SELECT, nothing else), so it can never change race
data. Set up by server/install-admin.sh; settings come from /etc/f1-admin/admin.env:

    F1_ADMIN_DB_URL   postgresql://f1_monitor:<password>@10.10.2.20:5432/f1?sslmode=require
    F1_STORAGE_GB     size of pg-01's disk (default 48), for the "how full" bar
    F1_ADMIN_PORT     default 3001

Endpoints: /  (the page), /api/overview (everything as JSON), /health (for Caddy's health check),
           /api/lb (who this server is serving right now, for the "Load balancer" card).

Load balancer card: every request that Caddy sends here is noted (client address from X-Forwarded-For, which
Caddy sets). The page asks BOTH servers for /api/lb through Caddy's direct routes /admin/node/1/ and
/admin/node/2/ (those requests are not counted), so you see live which server serves whom. Every 2 s the page
also asks /api/lb?via=lb through the load balancer: that one counts, so each open page moves between the servers.
"""
import asyncio
import collections
import os
import socket
import sys
import time
from pathlib import Path

from aiohttp import web

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
try:
    from f1_format import PACKET_NAMES, SESSION_TYPES, TRACKS          # copied next to this file on the server
except ImportError:                                                     # running from the repository
    sys.path.insert(0, str(HERE.parent / "src"))
    from f1_format import PACKET_NAMES, SESSION_TYPES, TRACKS

DB_URL = os.environ.get("F1_ADMIN_DB_URL", "")
STORAGE_GB = float(os.environ.get("F1_STORAGE_GB", "48") or 48)
PORT = int(os.environ.get("F1_ADMIN_PORT", "3001"))
HOST = os.environ.get("F1_ADMIN_HOST", "0.0.0.0")
SERVER = socket.gethostname()
CACHE_S = 3                     # many open browsers share one set of queries every 3 seconds
RECENT_PACKETS = 500_000        # packets-per-minute chart: only the newest packets (fast at any table size)
ACTIVE_S = 30                   # a user counts as "on this server" when Caddy sent one of their requests here this recently
NOT_COUNTED = {"/health"}       # Caddy's health check; /api/lb only counts when it came through the load balancer
STARTED = time.time()

# What each table holds, for the "where is it stored" table
TABLES = {
    "f1_telemetry_raw": "Every game packet, unchanged (all 12 packet types), with time, driver and run",
    "f1_sessions": "One row per run: one driver in one game session (track, session type, packets)",
    "f1_laps": "Lap and sector times per lap, with a flag for invalid laps",
    "f1_corners": "Per lap and official F1 corner: corner time, speeds, braking point",
    "f1_lap_traces": "Per lap: speed, throttle and brake every 2 metres",
    "f1_status": "Heartbeat of the collector on the game PC (every 30 seconds)",
}


def who(addr):
    """What is behind a client address, in words."""
    if not addr:
        return "this server (pg-01 itself)"
    if addr.startswith("10.1.2."):
        return "game PC / laptop via the Educloud VPN"
    if addr.startswith("10.1.1."):
        return "VM in the LAN network (e.g. Desktop-Ubuntu)"
    if addr.startswith("10.20.0."):
        return "admin via the VPC VPN"
    if addr.startswith("10.10.2."):
        return "App tier (web-01 / web-02)"
    if addr.startswith("10.10.3."):
        return "Mgmt tier (mon-01)"
    if addr.startswith("127.") or addr == "::1":
        return "pg-01 itself"
    return "other"


def collect():
    """All numbers for the page, in one short read-only transaction."""
    import psycopg2
    conn = psycopg2.connect(DB_URL, connect_timeout=5, application_name=f"f1-admin@{SERVER}")
    try:
        conn.set_session(readonly=True, autocommit=False)
        with conn.cursor() as cur:
            cur.execute("SET LOCAL statement_timeout = '8s'")
            cur.execute("""SELECT current_database(), host(inet_server_addr()), inet_server_port(),
                                  split_part(version(), ' ', 2),
                                  coalesce((SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()), false),
                                  pg_database_size(current_database()), now()""")
            db, srv_addr, srv_port, version, ssl, db_size, now = cur.fetchone()
            cur.execute("SELECT relname FROM pg_stat_user_tables")
            present = {r[0] for r in cur.fetchall()}

            heartbeat = None
            if "f1_status" in present:
                cur.execute("""SELECT extract(epoch FROM now() - updated_at), info FROM f1_status
                               WHERE name = 'relay'""")
                row = cur.fetchone()
                if row:
                    heartbeat = {"age_s": round(float(row[0])), **(row[1] or {})}

            cur.execute("""SELECT usename, host(client_addr), application_name,
                                  extract(epoch FROM now() - backend_start), state,
                                  extract(epoch FROM now() - state_change)
                           FROM pg_stat_activity
                           WHERE datname = current_database() AND pid <> pg_backend_pid() AND usename IS NOT NULL
                           ORDER BY backend_start""")
            connections = [{"account": r[0], "address": r[1] or "local", "what": who(r[1]),
                            "app": r[2] or "", "connected_s": round(float(r[3] or 0)), "state": r[4] or "",
                            "state_s": round(float(r[5] or 0))} for r in cur.fetchall()
                           if not (r[2] or "").startswith("f1-admin@")]

            per_minute, last_packet_age, packet_types = [], None, []
            if "f1_telemetry_raw" in present:
                cur.execute("SELECT max(id) FROM f1_telemetry_raw")
                top = cur.fetchone()[0]
                if top:
                    cur.execute("""SELECT extract(epoch FROM date_trunc('minute', received_at)), packet_id, count(*)
                                   FROM f1_telemetry_raw
                                   WHERE id > %s AND received_at > now() - interval '30 minutes'
                                   GROUP BY 1, 2 ORDER BY 1""", (top - RECENT_PACKETS,))
                    per_minute = [{"t": float(t), "type": PACKET_NAMES.get(p, str(p)), "n": n}
                                  for t, p, n in cur.fetchall()]
                    cur.execute("SELECT extract(epoch FROM now() - received_at) FROM f1_telemetry_raw WHERE id = %s",
                                (top,))
                    r = cur.fetchone()
                    last_packet_age = round(float(r[0])) if r else None
                    cur.execute("""SELECT packet_id, count(*) FROM f1_telemetry_raw WHERE id > %s
                                   GROUP BY 1 ORDER BY 1""", (top - 100_000,))
                    packet_types = [{"type": PACKET_NAMES.get(p, str(p)), "id": p, "n": n} for p, n in cur.fetchall()]

            cur.execute("""SELECT relname, greatest(n_live_tup, n_tup_ins - n_tup_del), n_tup_ins,
                                  pg_total_relation_size(relid)
                           FROM pg_stat_user_tables ORDER BY pg_total_relation_size(relid) DESC""")
            tables = [{"table": r[0], "rows": r[1], "added": r[2], "bytes": r[3],
                       "holds": TABLES.get(r[0], "")} for r in cur.fetchall()]
            for t in tables:                       # small tables: exact count (the statistics lag behind there)
                if t["bytes"] < 8 * 1024 ** 2 and t["table"].replace("_", "").isalnum():
                    cur.execute(f'SELECT count(*) FROM "{t["table"]}"')
                    t["rows"] = cur.fetchone()[0]

            runs = []
            if {"f1_sessions", "f1_laps"} <= present:
                cur.execute("""SELECT s.run_id, s.driver, s.track_id, s.session_type, s.packets,
                                      extract(epoch FROM s.started_at), extract(epoch FROM s.last_seen_at),
                                      (SELECT count(*) FROM f1_laps l WHERE l.run_id = s.run_id),
                                      (SELECT min(lap_time_ms) FROM f1_laps l
                                        WHERE l.run_id = s.run_id AND NOT coalesce(l.invalid, false) AND l.lap_time_ms > 0)
                               FROM f1_sessions s ORDER BY s.last_seen_at DESC NULLS LAST LIMIT 15""")
                runs = [{"run": r[0], "driver": r[1] or "", "track": TRACKS.get(r[2], f"Track {r[2]}"),
                         "session": SESSION_TYPES.get(r[3], "?"), "packets": r[4] or 0,
                         "start": float(r[5] or 0), "last": float(r[6] or 0), "laps": r[7], "best_ms": r[8]}
                        for r in cur.fetchall()]
        conn.rollback()
    finally:
        conn.close()
    return {
        "served_by": SERVER, "generated": time.time(),
        "database": {"server": "pg-01", "address": srv_addr, "port": srv_port, "name": db, "version": version,
                     "tls": bool(ssl), "size_bytes": db_size, "storage_gb": STORAGE_GB},
        "heartbeat": heartbeat, "last_packet_age_s": last_packet_age, "connections": connections,
        "per_minute": per_minute, "packet_types": packet_types, "tables": tables, "runs": runs,
    }


_cache = {"t": 0.0, "data": None, "lock": None}

# Load balancer card: requests of the last few minutes (time, client) and per client the last request
_requests = collections.deque()
_clients = {}
_total = {"n": 0}


def client_of(request):
    """Address of the user: Caddy puts it in X-Forwarded-For (only Caddy can reach this port, see the firewall)."""
    fwd = request.headers.get("X-Forwarded-For", "")
    return fwd.split(",")[0].strip() or request.remote or "?"


def note_request(client, now):
    _requests.append((now, client))
    _total["n"] += 1
    c = _clients.setdefault(client, {"first": now, "requests": 0})
    c["last"] = now
    c["requests"] += 1
    while _requests and now - _requests[0][0] > 300:
        _requests.popleft()
    for k in [k for k, v in _clients.items() if now - v["last"] > 300]:
        del _clients[k]


async def lb_stats(request):
    now = time.time()
    last_min = collections.Counter(c for t, c in _requests if now - t <= 60)
    users = [{"address": k, "what": who(k), "last_s": round(now - v["last"], 1),
              "requests_1m": last_min.get(k, 0), "since_s": round(now - v["first"])}
             for k, v in sorted(_clients.items(), key=lambda kv: -kv[1]["last"]) if now - v["last"] <= ACTIVE_S]
    return web.json_response({
        "server": SERVER, "you": client_of(request), "time": now, "active_s": ACTIVE_S, "active_users": len(users), "users": users,
        "requests_1m": sum(last_min.values()), "requests_total": _total["n"], "uptime_s": round(now - STARTED),
    }, headers={"Cache-Control": "no-store"})


async def overview(request):
    if not DB_URL:
        return web.json_response({"served_by": SERVER, "error": "F1_ADMIN_DB_URL is not set (/etc/f1-admin/admin.env)"},
                                 status=500)
    if _cache["lock"] is None:
        _cache["lock"] = asyncio.Lock()
    async with _cache["lock"]:
        if not _cache["data"] or time.time() - _cache["t"] > CACHE_S:
            try:
                data = await asyncio.get_running_loop().run_in_executor(None, collect)
            except Exception as e:                                   # database unreachable / login wrong
                msg = str(e).strip().replace("\n", " ")[:300]
                return web.json_response({"served_by": SERVER, "error": msg}, status=503)
            _cache.update(t=time.time(), data=data)
    return web.json_response(_cache["data"], headers={"Cache-Control": "no-store"})


async def index(request):
    return web.FileResponse(HERE / "index.html", headers={"Cache-Control": "no-store"})


async def health(request):
    return web.Response(text=f"ok {SERVER}\n")


@web.middleware
async def security_headers(request, handler):
    direct = request.path == "/api/lb" and request.query.get("via") != "lb"   # the page reading a server directly
    if request.path not in NOT_COUNTED and not direct:
        note_request(client_of(request), time.time())
    resp = await handler(request)
    resp.headers["X-Served-By"] = SERVER
    resp.headers.setdefault("X-Content-Type-Options", "nosniff")
    resp.headers.setdefault("X-Frame-Options", "DENY")
    resp.headers.setdefault("Referrer-Policy", "no-referrer")
    resp.headers.setdefault("Content-Security-Policy",
                            "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; "
                            "img-src 'self' data:; frame-ancestors 'none'")
    return resp


def make_app():
    app = web.Application(middlewares=[security_headers])
    app.add_routes([web.get("/", index), web.get("/api/overview", overview), web.get("/health", health),
                    web.get("/api/lb", lb_stats)])
    return app


if __name__ == "__main__":
    print(f"[ADMIN] F1 admin panel on {HOST}:{PORT} (server {SERVER})", flush=True)
    web.run_app(make_app(), host=HOST, port=PORT, print=None)

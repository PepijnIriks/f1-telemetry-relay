# Admin panel and dashboard for the infra team

What comes in, from where, and where it is stored. Both only read (account `f1_monitor`), so they can never
change or delete race data.

## Admin panel: https://10.1.1.10/admin/

A ready-made page (`admin/app.py`) on **web-01 and web-02** (port 3001), behind the load balancer on
**caddy-01** with a login (user `infra`). Only with the Educloud VPN (`F1-EduCloud-LAN`): from the internet
`/admin/` answers 404, even with the right password.
Install: see "web-01 / web-02 and caddy-01" in [EDUCLOUD.md](EDUCLOUD.md).

It shows, refreshed every 5 seconds:
- **Collector on the game PC**: running or not (heartbeat), driver, track, session, packets per second,
  how many are still waiting on the game PC
- **Where it is stored**: pg-01, database `f1`, PostgreSQL version, encryption, size of the disk used
- **Connected to the database**: which account from which address (game PC via VPN, website, monitoring)
- **Packets per minute** over the last 30 minutes, **packet types** with their share, **every table** with
  what it holds, rows and size, and the **latest runs** with laps and best lap
- the footer says which web server answered (load balancing)

Troubleshooting: on the web server `sudo systemctl status f1-admin` and `sudo journalctl -u f1-admin -n 30`;
on caddy-01 `sudo journalctl -u caddy -n 30`. "Database not reachable": run `install-educloud.sh` again on pg-01.

## Grafana on mon-01 (optional, for whoever sets up monitoring)

The same information as panels in Grafana, on top of the database `f1` on pg-01.
### 1. Data source (once, in Grafana)
*Connections > Data sources > Add > PostgreSQL*:

| Setting | Value |
|---|---|
| Host URL | `10.10.2.20:5432` (pg-01 in the App tier; mon-01 may reach it, see [EDUCLOUD.md](EDUCLOUD.md)) |
| Database name | `f1` |
| Username / password | `f1_monitor` / the password from `sudo bash install-educloud.sh --show` on **pg-01** |
| TLS/SSL mode | `require` |
| Version | the PostgreSQL version of pg-01 (`SHOW server_version`) |

*Save & test* must say "Database Connection OK".

### 2. Panels
Each block is one panel (Code mode in the query editor). Refresh the dashboard every 30 s.

**Is the collector running?** (Stat / Table) - the heartbeat the collector writes every 30 seconds.
Red when `seconds_ago` is above 90: the collector is not running or can't reach the database.
```sql
SELECT round(extract(epoch FROM now() - updated_at)) AS seconds_ago,
       info->>'pc'                        AS game_pc,
       info->>'collector_version'         AS version,
       (info->>'game_data')::bool         AS game_data_now,
       info->>'driver'                    AS driver,
       info->>'track'                     AS track,
       info->>'session'                   AS session,
       (info->>'packets_per_s')::float    AS packets_per_s,
       (info->>'written_to_db')::bigint   AS stored_this_run,
       (info->>'waiting_on_pc')::bigint   AS waiting_on_game_pc,
       (info->>'packets_today')::bigint   AS packets_today
FROM f1_status WHERE name = 'relay';
```

**Who is connected now?** (Table) - `client_addr` 10.1.2.x = the game PC through the VPN, 10.10.2.x = the
dashboard group's website.
```sql
SELECT usename AS account, client_addr AS from_address, backend_start AS connected_since, state,
       now() - state_change AS in_this_state_for
FROM pg_stat_activity
WHERE datname = 'f1' AND usename <> 'f1_monitor'
ORDER BY backend_start;
```

**What comes in per minute, per packet type** (Time series). Only looks at the newest 250,000 packets (about a
quarter of an hour of racing), so it stays fast however big the table gets.
```sql
SELECT date_trunc('minute', received_at) AS time,
       CASE packet_id WHEN 0 THEN 'Motion' WHEN 1 THEN 'Session' WHEN 2 THEN 'LapData' WHEN 3 THEN 'Event'
            WHEN 4 THEN 'Participants' WHEN 5 THEN 'CarSetups' WHEN 6 THEN 'CarTelemetry'
            WHEN 7 THEN 'CarStatus' WHEN 8 THEN 'FinalClassification' WHEN 9 THEN 'LobbyInfo'
            WHEN 10 THEN 'CarDamage' WHEN 11 THEN 'SessionHistory' ELSE packet_id::text END AS metric,
       count(*) AS packets
FROM f1_telemetry_raw
WHERE id > (SELECT coalesce(max(id), 0) - 250000 FROM f1_telemetry_raw) AND $__timeFilter(received_at)
GROUP BY 1, 2 ORDER BY 1;
```

**Where is it stored?** (Table) - every table on pg-01 with its rows and size.
```sql
SELECT relname AS table_name, n_live_tup AS rows, n_tup_ins AS rows_added_since_restart,
       pg_size_pretty(pg_total_relation_size(relid)) AS size,
       greatest(last_autoanalyze, last_analyze) AS last_checked
FROM pg_stat_user_tables
ORDER BY pg_total_relation_size(relid) DESC;
```

**Database size** (Stat, unit: bytes)
```sql
SELECT pg_database_size('f1') AS size;
```

**Latest runs** (Table) - one row per driver per game session.
```sql
SELECT s.last_seen_at AS last_data, s.driver, s.track_id, s.session_type, s.packets,
       (SELECT count(*) FROM f1_laps l WHERE l.run_id = s.run_id) AS laps,
       s.last_seen_at - s.started_at AS duration
FROM f1_sessions s ORDER BY s.last_seen_at DESC LIMIT 20;
```
Track and session numbers are explained in [DATA.md](DATA.md). Runs with driver `TEST` come from
`start.bat test` (fake game), not from a real race.

### 3. Alert (optional)
*Alerting > Alert rules > New*: data source `f1`, query
`SELECT extract(epoch FROM now() - updated_at) AS age FROM f1_status WHERE name = 'relay'`,
condition **age > 120**, pending period 2 minutes. Only useful while racing: outside racing hours the collector
is usually off, so put the rule on a schedule (notification policy with mute timings) or check it by hand.

## Where everything ends up
| Game data | Table on pg-01 (database `f1`) |
|---|---|
| Every packet, all 12 types, unchanged | `f1_telemetry_raw` (column `payload`), with time, driver, run, packet type and frame |
| Run = one driver in one game session | `f1_sessions` |
| Lap and sector times | `f1_laps` |
| Per official F1 corner: time, speeds, braking point | `f1_corners` |
| Speed / throttle / brake every 2 m of a lap | `f1_lap_traces` |
| What the collector is doing (heartbeat) | `f1_status` |

Every column is explained in [DATA.md](DATA.md).

"""
F1 22 telemetry collector - start here (start.bat runs this file).

Its one job: get ALL game data from the simulator into the database, without losing anything.
- Listens on UDP (default port 20777) for the packets of F1 22                            -> telemetry.py
- Writes every packet unchanged to PostgreSQL on pg-01 (Educloud, through the Educloud VPN), in batches in
  the background, plus an overview of runs, lap/sector times, corners and lap traces       -> db.py
- When the database can't be reached (VPN off, no internet), the data waits on this PC and is sent later
  (data/spool), also after a restart                                                       -> spool.py
- Every driver gets their own "run": changing the driver closes the current run (it is kept in the
  database) and starts a new one, even if the game session simply continues                -> driver_runs.py
- A heartbeat row (f1_status) every 30 seconds, so the infra team sees that data comes in   -> status.py
The website / dashboard is built by the other group on the stored data (docs/DATA.md).
"""
import asyncio
import sys
import threading
import time

from aiohttp import web

import intro
import paths
from db import db_host, db_worker, load_database_url, pending, spool_everything
from driver_runs import console_menu, queue_run_updates, run_updates_loop
from local_api import make_app
from shared import CFG, DRIVERS, GUARD, ROOT, VERSION, db_queue, loop_ref, state
from telemetry import UdpProtocol


async def main():
    udp_port = int(CFG["UDP_PORT"])
    api_port = int(CFG.get("API_PORT") or CFG.get("HTTP_PORT") or 8000)

    loop = asyncio.get_running_loop()
    loop_ref.append(loop)
    if sys.stdin and sys.stdin.isatty():
        threading.Thread(target=console_menu, daemon=True).start()
    udp_host = CFG.get("UDP_HOST", "127.0.0.1").strip() or "127.0.0.1"
    await loop.create_datagram_endpoint(UdpProtocol, local_addr=(udp_host, udp_port))

    runner = web.AppRunner(make_app())
    await runner.setup()
    try:
        await web.TCPSite(runner, "127.0.0.1", api_port).start()
        api_text = f"http://127.0.0.1:{api_port}/api/status  (only on this PC; used by the 'F1 driver' window)"
    except OSError as e:
        api_text = f"NOT started ({e}); the 'F1 driver' window won't work, the rest does"

    print("=" * 66)
    print(f" F1 telemetry collector v{VERSION}")
    print(f" UDP:       listening on {udp_host}:{udp_port}  (in the game: IP 127.0.0.1, port {udp_port})")
    print(f" Database:  {('server ' + db_host() + ' (login from ' + CFG['DB_SOURCE'] + ')') if CFG['DATABASE_URL'] else 'OFF (' + (CFG['DB_SECRET_ERROR'] or 'not configured') + ') - NOTHING is stored'}")
    print(f" Status:    {api_text}")
    print(f" Config:    {ROOT / 'config' / 'config.env'}")
    print(f" Drivers:   {DRIVERS.numbered() or '(none yet)'}")
    print("            change driver: the 'F1 driver' window, or type a number here + Enter")
    print(f" Driver:    {state['driver'] or '(empty)'}")
    print("=" * 66)
    asyncio.create_task(progress())
    asyncio.create_task(run_updates_loop())
    await asyncio.Event().wait()


async def progress():
    """One line every minute in the black window, so you can see at a glance that data goes in."""
    last = 0
    while True:
        await asyncio.sleep(60)
        db = state["db"]
        got = state["total"] - last
        last = state["total"]
        where = ("database OK" if db.get("connected") else f"database NOT reachable ({db.get('error') or '?'})") \
            if db.get("enabled") else "no database login"
        waiting = db.get("spooled", 0)
        print(f"[STATUS] {got:,} packets in the last minute, {db.get('written', 0):,} stored in total, {where}"
              + (f", {waiting:,} waiting on this PC" if waiting else ""), flush=True)


if __name__ == "__main__":
    paths.tidy()                      # files of older versions -> data/ (also data waiting for the database)
    if intro.wanted(CFG, sys.argv):
        intro.play()
    load_database_url()
    if "--driver" in sys.argv:
        name = sys.argv[sys.argv.index("--driver") + 1]
        # TEST (start.bat test) is not added to the list of names in the driver window
        state["driver"] = name if name.upper() == "TEST" else DRIVERS.resolve(name)
    else:
        try:
            if DRIVERS.names:
                print(f"Drivers: {DRIVERS.numbered()}")
                ask = "Who drives first? Number or name (Enter = choose later): "
            else:
                ask = "Driver name (Enter = fill it in later in the 'F1 driver' window): "
            state["driver"] = DRIVERS.resolve(input(ask))
        except EOFError:
            pass
    threading.Thread(target=db_worker, daemon=True).start()
    def save_on_close():
        queue_run_updates()
        spool_everything()
    GUARD.before_exit = save_on_close
    if CFG["DATABASE_URL"]:
        GUARD.install()
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        # Give the database a few seconds to take what is still waiting, then save the rest on this PC
        queue_run_updates()
        end = time.time() + 8
        while state["db"]["connected"] and (len(pending["pkts"]) or db_queue.qsize()) and time.time() < end:
            time.sleep(0.3)
        spool_everything()
        print(f"\nStopped ({state['total']:,} packets received this session).")

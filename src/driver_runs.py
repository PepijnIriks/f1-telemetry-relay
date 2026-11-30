"""
One run per driver: changing the driver name closes the current run (it stays in the database)
and starts a new one, even if the game session simply continues. Also the driver menu in the black window.
The driver can be changed in three places: the small "F1 driver" window, a number in the black window, or
POST /api/driver on http://127.0.0.1:8000 (local_api.py).
"""
import time

from shared import DRIVERS, car, cornerbuf, carry_from, lapstate, loop_ref, runs, sess, state


def new_run(uid, now, carry=None):
    """Starts a new run for game session `uid` with the current driver."""
    run_id = f"{uid}-{int(now * 1000)}"
    runs[uid] = run_id
    old = sess.get(carry) if carry else None
    sess[run_id] = {"uid": uid, "first": now, "last": now, "packets": 0,
                    "track": old["track"] if old else -1, "stype": old["stype"] if old else -1,
                    "tlen": old.get("tlen", 0) if old else 0, "driver": state["driver"], "dirty": True}
    if carry and carry in lapstate:
        prev = lapstate[carry]
        # The lap that is in progress during the switch was driven by two people: it never counts.
        mid_lap = car.get("lap_cur_ms", 0) > 0
        lapstate[run_id] = {"last_ms": prev["last_ms"], "s1": 0, "s2": 0, "invalid": mid_lap, "laps": 0}
    cornerbuf.pop(carry, None)
    return run_id


def queue_run_updates():
    """Sends the overview of every run that changed (driver, track, session type, packets, last seen) to the
    database writer: one row per run in f1_sessions. Runs every 2 seconds in the collector and once more when
    it stops, so the overview always matches the stored packets."""
    from shared import db_queue
    for run_id, m in list(sess.items()):
        if m["dirty"]:
            m["dirty"] = False
            db_queue.put(("meta", run_id, dict(m)))


async def run_updates_loop(interval=2.0):
    import asyncio
    while True:
        await asyncio.sleep(interval)
        if state["db"]["enabled"]:
            queue_run_updates()


def switch_driver(name, now):
    old_name = state["driver"]
    if name == old_name:
        return
    state["driver"] = name
    uid = state.get("uid")
    run_id = runs.get(uid)
    meta = sess.get(run_id)
    if meta is None:
        print(f"[DRIVER] {name or '(empty)'} is now driving (a new run starts with the first game data)")
    elif not meta["driver"]:
        meta["driver"] = name          # the run had no name yet: just give it this name
        meta["dirty"] = True
        print(f"[DRIVER] Current run now belongs to {name}")
    else:
        meta["dirty"] = True           # last write of the old run
        laps = lapstate.get(run_id, {}).get("laps", 0)
        runs.pop(uid, None)            # the new run starts with the next packet of the game
        carry_from[uid] = run_id
        cornerbuf.pop(run_id, None)
        print(f"[DRIVER] {old_name} -> {name or '(empty)'}: run of {old_name} saved "
              f"({laps} lap(s)), a new run for {name or '(empty)'} starts with the next game data")


def console_menu():
    """Change the driver from the black window: type a number (or a new name) and press Enter."""
    while True:
        try:
            line = input()
        except (EOFError, OSError):
            return
        line = line.strip()
        if not line:
            print(f"[DRIVER] Now: {state['driver'] or '(empty)'}.  Choose: {DRIVERS.numbered() or '(no names yet)'}"
                  "  -> type a number or a new name + Enter")
            continue
        name = DRIVERS.resolve(line)
        if loop_ref:
            loop_ref[0].call_soon_threadsafe(switch_driver, name, time.time())

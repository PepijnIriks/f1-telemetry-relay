"""
Settings and shared state of the collector. Every other module imports from here, so there is one copy of:
the config (config/config.env), the run bookkeeping, the queue to the database writer and the close guard
(saves unsent data when the window closes).
"""
import queue
import time

import paths
from close_guard import CloseGuard
from drivers import DriverList

ROOT = paths.ROOT                  # the project folder (used by the other modules)
VERSION = "2.1"                    # shown in the heartbeat (f1_status) and in the black window


def load_config():
    return paths.read_config({"UDP_PORT": "20777", "API_PORT": "8000", "DATABASE_URL": "",
                              "DB_FLUSH_SECONDS": "2", "DB_SOURCE": "", "DB_SECRET_ERROR": ""})


CFG = load_config()

state = {
    "driver": "", "player": 0, "started": time.time(), "total": 0, "bytes": 0, "by_type": {},
    "db": {"enabled": False, "connected": False, "written": 0, "pending": 0, "error": "",
           "last_ok": 0, "hint": ""},
}
# The player's car, as far as the collector needs it: the corner analysis samples speed / throttle / brake
# at every LapData packet, and a driver change in the middle of a lap makes that lap invalid.
car = {"speed": 0, "throttle": 0.0, "brake": 0.0, "lap_cur_ms": 0}
session_info = {}           # track / session type / weather of the session being driven (for the status row)
db_queue = queue.Queue()    # to the database writer (db.py)
sess = {}                   # per-run metadata (f1_sessions), key = run_id
lapstate = {}               # per run: track when a lap is completed
runs = {}                   # game session_uid -> run_id that is currently being recorded
carry_from = {}             # game session_uid -> run_id of the previous driver (until the new run starts)
cornerbuf = {}              # per run: samples of the lap being driven, for the corner analysis


def fmt_ms(ms):
    if not ms or ms <= 0:
        return "-:--.---"
    return f"{int(ms // 60000)}:{(ms % 60000) / 1000:06.3f}"


# Names to choose from (driver window, black window); see src/drivers.py
DRIVERS = DriverList(CFG)
loop_ref = []                  # the asyncio loop (so other threads can hand work to it)

GUARD = CloseGuard()           # see src/close_guard.py

"""
Game data in: receives the UDP packets of F1 22 and hands EVERY packet, unchanged, to the database writer.
On the side it reads just enough of the player's car to complete laps (lap and sector times, corner analysis,
lap trace), so the other group gets those ready-made next to the raw packets.
"""
import asyncio
import struct
import time

from corners import corner_rows, corner_stats, lap_trace, trace_row
from driver_runs import new_run
from f1_format import HEADER, HEADER_FIELDS, LAP_STRUCT, SESSION_TYPES, TEL_STRUCT, TRACKS, WEATHER
from shared import car, carry_from, cornerbuf, db_queue, fmt_ms, lapstate, runs, sess, session_info, state


def parse_telemetry(data, p):
    v = TEL_STRUCT.unpack_from(data, 24 + p * TEL_STRUCT.size)
    car["speed"], car["throttle"], car["brake"] = v[0], round(v[1], 3), round(v[3], 3)


def parse_lap(data, p, uid, meta):
    v = LAP_STRUCT.unpack_from(data, 24 + p * LAP_STRUCT.size)
    last_ms, cur_ms, s1, s2 = v[0], v[1], v[2], v[3]
    lapnum, pit, invalid = v[8], v[9], v[12]
    result_status = v[19]
    car["lap_cur_ms"] = cur_ms

    # samples for the corner analysis (lap distance, lap time, speed, throttle, brake)
    cb = cornerbuf.setdefault(uid, {"lap": lapnum, "s": [], "prev": (None, [])})
    if lapnum != cb["lap"]:
        cb["prev"] = (cb["lap"], cb["s"])
        cb["lap"], cb["s"] = lapnum, []
    if pit == 0:
        cb["s"].append((v[4], cur_ms, car["speed"], car["throttle"], car["brake"]))

    st = lapstate.setdefault(uid, {"last_ms": 0, "s1": 0, "s2": 0, "invalid": False, "laps": 0})
    if s1 > 0:
        st["s1"] = s1
    if s2 > 0:
        st["s2"] = s2
    if invalid:
        st["invalid"] = True
    if last_ms > 0 and last_ms != st["last_ms"]:
        done = lapnum if result_status >= 3 else lapnum - 1
        if done >= 1:
            s3 = last_ms - st["s1"] - st["s2"] if st["s1"] and st["s2"] else 0
            db_queue.put(("lap", (meta["uid"], uid, done, last_ms, st["s1"], st["s2"], max(s3, 0), st["invalid"])))
            samples = cb["s"] if cb["lap"] == done else cb["prev"][1] if cb["prev"][0] == done else []
            stats = corner_stats(samples, meta["track"], meta.get("tlen"))
            if stats:
                db_queue.put(("corners", corner_rows(uid, done, stats)))
            trace = lap_trace(samples, meta.get("tlen"))
            if trace:
                db_queue.put(("trace", trace_row(uid, done, meta["track"], meta.get("tlen"), trace)))
            st["laps"] += 1
            print(f"[LAP] {meta.get('driver') or '(no driver)'}: lap {done} {fmt_ms(last_ms)}"
                  + ("  (invalid)" if st["invalid"] else ""), flush=True)
        st["s1"] = st["s2"] = 0
        st["invalid"] = False
    st["last_ms"] = last_ms


def parse_session(data, meta):
    weather, track_temp, air_temp, total_laps, track_len = struct.unpack_from("<BbbBH", data, 24)
    session_type, track_id = struct.unpack_from("<Bb", data, 30)
    meta["track"] = track_id
    meta["stype"] = session_type
    meta["tlen"] = track_len
    session_info.update({"track": TRACKS.get(track_id, f"Track {track_id}"),
                         "type": SESSION_TYPES.get(session_type, "?"), "weather": WEATHER.get(weather, "?")})


class UdpProtocol(asyncio.DatagramProtocol):
    def datagram_received(self, data, addr):
        if len(data) < HEADER.size:
            return
        now = time.time()
        h = dict(zip(HEADER_FIELDS, HEADER.unpack_from(data)))
        pid = h["packet_id"]
        uid = str(h["session_uid"])
        state["total"] += 1
        state["last_pkt"] = now
        state["bytes"] += len(data)
        state["by_type"][pid] = state["by_type"].get(pid, 0) + 1

        state["uid"] = uid
        run_id = runs.get(uid) or new_run(uid, now, carry=carry_from.pop(uid, None))
        meta = sess[run_id]
        meta["last"] = now
        meta["packets"] += 1
        meta["dirty"] = True

        p = h["player"]
        state["player"] = p
        try:
            if pid == 6:
                parse_telemetry(data, p)
            elif pid == 2:
                parse_lap(data, p, run_id, meta)
            elif pid == 1:
                parse_session(data, meta)
        except struct.error:
            pass

        if state["db"]["enabled"]:
            db_queue.put(("pkt", (now, meta["driver"], uid, pid, h["frame"],
                                  h["session_time"], p, data, run_id)))

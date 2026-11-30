"""
Tiny API on this PC only (http://127.0.0.1:8000), for the small "F1 driver" window:

    GET  /api/driver            who drives now + the names to choose from
    POST /api/driver            {"driver": "Pepijn"} changes the driver (new run), {"remove": "x"} removes a name
    GET  /api/status            what the collector is doing (same as the heartbeat in f1_status)

It only listens on 127.0.0.1: nobody else on the network can reach it or change the driver.
"""
import time

from aiohttp import web

import status
from driver_runs import switch_driver
from shared import DRIVERS, state


async def get_driver(request):
    return web.json_response({"driver": state["driver"], "names": DRIVERS.names})


async def set_driver(request):
    body = await request.json()
    if body.get("remove"):
        DRIVERS.remove(str(body["remove"]))
        return web.json_response({"driver": state["driver"], "names": DRIVERS.names})
    name = DRIVERS.resolve(str(body.get("driver", "")))
    switch_driver(name, time.time())
    return web.json_response({"driver": state["driver"], "names": DRIVERS.names})


async def get_status(request):
    return web.json_response(status.info())


def make_app():
    app = web.Application()
    app.add_routes([
        web.get("/api/driver", get_driver),
        web.post("/api/driver", set_driver),
        web.get("/api/status", get_status),
    ])
    return app

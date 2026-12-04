#!/usr/bin/env python3
"""Logs what the Shelly plug powering this Pi saw: its readings once a minute, and the events its
pi-power script recorded, including those from while the Pi was off.

    pi-plug                  run as a service: log new events and one reading a minute
    pi-plug --once           print the current reading and every recorded event
    pi-plug --setup [JS]     install or update the pi-power script on the plug, and set the
                             plug to switch on when its power returns

The plug's address comes from PLUG_HOST, or failing that from /etc/pi-baseline/plug.env.
"""

import json
import os
import sys
import time
import urllib.request
from datetime import datetime
from pathlib import Path

CONFIG = Path("/etc/pi-baseline/plug.env")


def configured_host() -> str:
    if host := os.environ.get("PLUG_HOST"):
        return host
    try:
        lines = CONFIG.read_text().splitlines()
    except OSError:
        return ""
    for line in lines:
        key, _, value = line.partition("=")
        if key.strip() == "PLUG_HOST":
            return value.strip()
    return ""


HOST = configured_host()
INTERVAL = int(os.environ.get("PI_PLUG_INTERVAL", "60"))
SCRIPT_NAME = "pi-power"
SCRIPT_FILE = Path("/usr/local/share/pi-baseline/pi-plug.js")
KVS_PREFIX = "pi-power."
CHUNK = 1024
SEEN = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/pi-baseline")) / "plug.seen"
WARNING, NOTICE, INFO = 4, 5, 6


class PlugError(Exception):
    pass


def log(level: int, message: str) -> None:
    print(message if sys.stdout.isatty() else f"<{level}>{message}", flush=True)


def fetch(url: str, body: dict | None = None) -> dict:
    data = None if body is None else json.dumps(body).encode()
    try:
        with urllib.request.urlopen(url, data=data, timeout=10) as response:
            return json.load(response)
    except (OSError, ValueError) as e:
        raise PlugError(f"{url}: {e}") from e


def rpc(method: str, **params: object) -> dict:
    reply = fetch(f"http://{HOST}/rpc", {"id": 1, "method": method, "params": params})
    if "error" in reply:
        raise PlugError(f"{method}: {reply['error'].get('message')}")
    return reply["result"]


def script_id() -> int | None:
    for script in rpc("Script.List")["scripts"]:
        if script["name"] == SCRIPT_NAME:
            return script["id"]
    return None


def setup(source: Path) -> None:
    code = source.read_text()
    sid = script_id()
    if sid is None:
        sid = rpc("Script.Create", name=SCRIPT_NAME)["id"]
    else:
        rpc("Script.Stop", id=sid)
    for start in range(0, len(code), CHUNK):
        rpc(
            "Script.PutCode", id=sid, code=code[start : start + CHUNK], append=start > 0
        )
    rpc("Script.SetConfig", id=sid, config={"enable": True})
    rpc("Script.Start", id=sid)
    log(
        INFO,
        f"{SCRIPT_NAME} script installed on {HOST} as script {sid}, started on boot",
    )
    if rpc("Switch.GetConfig", id=0)["initial_state"] != "on":
        rpc("Switch.SetConfig", id=0, config={"initial_state": "on"})
        log(INFO, "plug set to switch on whenever its own power returns")


def events() -> list[dict]:
    items = rpc("KVS.GetMany", match=KVS_PREFIX + "*")["items"]
    return sorted((json.loads(item["value"]) for item in items), key=lambda e: e["n"])


def when(ms: float) -> str:
    return datetime.fromtimestamp(ms / 1000).isoformat(timespec="seconds")


def describe(e: dict) -> tuple[int, str]:
    at = when(e["at"])
    f = {k: f"{v:.1f}" for k, v in e.items() if isinstance(v, int | float) and k != "n"}
    match e["e"]:
        case "off":
            return WARNING, (
                f"{at} Pi load fell from {f['w0']} W to {f['w1']} W; "
                f"mains {f['v']} V, lowest {f['vmin']} V in the minute before"
            )
        case "on":
            return INFO, f"{at} Pi load rose from {f['w0']} W to {f['w1']} W"
        case "sag":
            return WARNING, (
                f"{at} mains sagged to {f['vmin']} V from {f['vref']} V for {f['s']} s"
            )
        case "relay-off":
            return WARNING, f"{at} plug relay switched off (source: {e['src']})"
        case "relay-on":
            return NOTICE, f"{at} plug relay switched on (source: {e['src']})"
        case "start" if e["up"] < 120:
            return (
                WARNING,
                f"{at} plug powered up: its own supply was cut, or it restarted",
            )
        case "start":
            return INFO, f"{at} {SCRIPT_NAME} script started, plug up {e['up']} s"
    return NOTICE, f"{at} unknown event {e}"


def reading() -> tuple[int, str]:
    switch = rpc("Switch.GetStatus", id=0)
    relay = "on" if switch["output"] else "off"
    sid = script_id()
    status = None if sid is None else fetch(f"http://{HOST}/script/{sid}/status")
    if status is None or status["minute"] is None:
        missing = "not installed" if sid is None else "has no full minute yet"
        return NOTICE, (
            f"{switch['apower']}W {switch['voltage']}V {switch['freq']}Hz relay={relay}; "
            f"{SCRIPT_NAME} script {missing}"
        )
    m = status["minute"]
    level = INFO if switch["output"] else WARNING
    return level, (
        f"{m['w']}W ({m['wmin']}-{m['wmax']}) {m['v']}V ({m['vmin']}-{m['vmax']}) "
        f"{switch['freq']}Hz relay={relay}"
    )


def load_seen() -> int:
    try:
        return int(SEEN.read_text())
    except (OSError, ValueError):
        return -1


def save_seen(n: int) -> None:
    try:
        SEEN.write_text(f"{n}\n")
    except OSError as e:
        log(NOTICE, f"could not record progress to {SEEN}: {e}")


def log_new_events(seen: int) -> int:
    recorded = events()
    if recorded and recorded[-1]["n"] < seen:
        seen = -1
    for e in recorded:
        if e["n"] > seen:
            log(*describe(e))
            seen = e["n"]
    return seen


def watch() -> None:
    seen = load_seen()
    reachable = None
    while True:
        try:
            new = log_new_events(seen)
            if new != seen:
                seen = new
                save_seen(seen)
            log(*reading())
            if reachable is False:
                log(INFO, f"plug at {HOST} reachable again")
            reachable = True
        except PlugError as e:
            if reachable is not False:
                log(NOTICE, f"plug unreachable: {e}")
            reachable = False
        time.sleep(INTERVAL)


def main() -> None:
    if not HOST:
        log(INFO, "PLUG_HOST is not set; nothing to watch")
        return
    args = sys.argv[1:]
    try:
        if args[:1] == ["--setup"]:
            setup(Path(args[1]) if len(args) > 1 else SCRIPT_FILE)
        elif args[:1] == ["--once"]:
            print(reading()[1])
            for e in events():
                print(describe(e)[1])
        else:
            watch()
    except PlugError as e:
        log(WARNING, str(e))
        sys.exit(1)


if __name__ == "__main__":
    main()

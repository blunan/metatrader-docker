#!/usr/bin/python3 -I
# status.py: MetaTrader's trading status, read from its own journal (the Journal tab).
#   status.py [--json]                     Report for 'mt status'
#   status.py --health connected|trading   One line for healthcheck.sh; exits 1 when unhealthy
#
# Reads logs/YYYYMMDD.log (UTF-16LE, CRLF) from the cursor that init-mt-access sets at each
# container start, so history from before the start (a day of tick warnings can pass 400 MB)
# is never read. The cursor and the parsed state live in /run/mt/status (abc, 0700). Nothing
# runs inside MetaTrader. It reads the English journal, MetaTrader's default language here.
#
# Login numbers are never kept or printed. The health line also leaves out the server's name,
# since anything with access to Docker's API can read the health log.

import argparse
import contextlib
import fcntl
import json
import os
import re
import stat
import sys
import time
import unicodedata

WINEPREFIX = os.environ.get("WINEPREFIX", "/config/.wine")
MT_DIR = os.path.join(WINEPREFIX, "drive_c", "Program Files", "MetaTrader 5")
LOGS = os.path.join(MT_DIR, "logs")
COMMON_INI = os.path.join(MT_DIR, "Config", "common.ini")
STATE_DIR = "/run/mt/status"
STATE_FILE = os.path.join(STATE_DIR, "state.json")
LOCK_FILE = os.path.join(STATE_DIR, "lock")
LEVEL_FILE = "/run/mt/health-level"

# A disconnect, or no login since MetaTrader started, counts after 10 minutes: demo servers
# drop connections several times a day, and nearly all come back within a minute.
GRACE = 600
# MetaTrader loads the EAs on its charts within seconds of starting; until then none is loaded.
EA_GRACE = 120
# The most one health check reads (it has 3 s); later checks read the rest.
HEALTH_BUDGET = 64 << 20
CHUNK = 4 << 20
# How long a health check waits while 'mt status' reads, before it uses the saved state.
HEALTH_LOCK_WAIT = 2
REPORT_LOCK_WAIT = 60

CRLF = "\r\n".encode("utf-16-le")
JOURNAL_NAME = re.compile(r"\d{8}\.log")
SOURCES = {"Terminal", "Network", "Experts"}
LOGIN = re.compile(r"'\d+': ")
STARTED = re.compile(r"MetaTrader 5 x64 build (\d+) started\b")
AUTHORIZED = re.compile(r"authorized on (.+?) through (.+?)(?: \(ping: ([\d.]+) ms\b[^)]*\))?")
LOST = re.compile(r"connection to (.+) lost|disconnected from (.+)|no connection to (.+)")
LOGIN_FAILED = re.compile(r"authorization on (.+?) failed(?: \((.*)\))?")
PERMISSION = re.compile(r"trading has been (enabled|disabled)\W*(.*)")
EXPERT = re.compile(r"expert (.+) \(([^(),]+),([^(),]+)\) (loaded successfully|removed)")
ALGO = re.compile(r"automated trading is (enabled|disabled)\W*(.*)")


def clean(text, limit=160):
    """Journal text without control or format characters, which could rewrite a terminal."""
    return "".join("?" if unicodedata.category(c)[0] == "C" else c for c in text[:limit])


def event(day, clock, now):
    """When a journal line happened: its file's date and its time, in the container's time zone."""
    stamp = f"{day[:4]}-{day[4:6]}-{day[6:]} {clock[:8]}"
    try:
        t = time.mktime(time.strptime(stamp, "%Y-%m-%d %H:%M:%S"))
    except (ValueError, OverflowError):
        t = now
    # A clock or time zone change can't put a state in the future.
    return {"t": min(t, now), "at": stamp}


def new_session(state, started):
    state.update(session=started, connection=None, account=None, algo=None, eas=[], ea_removed=None)


def apply(state, day, clock, source, message, now):
    """Updates the state with one journal line."""
    login = LOGIN.match(message)
    if login:
        message = message[login.end():]
    if source == "Terminal":
        if m := STARTED.match(message):
            new_session(state, {"build": int(m[1]), **event(day, clock, now)})
    elif source == "Network":
        link = state.get("connection")
        failure = None
        if m := AUTHORIZED.fullmatch(message):
            state["connection"] = {"state": "connected", "server": clean(m[1]), "ping": m[3],
                                   **event(day, clock, now)}
        elif m := LOST.fullmatch(message):
            server, failure = next(g for g in m.groups() if g is not None), ""
        elif m := LOGIN_FAILED.fullmatch(message):
            server, failure = m[1], m[2] or "no reason given"
        elif m := PERMISSION.fullmatch(message):
            state["account"] = {"enabled": m[1] == "enabled", "detail": clean(m[2]),
                                **event(day, clock, now)}
        if failure is not None:
            if link is not None and link["state"] == "disconnected":
                # Keep when the outage began: MetaTrader logs each failed retry.
                since = {"t": link["t"], "at": link["at"]}
            else:
                since = event(day, clock, now)
            state["connection"] = {"state": "disconnected", "server": clean(server),
                                   "login_failed": clean(failure), "detail": clean(message), **since}
    elif source == "Experts":
        if m := EXPERT.fullmatch(message):
            ea = [clean(m[1]), clean(m[2]), clean(m[3])]
            eas = state.setdefault("eas", [])
            if m[4] != "removed":
                eas.append(ea)
            elif ea in eas:
                eas.remove(ea)
                state["ea_removed"] = event(day, clock, now)
        elif m := ALGO.fullmatch(message):
            state["algo"] = {"enabled": m[1] == "enabled", "detail": clean(m[2]),
                             **event(day, clock, now)}


def apply_text(state, day, data, now):
    text = data.decode("utf-16-le", errors="replace").removeprefix("﻿")
    for line in text.split("\r\n"):
        fields = line.split("\t", 4)
        if len(fields) == 5 and fields[3] in SOURCES:
            apply(state, day, fields[2], fields[3], fields[4], now)


def line_end(data):
    """End of the last complete line in data, which starts on a character; -1 if none."""
    at = data.rfind(CRLF)
    # A match at an odd offset straddles two characters: it isn't a line break.
    while at >= 0 and at % 2:
        at = data.rfind(CRLF, 0, at + len(CRLF) - 1)
    return at + len(CRLF) if at >= 0 else -1


def journal_files():
    try:
        names = os.listdir(LOGS)
    except FileNotFoundError:
        return []
    return sorted(n for n in names if JOURNAL_NAME.fullmatch(n))


def read_journal(state, now, budget=None):
    """Applies the complete lines after the cursor, and moves the cursor past them."""
    names = journal_files()
    for index, name in enumerate(names):
        if name < state["file"]:
            continue
        if name != state["file"]:
            state["file"], state["offset"] = name, 0
        path = os.path.join(LOGS, name)
        try:
            info = os.lstat(path)
        except FileNotFoundError:
            continue
        if not stat.S_ISREG(info.st_mode):
            continue
        if info.st_size < state["offset"]:
            # The file was replaced: read it again; its start line begins the session anew.
            state["offset"] = 0
        newest = index == len(names) - 1
        with open(path, "rb") as f:
            while state["offset"] < info.st_size:
                want = min(CHUNK, info.st_size - state["offset"])
                if budget is not None:
                    if budget <= 0:
                        return
                    want = min(want, budget)
                f.seek(state["offset"])
                data = f.read(want)
                end = line_end(data)
                if end < 0:
                    if not newest and state["offset"] + len(data) >= info.st_size:
                        end = len(data)  # A past day's last line, never finished.
                    elif len(data) == CHUNK:
                        end = len(data)  # No line break in 4 MB: not journal lines.
                    else:
                        return  # MetaTrader is still writing this line.
                end -= end % 2
                apply_text(state, name[:8], data[:end], now)
                state["offset"] += end
                if budget is not None:
                    budget -= end


def algo_in_config():
    """Algo Trading as Config/common.ini says ([Experts] Enabled): True, False or None.

    Only used before the session's first toggle: MetaTrader may not save switches it makes
    itself, such as after an account change, while the journal records them all. A new
    installation has no [Experts] section yet, and starts with Algo Trading off.
    """
    try:
        with open(COMMON_INI, "rb") as f:
            raw = f.read(1 << 20)
    except OSError:
        return None
    encoding = "utf-16" if raw[:2] in (b"\xff\xfe", b"\xfe\xff") else "utf-8"
    section = None
    for line in raw.decode(encoding, errors="replace").splitlines():
        line = line.strip()
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip().lower()
        elif section == "experts" and "=" in line:
            key, value = (part.strip() for part in line.split("=", 1))
            if key.lower() == "enabled":
                return {"1": True, "0": False}.get(value)
    return False


def algo_state(state):
    """(enabled, where from): the journal's last toggle, or Config/common.ini before any."""
    if state.get("algo"):
        return state["algo"]["enabled"], "journal"
    return algo_in_config(), "Config/common.ini"


def duration(seconds):
    minutes = int(seconds // 60)
    if minutes < 1:
        return "less than a minute"
    if minutes < 120:
        return f"{minutes} min"
    return f"{minutes // 60} h {minutes % 60} min"


def when(record, now):
    """'10:59', or '2026-11-29 23:50' on another day."""
    day, clock = record["at"].split(" ")
    if day == time.strftime("%Y-%m-%d", time.localtime(now)):
        return clock[:5]
    return f"{day} {clock[:5]}"


def evaluate(state, level, now):
    """(problems, fine): what makes this level unhealthy, and what passed."""
    problems, fine = [], []
    session, link = state.get("session"), state.get("connection")
    if session is None and link is None:
        waited = now - state.get("watching", now)
        if waited < GRACE:
            return problems, ["MetaTrader is starting"]
        problems.append(f"no start line in MetaTrader's journal, {duration(waited)} after MetaTrader was"
                        " first seen running (this check reads the English journal: View > Languages > English)")
        return problems, fine
    if link is not None and link["state"] == "connected":
        fine.append("the trade server is connected")
    else:
        since = link if link is not None else session
        away = now - since["t"]
        if away < GRACE and link is None:
            fine.append(f"the trade server is connecting (MetaTrader started {duration(away)} ago)")
        elif away < GRACE:
            fine.append(f"the trade server is reconnecting (disconnected {duration(away)} ago)")
        elif link is None:
            problems.append(f"no login to the trade server since MetaTrader started, {duration(away)} ago")
        elif link["login_failed"]:
            problems.append(f"the trade server login has failed for {duration(away)} ({link['login_failed']},"
                            f" since {when(link, now)})")
        else:
            problems.append(f"the trade server has been disconnected for {duration(away)}"
                            f" (since {when(link, now)})")
    account = state.get("account")
    if account is not None and not account["enabled"]:
        detail = f" ({account['detail']})" if account["detail"] else ""
        problems.append(f"the account's trading is disabled{detail}")
    if level == "trading":
        enabled, source = algo_state(state)
        if enabled:
            fine.append("Algo Trading is on")
        elif enabled is None:
            problems.append("Algo Trading's state is unknown: no toggle in the journal,"
                            " and Config/common.ini can't be read")
        elif source == "journal":
            problems.append(f"Algo Trading is off (since {when(state['algo'], now)})")
        else:
            problems.append("Algo Trading is off (Config/common.ini)")
        eas = len(state.get("eas", []))
        if eas:
            fine.append(f"{eas} EA{'' if eas == 1 else 's'} loaded")
        elif session is not None and not state.get("ea_removed") and now - session["t"] < EA_GRACE:
            fine.append("the EAs are loading")
        else:
            problems.append("no EA is loaded")
    return problems, fine


def configured_level():
    try:
        with open(LEVEL_FILE, encoding="utf-8") as f:
            return f.read().strip() or "running"
    except FileNotFoundError:
        return "running"


def summary(state, now):
    """The status as a dictionary, for --json and the text report."""
    session, link, account = state.get("session"), state.get("connection"), state.get("account")
    enabled, source = algo_state(state)
    level = configured_level()
    healthy, problems = None, []
    if level in ("connected", "trading"):
        problems = evaluate(state, level, now)[0]
        healthy = not problems
    return {
        "metatrader": session and {"build": session["build"], "started": session["at"]},
        "trade_server": link and {
            "state": link["state"],
            "server": link["server"],
            "since": link["at"],
            "ping_ms": float(link["ping"]) if link.get("ping") else None,
            "detail": link.get("detail"),
        },
        "account_trading": account and {
            "enabled": account["enabled"], "detail": account["detail"], "since": account["at"],
        },
        "algo_trading": {
            "enabled": enabled, "source": source,
            "since": state["algo"]["at"] if state.get("algo") else None,
        },
        "eas": [{"name": n, "symbol": s, "timeframe": tf} for n, s, tf in state.get("eas", [])],
        "health": {"level": level, "healthy": healthy, "problems": problems},
        "journal": {"file": state["file"], "offset": state["offset"]},
    }


def report(state, now):
    s = summary(state, now)
    rows = []
    if s["metatrader"]:
        rows.append(("MetaTrader", f"build {s['metatrader']['build']}, started {s['metatrader']['started']}"))
    else:
        rows.append(("MetaTrader", "no start in its journal since the container started"))
    link = s["trade_server"]
    if link is None:
        rows.append(("Trade server", "not logged in since MetaTrader started"))
    elif link["state"] == "connected":
        ping = f", ping {link['ping_ms']:g} ms" if link["ping_ms"] is not None else ""
        rows.append(("Trade server", f"connected to {link['server']} since {link['since']}{ping}"))
    else:
        rows.append(("Trade server", f"disconnected since {link['since']}: {link['detail']}"))
    account = s["account_trading"]
    if account is None:
        rows.append(("Account", "no word from the trade server yet"))
    else:
        detail = f" ({account['detail']})" if account["detail"] else ""
        rows.append(("Account", f"trading {'enabled' if account['enabled'] else 'disabled'}{detail}"))
    algo = s["algo_trading"]
    state_word = {True: "on", False: "off"}.get(algo["enabled"])
    if state_word is None:
        rows.append(("Algo Trading", "unknown: no toggle in the journal, and Config/common.ini can't be read"))
    elif algo["source"] == "journal":
        rows.append(("Algo Trading", f"{state_word} since {algo['since']}"))
    else:
        rows.append(("Algo Trading", f"{state_word}, from Config/common.ini (no toggle since MetaTrader started)"))
    eas = [f"{ea['name']} ({ea['symbol']},{ea['timeframe']})" for ea in s["eas"]]
    rows.append(("EAs", eas[0] if eas else "none loaded"))
    rows.extend(("", ea) for ea in eas[1:])
    health = s["health"]
    if health["healthy"] is None:
        rows.append(("Health check", f"{health['level']}: MetaTrader and the desktop only"
                                     " (MT_HEALTH=connected or trading adds this status)"))
    elif health["healthy"]:
        rows.append(("Health check", f"{health['level']}: healthy"))
    else:
        rows.append(("Health check", f"{health['level']}: unhealthy: {'; '.join(health['problems'])}"))
    width = max(len(label) for label, _ in rows) + 2
    return "\n".join(f"{label:<{width}}{value}".rstrip() for label, value in rows)


@contextlib.contextmanager
def locked(wait):
    """Holds the state's lock; yields False when another reader keeps it past the wait."""
    fd = os.open(LOCK_FILE, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        deadline = time.monotonic() + wait
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    yield False
                    return
                time.sleep(0.05)
        yield True
    finally:
        os.close(fd)


def load_state():
    with open(STATE_FILE, encoding="utf-8") as f:
        state = json.load(f)
    if not isinstance(state.get("file"), str) or not isinstance(state.get("offset"), int):
        raise ValueError(f"{STATE_FILE} has no cursor")
    return state


def save_state(state):
    new = STATE_FILE + ".new"
    with open(new, "w", encoding="utf-8") as f:
        json.dump(state, f)
    os.replace(new, STATE_FILE)


def main():
    parser = argparse.ArgumentParser(prog="mt status", description="MetaTrader's status, from its journal.")
    parser.add_argument("--json", action="store_true", help="print the status as JSON")
    parser.add_argument("--health", choices=("connected", "trading"), help=argparse.SUPPRESS)
    args = parser.parse_args()
    now = time.time()
    try:
        with locked(HEALTH_LOCK_WAIT if args.health else REPORT_LOCK_WAIT) as mine:
            state = load_state()
            if mine:
                read_journal(state, now, HEALTH_BUDGET if args.health else None)
                if args.health:
                    # The first health check that finds MetaTrader running starts the wait for its journal.
                    state.setdefault("watching", now)
                save_state(state)
    except (OSError, ValueError) as error:
        print(f"MetaTrader's journal couldn't be read: {error}")
        return 2
    if args.health:
        problems, fine = evaluate(state, args.health, now)
        if problems:
            print("; ".join(problems) + ". Details: mt status")
            return 1
        print(", ".join(fine))
        return 0
    if args.json:
        print(json.dumps(summary(state, now), indent=2))
    else:
        print(report(state, now))
    return 0


if __name__ == "__main__":
    sys.exit(main())

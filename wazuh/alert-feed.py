#!/usr/bin/env python3
"""Hands recent Wazuh alerts to the security guard (docs/21), and nothing else.

Runs in a container of its own next to the manager: read-only, no rights, no login
to Wazuh. The alternative, a key for Wazuh's API, could also run commands on every
machine with an agent.

  GET /alerts?since=<unix time>    Authorization: Bearer <key>
"""
import datetime as dt
import gzip
import hmac
import http.server
import json
import os
import re
import sys
import threading
import time
import urllib.parse

LOGS = os.environ.get("ALERTS_DIR", "/logs/alerts")
KEY_FILE = os.environ.get("KEY_FILE", "/key")
PORT = int(os.environ.get("PORT", "8083"))
KEEP = 2000             # alerts per answer
EACH = 150              # of one rule on one machine: a flood there pushes nothing else out
SIZE = 6_000_000        # bytes per answer
ONLY = os.environ.get("ALLOW", "").split()      # addresses that may ask; empty = all
# Low levels, but what the guard's own rules need (aiops/guard.py).
VITAL = {"501", "503", "504", "506", "592", "2947", "5405", "5555", "5901", "5902"}
SKIP = {"sca", "vulnerability-detector", "rootcheck_audit"}     # lists to work through, not events
STAMP = re.compile(r'^\{"timestamp":"([0-9T:.+-]+)"')


def when(text):
    return dt.datetime.strptime(text, "%Y-%m-%dT%H:%M:%S.%f%z").timestamp()


def files(since, now):
    """One file per day (the container's clock); yesterday's is soon compressed."""
    day, last = dt.date.fromtimestamp(since), dt.date.fromtimestamp(now)
    while day <= last:
        base = os.path.join(LOGS, f"{day:%Y}", f"{day:%b}", f"ossec-alerts-{day:%d}.json")
        for path, opener in ((base, open), (base + ".gz", gzip.open)):
            if os.path.exists(path):
                yield path, opener
                break
        day += dt.timedelta(days=1)


def short(value, limit):
    return value if value is None else str(value)[:limit]


def condense(alert, t):
    rule, data, agent = alert.get("rule") or {}, alert.get("data") or {}, alert.get("agent") or {}
    check = alert.get("syscheck") or {}
    if not isinstance(data, dict):
        data = {}
    return {
        "t": t, "agent": short(agent.get("name"), 64), "id": short(agent.get("id"), 8), "from": short(alert.get("location"), 60), "rule": short(rule.get("id"), 12), "level": int(rule.get("level") or 0),
        "what": short(rule.get("description"), 200), "groups": [short(g, 40) for g in (rule.get("groups") or [])[:8]],
        "srcip": short(data.get("srcip"), 64), "user": short(data.get("dstuser") or data.get("srcuser"), 64),
        "log": short(alert.get("full_log"), 800), "file": short(check.get("path"), 300), "change": short(check.get("event"), 20),
        "changed": [short(x, 30) for x in (check.get("changed_attributes") or [])[:10]]}


def vital(item):
    return item["rule"] in VITAL or item["level"] >= 12 or bool({"authentication_success", "syscheck"} & set(item["groups"]))


def read(since, now):
    kinds, listed, total, skipped, newest, broken = {}, {}, 0, 0, 0.0, 0
    for path, opener in files(since, now):
        with opener(path, "rt", errors="replace") as fh:
            for line in fh:
                try:
                    m = STAMP.match(line)
                    t = when(m.group(1)) if m else when(json.loads(line)["timestamp"])
                    newest = max(newest, t)
                    if t <= since:
                        continue
                    item = condense(json.loads(line), t)
                except (ValueError, LookupError, TypeError, AttributeError, RecursionError):
                    broken += 1
                    continue
                total += 1
                skip = SKIP & set(item["groups"])
                if skip:
                    skipped += 1
                    if item["level"] >= 10:     # a serious weakness, not an event
                        key = f"{item['agent']}: {next(iter(skip))}"
                        listed[key] = listed.get(key, 0) + 1
                    continue
                kind = kinds.setdefault((item["agent"], item["rule"]), {"n": 0, "first": [], "last": []})
                kind["n"] += 1
                if len(kind["first"]) < EACH // 2:
                    kind["first"].append(item)
                else:
                    kind["last"] = (kind["last"] + [item])[-(EACH // 2):]
    # Machines take turns, so that a noisy one cannot use up the answer.
    turns = {}
    for (agent, _), k in kinds.items():
        turns.setdefault(agent, []).extend(k["first"] + k["last"])
    for items in turns.values():
        items.sort(key=lambda a: (vital(a), a["level"], a["t"]))
    kept, size = [], 0
    while turns and len(kept) < KEEP and size < SIZE:
        for agent in list(turns):
            item = turns[agent].pop()
            size += len(json.dumps(item))
            kept.append(item)
            if not turns[agent]:
                del turns[agent]
    crowded = {}        # machine -> how many are not in this answer
    for (agent, _), k in kinds.items():
        crowded[agent] = crowded.get(agent, 0) + k["n"]
    for a in kept:
        crowded[a["agent"]] -= 1
    return {"now": now, "newest": newest, "total": total, "crowded": {k: n for k, n in crowded.items() if n > 0},
            "broken": broken, "listed": listed, "alerts": sorted(kept, key=lambda a: a["t"])}


class Feed(http.server.BaseHTTPRequestHandler):
    server_version, sys_version = "feed", ""

    def log_message(self, *args):
        pass

    def answer(self, code, data):
        body = json.dumps(data, ensure_ascii=False).encode(errors="replace")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        with open(KEY_FILE) as fh:
            key = fh.read().strip()
        given = self.headers.get("Authorization") or ""
        if len(key) < 32 or not hmac.compare_digest(given.encode(), f"Bearer {key}".encode()):
            return self.answer(401, {"error": "key"})
        url = urllib.parse.urlsplit(self.path)
        if url.path != "/alerts":
            return self.answer(404, {"error": "path"})
        now = time.time()
        try:
            since = float(urllib.parse.parse_qs(url.query)["since"][0])
            since = min(max(since, now - 26 * 3600), now)
        except (KeyError, ValueError):
            return self.answer(400, {"error": "since"})
        return self.answer(200, read(since, now))


class Server(http.server.ThreadingHTTPServer):
    """Anyone on the LAN can open a connection. None may keep the guard waiting."""
    daemon_threads = True
    slots = threading.BoundedSemaphore(16)

    def verify_request(self, request, client_address):
        return not ONLY or client_address[0] in ONLY

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            return self.shutdown_request(request)
        return super().process_request(request, client_address)

    def process_request_thread(self, request, client_address):
        late = threading.Timer(20, lambda: self.shutdown_request(request))      # for the whole request, not per byte
        late.daemon = True
        late.start()
        try:
            super().process_request_thread(request, client_address)
        finally:
            late.cancel()
            self.slots.release()

    def handle_error(self, request, client_address):
        print("request failed:", sys.exc_info()[0].__name__, file=sys.stderr)


if __name__ == "__main__":
    Feed.timeout = 10
    Server(("0.0.0.0", PORT), Feed).serve_forever()

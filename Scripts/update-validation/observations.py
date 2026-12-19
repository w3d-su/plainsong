"""Read hosted update probes and independently witness each loopback request."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import math
import re
import socket
from statistics import median
import threading
import time
from urllib.parse import urlsplit
import uuid


def uptime():
    if hasattr(time, "CLOCK_UPTIME_RAW"):
        return time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
    return time.monotonic_ns()


class HeldRequest(BaseHTTPRequestHandler):
    timeout = 3

    def do_GET(self):
        record = {"path": urlsplit(self.path).path, "agent": self.headers.get("User-Agent", ""),
                  "pid": self.headers.get("X-Plainsong-Host"), "start": uptime()}
        self.server.requests.append(record)
        self.connection.settimeout(0.05)
        try:
            while not self.server.finished.is_set():
                try:
                    if self.connection.recv(1):
                        record["unexpected_data"] = True
                    break
                except socket.timeout:
                    continue
        except ConnectionError:
            pass
        finally:
            record["end"] = uptime()

    def log_message(self, *args):
        pass


class FeedServer(ThreadingHTTPServer):
    def process_request(self, request, client_address):
        self.handlers.submit(self.process_request_thread, request, client_address)

    @contextmanager
    def observe(self):
        self.requests = []
        self.finished = threading.Event()
        with ThreadPoolExecutor() as self.handlers:
            worker = threading.Thread(target=self.serve_forever, args=(0.05,))
            worker.start()
            try:
                yield self.requests
            finally:
                self.shutdown()
                self.finished.set()
                worker.join()


def recovery_evidence(prepare, relaunch):
    pattern = r"U-G5 (\w+) pid=(\d+) id=([0-9A-F-]+) revision=(\d+) bytes=(\d+) sha256=([0-9a-f]{64})$"
    first = re.findall(pattern, prepare, re.MULTILINE)
    second = re.findall(pattern, relaunch, re.MULTILINE)
    if prepare.count("U-G5 ") != 2 or relaunch.count("U-G5 ") != 1 or \
            [row[0] for row in first] != ["refused", "accepted"] or [row[0] for row in second] != ["restored"]:
        raise ValueError("expected refused and accepted, then restored in a separate test run")
    pids = [int(row[1]) for row in first + second]
    if min(pids) <= 0 or pids[0] != pids[1] or pids[0] == pids[2]:
        raise ValueError("recovery relaunch requires a fresh process")
    if len({row[2:] for row in first + second}) != 1:
        raise ValueError("recovery ID, revision, source length or SHA-256 changed")
    _, pid, identifier, revision, length, digest = first[0]
    if not int(length) or not int(revision):
        raise ValueError("expected a nonempty edited recovery record")
    return {"id": str(uuid.UUID(identifier)), "revision": int(revision), "source_bytes": int(length),
            "source_sha256": digest, "first_pid": int(pid), "relaunch_pid": int(second[0][1])}


def observation(log, requests, arm, workload, path):
    lines = [line.split("U-G8 ", 1)[1] for line in log.splitlines() if "U-G8 " in line]
    if len(lines) != 1:
        raise ValueError("expected exactly one U-G8 sample")
    match = re.fullmatch(r"([AB]) (typing|memory|smoke) pid=(\d+) start=(\d+) end=(\d+) values=(\S*)", lines[0])
    if not match or match.groups()[:2] != (arm, workload):
        raise ValueError("wrong arm, workload or sample format")
    pid, start, end = map(int, match.groups()[2:5])
    if not 0 < start < end or not pid:
        raise ValueError("invalid host measurement interval")
    if len(requests) != int(arm == "B"):
        raise ValueError(f"unexpected request count for {arm}: {len(requests)}")
    for request in requests:
        if request["path"] != path or "Sparkle/" not in request["agent"] or request.get("unexpected_data"):
            raise ValueError("unexpected feed request")
        if request["pid"] != str(pid):
            raise ValueError("feed request came from a different process")
        if not 0 < request["start"] < start < end < request["end"]:
            raise ValueError("feed request did not span the full measurement")
    values = [float(value) for value in match[6].split(",")] if match[6] else []
    if any(value < 0 or not math.isfinite(value) for value in values):
        raise ValueError("invalid timing or memory value")
    if workload == "smoke":
        if values:
            raise ValueError("unexpected measurement in request smoke test")
        metrics = {}
    elif workload == "typing":
        ordinary, pair, *marked = values
        if len(marked) != 4:
            raise ValueError("expected three marked updates and a commit")
        metrics = {"ordinary_ms": ordinary, "pair_ms": pair, "marked_max_ms": max(marked)}
    else:
        host, helpers, count = values
        if not host or not count.is_integer():
            raise ValueError("invalid host RSS or helper count")
        metrics = {"host_rss_mib": host, "helper_rss_mib": helpers, "helper_count": int(count)}
    return {"arm": arm, "workload": workload, "pid": pid, "start": start, "end": end,
            "requests": requests, "values": values, "metrics": metrics}


def summary(samples, pairs):
    result = {}
    for workload in ("typing", "memory"):
        rows = [row for row in samples if row["workload"] == workload]
        expected = [(pair, arm) for pair in range(1, pairs + 1) for arm in order(pair)]
        if [(row["pair"], row["arm"]) for row in rows] != expected or not rows:
            raise ValueError(f"incomplete or out-of-order pairs for {workload}")
        for metric in rows[0]["metrics"]:
            off, on = ([row["metrics"][metric] for row in rows if row["arm"] == arm] for arm in "AB")
            deltas = [after - before for before, after in zip(off, on)]
            result[metric] = {"A_median": median(off), "B_median": median(on),
                              "A_max": max(off), "B_max": max(on),
                              "paired_B_minus_A_median": median(deltas), "B_higher": sum(d > 0 for d in deltas)}
    return result


def order(pair):
    return "AB" if pair % 2 else "BA"

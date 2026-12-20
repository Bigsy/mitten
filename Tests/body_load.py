"""Load check for complete bodies: the pinned engine with the spool on and off, run by hand.

Paired runs without and with the spool, --rounds times (3 by default), each of 100 flows a
second for --seconds (30 by default): 86 small JSON responses, 9 gzip JSON responses
and five chunked downloads (5 MiB by default) each second, through a loopback reverse proxy
with the addon's real hooks. A thread deletes completed spool files after two seconds, as the app's session limit
would. Compare p95 latency and stalls over 50 ms within each pair. A timing regression must
recur in a majority of pairs (at least two). Isolated misses give a warning. Throughput, memory,
request errors and body completeness are checked separately. Optionally report receipt latency
at host decoded-batch publication time, where frames in the same batch share a timestamp.
"""
import argparse
from collections import Counter
from dataclasses import dataclass
import concurrent.futures
import contextlib
import gzip
import http.client
import http.server
import json
import os
import re
from pathlib import Path
from statistics import median
from typing import Optional
import subprocess
import sys
import socket
import tempfile
import threading
import time
from urllib.parse import urlsplit

from origin_helpers import (ENGINE_HOOKS, EventReader, assert_clean_log, event_listener, lease_port,
                            limits, serve, spawn_engine)
from spool_reader import disk_size

MiB = 1024 * 1024
STALL_MS = 50
KINDS = ("small", "large", "download")
LIMITS = limits(floor=2048 * MiB)
DRAIN_TIMEOUT = 5
CLIENT_GRACE = 30
SCHEDULE_LATE_MS = 50
SCHEDULE_MAX_LATE_FRACTION = .05
MARKER_HEADER = "X-Mitten-Load"
FLOW_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
SMALL = json.dumps({"items": ["x" * 60 for _ in range(28)]}).encode()[:2048]
LARGE = gzip.compress(json.dumps([{"id": index, "note": os.urandom(48).hex()} for index in range(2600)]).encode())[:256 * 1024]
DOWNLOAD = os.urandom(5 * MiB)
PAYLOADS = {"small": SMALL, "large": LARGE, "download": DOWNLOAD}


def schedule(seconds, marker):
    paths = {}
    for tick in range(seconds * 100):
        position = tick % 100
        kind = "download" if position % 20 == 0 else ("large" if position % 11 == 1 else "small")
        paths[f"/{kind}/{marker}/{tick}"] = kind
    return paths


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        server = self.server
        arrived = time.monotonic()
        with server.receipts:
            server.arrivals.append((self.path, arrived))
        kind = server.paths.get(self.path)
        if kind is None:
            self.send_error(404)
            return
        payload = server.payloads[kind]
        self.send_response(200)
        self.send_header(MARKER_HEADER, self.path)
        if kind == "download":
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for start in range(0, len(payload), 64 * 1024):
                part = payload[start:start + 64 * 1024]
                self.wfile.write(b"%x\r\n" % len(part) + part + b"\r\n")
            self.wfile.write(b"0\r\n\r\n")
        else:
            self.send_header("Content-Type", "application/json")
            if kind == "large":
                self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        with server.receipts:
            server.completed.append((self.path, len(payload)))
            server.receipts.notify_all()

    def log_message(self, *_):
        pass


class Server(http.server.ThreadingHTTPServer):
    # 100 new connections a second overflow the default backlog of 5.
    request_queue_size = 512
    daemon_threads = True

    def __init__(self, address, paths, payloads=PAYLOADS):
        self.paths = paths
        self.payloads = payloads
        self.receipts = threading.Condition()
        self.arrivals = []
        self.completed = []
        super().__init__(address, Origin)

    def wait_for_receipts(self):
        with self.receipts:
            return self.receipts.wait_for(lambda: len(self.completed) >= len(self.paths), DRAIN_TIMEOUT)


@dataclass(frozen=True)
class FetchResult:
    path: str
    latency: float
    schedule_wait: float
    status: int
    size: int
    marker: Optional[str]
    payload_matches: bool

    def valid(self):
        return self.status == 200 and self.marker == self.path and self.payload_matches


class ActiveClients:
    """Release active response reads if the load window's overall deadline expires."""
    def __init__(self):
        self.lock = threading.Lock()
        self.sockets = set()
        self.aborted = False

    def add(self, connection):
        with self.lock:
            if self.aborted:
                return False
            self.sockets.add(connection)
            return True

    def remove(self, connection):
        with self.lock:
            self.sockets.discard(connection)

    def abort(self):
        with self.lock:
            self.aborted = True
            connections = list(self.sockets)
        for connection in connections:
            with contextlib.suppress(OSError):
                connection.shutdown(socket.SHUT_RDWR)


def fetch(port, path, payload, due, deadline, active):
    started = time.monotonic()
    remaining = deadline - started
    if remaining <= 0:
        return FetchResult(path, 0, max(0.0, started - due), -1, 0, None, False)
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=min(CLIENT_GRACE, remaining))
    status, marker, content, connection = -1, None, b"", None
    try:
        client.connect()
        connection = client.sock
        if active.add(connection):
            client.request("GET", path)
            response = client.getresponse()
            status, marker = response.status, response.getheader(MARKER_HEADER)
            content = response.read()
    except (OSError, http.client.HTTPException):
        status = -1
    finally:
        if connection is not None:
            active.remove(connection)
        client.close()
    latency = time.monotonic() - started
    return FetchResult(path, latency, max(0.0, started - due), status, len(content), marker, content == payload)


def run_clients(port, paths, began, seconds, payloads=PAYLOADS):
    deadline = began + seconds + CLIENT_GRACE
    active = ActiveClients()
    with concurrent.futures.ThreadPoolExecutor(max_workers=96) as pool:
        futures = []
        deadline_met = False
        try:
            for tick, (path, kind) in enumerate(paths.items()):
                due = began + tick / 100
                time.sleep(max(0.0, due - time.monotonic()))
                if time.monotonic() >= deadline:
                    break
                futures.append(pool.submit(fetch, port, path, payloads[kind], due, deadline, active))
            _, unfinished = concurrent.futures.wait(futures, timeout=max(0.0, deadline - time.monotonic()))
            deadline_met = not unfinished and len(futures) == len(paths) and time.monotonic() <= deadline
        finally:
            if not deadline_met:
                for future in futures:
                    future.cancel()
                active.abort()
        results = [future.result() for future in futures if not future.cancelled()]
    return results, deadline_met


def schedule_metrics(results):
    starts = len(results)
    late = sum(result.schedule_wait * 1000 > SCHEDULE_LATE_MS for result in results)
    return {"starts": starts, "lateStarts": late, "lateFraction": round(late / starts, 4) if starts else 0,
            "valid": starts > 0 and late <= starts * SCHEDULE_MAX_LATE_FRACTION}


def origin_arrival_delays(paths, arrivals, began):
    due = {path: began + tick / 100 for tick, path in enumerate(paths)}
    by_kind = {kind: [] for kind in KINDS}
    for path, arrived in arrivals:
        if path in due:
            by_kind[paths[path]].append(max(0.0, arrived - due[path]))
    return by_kind


def stored_bodies(events):
    for event in events:
        if event["type"] == "stored":
            yield from event["bodies"]


class Evictions:
    """Retire only closed response files whose complete receipts have reached the app."""
    def __init__(self):
        self.offset = 0
        self.pending = {}
        self.evicted = {}

    def collect(self, app, spool, now):
        with app.condition:
            events = app.events[self.offset:]
            self.offset += len(events)
        for body in stored_bodies(events):
            flow_id = body.get("flowID")
            if (not isinstance(flow_id, str) or not FLOW_ID.fullmatch(flow_id)
                    or body.get("side") != "response" or body.get("complete") is not True):
                continue
            name = f"{flow_id}.response"
            if name not in self.evicted:
                self.pending.setdefault(name, now + 2)
        for name, due in list(self.pending.items()):
            if now < due:
                continue
            file = spool / name
            try:
                size = file.stat().st_size
                file.unlink()
            except OSError:
                # Account only successful deletions. Any unaccounted missing file fails the ledger.
                continue
            self.evicted[name] = size
            self.pending.pop(name)


def percentile(values, fraction):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(fraction * len(ordered)))] if ordered else 0.0


def loop_metrics(recorded, start, elapsed):
    """Count all late ticks during load, including those outside the retained top five."""
    end = start + elapsed
    pauses = recorded["collections"]
    longest = max((min(b, end) - max(a, start) for a, b in pauses if a <= end and b >= start), default=0)
    stalls, collected = [], []
    for at, lag in recorded["lags"]:
        if start <= at <= end:
            # The tick may have been due before the load window. Attribute only overlap,
            # allowing 5 ms clock jitter, since we cannot determine causality from timestamps.
            during_gc = any(a - .005 <= at and at - lag <= b + .005 for a, b in pauses)
            (collected if during_gc else stalls).append(lag * 1000)
    stalls.sort(reverse=True)
    collected.sort(reverse=True)
    return {
        "maxLoopLagMs": round(max(stalls, default=0), 1),
        "stallsOverTarget": sum(ms > STALL_MS for ms in stalls),
        "collectionStallsOverTarget": sum(ms > STALL_MS for ms in collected),
        "allStallsOverTarget": sum(ms > STALL_MS for ms in stalls + collected),
        "maxAllLoopLagMs": round(max(stalls + collected, default=0), 1),
        "worstStallsMs": [round(ms, 1) for ms in stalls[:5]],
        "worstCollectionStallsMs": [round(ms, 1) for ms in collected[:3]],
        "longestCollectionMs": round(longest * 1000, 1),
    }


def event_path(event):
    url = event.get("url")
    if isinstance(url, str):
        try:
            parsed = urlsplit(url)
            if not parsed.query and not parsed.fragment:
                return parsed.path
        except ValueError:
            pass
    return ""


def response_marker(event):
    values = [value for name, value in event.get("response", {}).get("headers", [])
              if name.lower() == MARKER_HEADER.lower()]
    return values[0] if len(values) == 1 else None


class ReceiptTimes:
    """Host publication times for unique marked responses and their complete stored records."""
    def __init__(self, paths, payloads):
        self.paths = paths
        self.payloads = payloads
        self.responses = {}
        self.seen_paths = set()
        self.stored = {}

    def observe(self, events, now):
        for event in events:
            if event["type"] == "response":
                path, flow = event_path(event), event.get("flowID")
                if (path in self.paths and path not in self.seen_paths and isinstance(flow, str)
                        and FLOW_ID.fullmatch(flow) and flow not in self.responses
                        and event.get("status") == 200 and response_marker(event) == path):
                    self.responses[flow] = (path, now)
                    self.seen_paths.add(path)
            elif event["type"] == "stored":
                for body in event["bodies"]:
                    flow = body.get("flowID")
                    if flow not in self.responses or flow in self.stored or body.get("side") != "response":
                        continue
                    path, _ = self.responses[flow]
                    size = len(self.payloads[self.paths[path]])
                    if (body.get("complete") is True and "reason" not in body
                            and body.get("bytes") == size and body.get("diskBytes") == disk_size(size)):
                        self.stored[flow] = now

    def summarize(self, clients, began):
        due = {path: began + tick / 100 for tick, path in enumerate(self.paths)}
        starts = {result.path: due[result.path] + result.schedule_wait for result in clients
                  if result.path in due and result.valid()}
        lags = {kind: [] for kind in KINDS}
        from_start = {kind: [] for kind in KINDS}
        for flow, stored in self.stored.items():
            path, response = self.responses[flow]
            if path not in starts or stored < response or stored < starts[path]:
                continue
            kind = self.paths[path]
            lags[kind].append((stored - response) * 1000)
            from_start[kind].append((stored - starts[path]) * 1000)
        return {kind: {"evidenceCount": len(lags[kind]),
                       "storedP50ms": round(percentile(lags[kind], .5), 2) if lags[kind] else None,
                       "storedP95ms": round(percentile(lags[kind], .95), 2) if lags[kind] else None,
                       "storedP99ms": round(percentile(lags[kind], .99), 2) if lags[kind] else None,
                       "storedMaxMs": round(max(lags[kind]), 2) if lags[kind] else None,
                       "storedFromStartP95ms": round(percentile(from_start[kind], .95), 2) if from_start[kind] else None}
                for kind in KINDS}


def integrity(paths, clients, origin_requests, origin_completed, events, spool_on, evicted, retained, payloads=PAYLOADS):
    """Match each scheduled path, client and origin receipt to one bridge flow and its disk record."""
    checks = {}

    def compare(name, expected, observed):
        expected, observed = Counter(expected), Counter(observed)
        missing, extra = expected - observed, observed - expected
        checks[name] = dict(expected=sum(expected.values()), observed=sum(observed.values()),
                            missing=sum(missing.values()), extra=sum(extra.values()))
        if missing or extra:
            # Expected markers and IDs are fixture-owned. Never print an unexpected event's values.
            checks[name]["examples"] = list(missing)[:5] + [key for key in extra if key in expected][:5]

    byte_counts = {path: len(payloads[kind]) for path, kind in paths.items()}
    compare("clientRequests", paths.keys(), (result.path for result in clients))
    compare("clientResponses", byte_counts.items(), ((result.path, result.size) for result in clients if result.valid()))
    compare("originRequests", paths.keys(), origin_requests)
    compare("originResponses", byte_counts.items(), origin_completed)

    heads, request_bodies, responses = [], [], []
    for event in events:
        if event["type"] == "request":
            flow = event.get("flowID")
            if "url" in event:
                path = event_path(event)
                if (isinstance(flow, str) and FLOW_ID.fullmatch(flow) and event.get("method") == "GET"
                        and "headers" in event.get("request", {})):
                    heads.append((path, flow))
                else:
                    heads.append(("", ""))
            elif "body" in event.get("request", {}):
                request_bodies.append(flow)
            else:
                request_bodies.append(None)
        elif event["type"] == "response":
            path = event_path(event)
            if event.get("status") == 200 and response_marker(event) == path:
                responses.append((path, event.get("flowID")))
            else:
                responses.append(("", ""))
    compare("bridgeRequestHeads", paths.keys(), (path for path, _ in heads))
    flows = {flow: path for path, flow in heads if path in paths}
    compare("bridgeUniqueIDs", flows.keys(), (flow for _, flow in heads))
    compare("bridgeRequestBodies", flows.keys(), request_bodies)
    compare("bridgeResponses", ((path, flow) for flow, path in flows.items()), responses)
    compare("bridgeErrors", (), (None for event in events if event["type"] in ("error", "diagnostic")))

    records = list(stored_bodies(events))
    expected_stored = {flow: byte_counts[path] for flow, path in flows.items()} if spool_on else {}
    compare("storedRecords", ((flow, "response") for flow in expected_stored),
            ((body.get("flowID"), body.get("side")) for body in records))
    compare("storedCompleteBytes", ((flow, size, disk_size(size)) for flow, size in expected_stored.items()),
            ((body.get("flowID"), body.get("bytes"), body.get("diskBytes")) for body in records
             if body.get("side") == "response" and body.get("complete") is True and "reason" not in body))
    compare("spoolFiles", ((f"{flow}.response", disk_size(size)) for flow, size in expected_stored.items()),
            [*evicted.items(), *retained.items()])
    complete = checks["storedCompleteBytes"]["expected"] - checks["storedCompleteBytes"]["missing"]
    return checks, complete


def wait_for_responses(app, count):
    with app.condition:
        app.condition.wait_for(lambda: app.ended or app.frame_counts["response"] >= count, DRAIN_TIMEOUT)
        return app.frame_counts["response"] >= count


def flush(app, marker):
    try:
        app.send_command(f"drain-{marker}", "flush")
        answer = app.wait(lambda event: event["type"] == "answer" and event.get("id") == f"drain-{marker}",
                          timeout=DRAIN_TIMEOUT)
        return answer.get("ok") is True
    except (OSError, AssertionError):
        return False


def close_reader(app):
    if app.thread.is_alive():
        with contextlib.suppress(OSError):
            app.connection.shutdown(socket.SHUT_RDWR)
        app.thread.join(DRAIN_TIMEOUT)


class InterruptedRun(Exception):
    def __init__(self, reason, marker, reader):
        self.details = {"reason": reason, "marker": marker, "eventReader": reader}


@contextlib.contextmanager
def report_reader_failures(app, marker):
    try:
        yield
    except InterruptedRun:
        raise
    except Exception as error:
        raise InterruptedRun(type(error).__name__, marker, app.diagnostics()) from None


def run(engine, seconds, spool_on, root, *, receipt_times=False, payloads=PAYLOADS):
    root.mkdir()
    marker = f"{root.name}-{os.urandom(6).hex()}"
    paths = schedule(seconds, marker)
    receipts = ReceiptTimes(paths, payloads) if receipt_times else None
    spool = root / "spool"
    spool.mkdir(mode=0o700)
    with contextlib.ExitStack() as resources:
        server = serve(resources, Server(("127.0.0.1", 0), paths, payloads))
        listener = event_listener(resources, root / "events", timeout=20)
        lag_file = root / "lag"
        harness = root / "hooks.py"
        harness.write_text(
            "import json, os, runpy, threading, time\n" + ENGINE_HOOKS +
            f"_, bridge = engine_hooks['make_bridge']({marker!r}, {str(root)!r})\n"
            "globals().update(engine_hooks['hooks'](bridge, 'requestheaders', 'request', 'responseheaders', 'response', 'error'))\n"
            "lags = []\nimport gc\ncollections = []\nstarted = [0.0]\n"
            "def collected(phase, info):\n"
            "    if phase == 'start': started[0] = time.monotonic()\n"
            "    else: collections.append((started[0], time.monotonic()))\n"
            "gc.callbacks.append(collected)\n"
            "def tick(expected):\n"
            "    now = time.monotonic()\n"
            "    lag = now - expected\n"
            "    if lag > 0.005: lags.append((now, lag))\n"
            "    bridge.loop.call_later(0.01, tick, time.monotonic() + 0.01)\n"
            "def done():\n"
            f"    open({str(lag_file)!r}, 'w').write(json.dumps({{'lags': lags, 'collections': collections}}))\n"
            "    bridge.done()\n"
            "def running():\n"
            f"    engine_hooks['serve_events'](bridge, {str(root / 'events')!r})\n"
            + (f"    bridge.open_spool({str(spool)!r}, {LIMITS!r}, os.urandom(32))\n" if spool_on else "")
            + "    threading.Thread(target=bridge.watch_parent, daemon=True).start()\n"
            "    bridge.loop.call_later(0.01, tick, time.monotonic() + 0.01)\n"
            "    bridge.send_ready()\n")
        port = lease_port(resources)
        log = root / "engine.log"
        proxy = spawn_engine(resources, [
            engine, "--mode", f"reverse:http://127.0.0.1:{server.server_address[1]}@127.0.0.1:{port}",
            "--set", "stream_large_bodies=64k", "--set", "store_streamed_bodies=false", "--set", "flow_detail=0",
            "--set", f"confdir={root / 'conf'}", "-s", harness], log)
        connection = resources.enter_context(listener.accept()[0])
        app = EventReader(connection, on_batch=receipts.observe if receipts is not None else None)
        resources.callback(close_reader, app)
        resources.enter_context(report_reader_failures(app, marker))
        try:
            ready = app.wait(lambda event: event["type"] == "ready", timeout=20)
        except AssertionError:
            raise InterruptedRun("readyTimedOut", marker, app.diagnostics()) from None
        if (ready.get("sessionID") != marker or
                (ready.get("spool") != 2 if spool_on else "spool" in ready)):
            raise InterruptedRun("wrongReadyModeOrSession", marker, app.diagnostics())
        time.sleep(1.0)

        rss = [0]
        rss_samples = [0]
        sampling_errors = []
        sampling = threading.Event()

        def sample():
            try:
                while not sampling.is_set():
                    result = subprocess.run(["ps", "-o", "rss=", "-p", str(proxy.pid)], capture_output=True,
                                            text=True, timeout=DRAIN_TIMEOUT, check=True)
                    size = int(result.stdout.strip()) * 1024
                    if size <= 0:
                        raise ValueError("invalid RSS")
                    rss[0] = max(rss[0], size)
                    rss_samples[0] += 1
                    sampling.wait(0.5)
            except Exception:
                sampling_errors.append("rss")

        evictions = Evictions()

        def evict():
            try:
                while not sampling.is_set():
                    evictions.collect(app, spool, time.monotonic())
                    sampling.wait(0.5)
            except Exception:
                sampling_errors.append("eviction")

        threads = [threading.Thread(target=target, daemon=True) for target in (sample, evict)]
        for thread in threads:
            thread.start()
        began = time.monotonic()
        try:
            results, deadline_met = run_clients(port, paths, began, seconds, payloads)
            elapsed = time.monotonic() - began
        finally:
            sampling.set()
            for thread in threads:
                thread.join(DRAIN_TIMEOUT)
        drain_started = time.monotonic()
        # The last client may finish before the origin or bridge has recorded its response.
        origin_drained = server.wait_for_receipts()
        responses_drained = wait_for_responses(app, len(paths))
        flushed = flush(app, marker)
        drain_elapsed = time.monotonic() - drain_started
        # Keep reading until the engine closes its end. This detects late duplicates and partial frames.
        proxy.terminate()
        exit_code = proxy.wait(15)
        app.thread.join(DRAIN_TIMEOUT)
        reader = app.diagnostics()
        events = app.seen()
        try:
            assert_clean_log(log)
            log_clean = True
        except AssertionError:
            log_clean = False
        retained = {entry.name: entry.stat().st_size for entry in spool.iterdir()}
        with server.receipts:
            checks, complete = integrity(paths, results, (path for path, _ in server.arrivals),
                                         server.completed, events, spool_on, evictions.evicted, retained, payloads)
            arrival_delays = origin_arrival_delays(paths, server.arrivals, began)
        # Stalls during the load window only: engine startup and the drain are outside the comparison.
        recorded = json.loads(lag_file.read_text())
        successful = [result for result in results if result.valid()]
        summary = {"spool": spool_on, "marker": marker, "scheduled": len(paths), "flows": len(successful),
                   "errors": len(results) - len(successful), "seconds": round(elapsed, 2),
                   "schedule": schedule_metrics(results), "clientDeadlineMet": deadline_met,
                   "throughputMiBps": round(sum(result.size for result in successful) / elapsed / MiB, 2),
                   "rssMiB": round(rss[0] / MiB, 1), "rssSamples": rss_samples[0],
                   "samplingErrors": sampling_errors, **loop_metrics(recorded, began, elapsed),
                   "stored": complete, "spoolMiB": round((sum(evictions.evicted.values()) + sum(retained.values())) / MiB, 1),
                   "evictedFiles": len(evictions.evicted), "retainedFiles": len(retained),
                   "integrity": checks, "eventReader": reader, "engineLogClean": log_clean, "engineExitCode": exit_code,
                   "drained": {"origin": origin_drained, "responses": responses_drained, "flush": flushed,
                               "seconds": round(drain_elapsed, 2)},
                   "readyFrames": sum(event["type"] == "ready" for event in events),
                   "flushAnswers": sum(event["type"] == "answer" and event.get("id") == f"drain-{marker}"
                                       for event in events),
                   "sessionMatches": all(event.get("sessionID") == marker for event in events),
                   "samplingStopped": all(not thread.is_alive() for thread in threads)}
        for kind in KINDS:
            latencies = [result.latency for result in successful if paths[result.path] == kind]
            waits = [result.schedule_wait for result in results if paths[result.path] == kind]
            arrivals = arrival_delays[kind]
            summary[kind] = {"count": len(latencies), "wireBytes": len(payloads[kind]),
                             "p50ms": round(percentile(latencies, .5) * 1000, 2),
                             "p95ms": round(percentile(latencies, .95) * 1000, 2),
                             "scheduleWaitP50ms": round(percentile(waits, .5) * 1000, 2),
                             "scheduleWaitP95ms": round(percentile(waits, .95) * 1000, 2),
                             "scheduleWaitMaxMs": round(max(waits, default=0) * 1000, 2),
                             "originArrivalP50ms": round(percentile(arrivals, .5) * 1000, 2),
                             "originArrivalP95ms": round(percentile(arrivals, .95) * 1000, 2),
                             "originArrivalMaxMs": round(max(arrivals, default=0) * 1000, 2)}
        if receipts is not None:
            with app.condition:
                timings = receipts.summarize(results, began)
            for kind in KINDS:
                summary[kind].update(timings[kind])
        return summary


def aggregate(runs):
    count = sum(run["stallsOverTarget"] for run in runs)
    all_stalls = sum(run["allStallsOverTarget"] for run in runs)
    elapsed = sum(run["seconds"] for run in runs)
    return {
        "medianP95ms": {kind: median(run[kind]["p95ms"] for run in runs) for kind in KINDS},
        "stallsOverTarget": count,
        "stallsPerMinute": round(60 * count / elapsed, 2),
        "collectionStallsOverTarget": sum(run["collectionStallsOverTarget"] for run in runs),
        "allStallsOverTarget": all_stalls,
        "allStallsPerMinute": round(60 * all_stalls / elapsed, 2),
    }


def assess(off_runs, on_runs, receipt_times=False):
    if not off_runs or len(off_runs) != len(on_runs):
        raise ValueError("Expected complete pairs of spool-off and spool-on runs")
    failures, warnings = [], []
    pairs = len(on_runs)
    required = max(2, pairs // 2 + 1)
    misses = {kind: [] for kind in KINDS}
    misses["loop"] = []
    all_loop_misses = []
    for index, (off, on) in enumerate(zip(off_runs, on_runs), 1):
        for kind in KINDS:
            baseline = off[kind]["p95ms"]
            if on[kind]["p95ms"] > max(baseline * 1.10, baseline + 5):
                misses[kind].append(index)
        # Equal workloads. Check both frequency and severity against the adjacent control.
        if (on["stallsOverTarget"] > off["stallsOverTarget"] or
                on["maxLoopLagMs"] > max(STALL_MS, off["maxLoopLagMs"] + 10)):
            misses["loop"].append(index)
        if (on["allStallsOverTarget"] > off["allStallsOverTarget"] or
                on["maxAllLoopLagMs"] > max(STALL_MS, off["maxAllLoopLagMs"] + 10)):
            all_loop_misses.append(index)
    for key, indices in misses.items():
        if indices:
            metric = "event loop stalls" if key == "loop" else f"{key} p95"
            target = failures if len(indices) >= required else warnings
            target.append(f"{metric} exceeded the paired budget in {len(indices)}/{pairs} rounds")
    if not misses["loop"] and any(r["stallsOverTarget"] for r in on_runs + off_runs):
        warnings.append(f"loop exceeded {STALL_MS} ms without a paired regression")
    if any(r["collectionStallsOverTarget"] for r in on_runs + off_runs):
        warnings.append(f"stalls over {STALL_MS} ms overlapped GC, cause uncertain and excluded from paired lag checks")
    if (len(all_loop_misses) >= required) != (len(misses["loop"]) >= required):
        warnings.append("including GC-overlapping stalls would change the recurring loop regression decision")
    if max(run["throughputMiBps"] for run in on_runs) < max(run["throughputMiBps"] for run in off_runs) * 0.9:
        failures.append("throughput dropped more than 10%")
    if max(run["rssMiB"] for run in on_runs) > max(run["rssMiB"] for run in off_runs) + 64:
        failures.append("engine RSS grew more than 64 MiB")
    if any(run["errors"] for run in off_runs + on_runs):
        failures.append("failed requests during load")
    for name, runs in (("off", off_runs), ("on", on_runs)):
        for index, result in enumerate(runs, 1):
            prefix = f"round {index} storage {name}"
            for check, counts in result["integrity"].items():
                if counts["missing"] or counts["extra"]:
                    failures.append(f"{prefix}: {check} receipt mismatch")
            reader = result["eventReader"]
            if not reader["ended"] or reader["termination"] != "cleanEOF" or reader["pending_bytes"] != 0:
                failures.append(f"{prefix}: event reader did not end cleanly")
            if not all(result["drained"][key] for key in ("origin", "responses", "flush")):
                failures.append(f"{prefix}: incomplete drain")
            if (result["engineExitCode"] != 0 or not result["engineLogClean"]
                    or result["readyFrames"] != 1 or not result["sessionMatches"]
                    or result["flushAnswers"] != 1 or not result["samplingStopped"]):
                failures.append(f"{prefix}: invalid fixture or engine state")
            if result["rssSamples"] == 0 or result["samplingErrors"]:
                failures.append(f"{prefix}: incomplete sampling")
            if not result["schedule"]["valid"]:
                failures.append(f"{prefix}: invalid load schedule (over 5% of starts late by more than 50 ms)")
            if not result["clientDeadlineMet"]:
                failures.append(f"{prefix}: client load deadline exceeded")
            if name == "on" and receipt_times:
                measured = sum(result[kind].get("evidenceCount", 0) for kind in KINDS)
                if measured != result["scheduled"]:
                    failures.append(f"{prefix}: receipt times for {measured}/{result['scheduled']} scheduled flows")
    for run_ in on_runs:
        if run_["stored"] != run_["flows"]:
            failures.append(f"{run_['stored']} complete response bodies for {run_['flows']} flows")
    return {"off": aggregate(off_runs), "on": aggregate(on_runs), "stallTargetMs": STALL_MS,
            "roundsToFail": required, "overBudgetRounds": misses, "allStallOverBudgetRounds": all_loop_misses,
            "failures": failures, "warnings": warnings}


def benchmark(engine, seconds, rounds, tmp, reverse_order=False, *, receipt_times=False, download_mib=5):
    runs = {"off": [], "on": [], "receiptTimes": receipt_times, "downloadMiB": download_mib}
    payloads = PAYLOADS if download_mib == 5 else {**PAYLOADS, "download": os.urandom(download_mib * MiB)}
    order = ("on", "off") if reverse_order else ("off", "on")
    for index in range(rounds):
        for name in order:
            try:
                result = run(engine, seconds, name == "on", tmp / f"{name}-{index}",
                             receipt_times=receipt_times, payloads=payloads)
            except Exception as error:
                # Preserve the completed samples. Exceptions may contain raw engine output.
                message = f"round {index + 1} storage {name} did not complete ({type(error).__name__})"
                details = error.details if isinstance(error, InterruptedRun) else {}
                return {**runs, "pairOrder": order, "interrupted": details,
                        "summary": {"failures": [message], "warnings": []}}
            runs[name].append(result)
    return {**runs, "pairOrder": order, "summary": assess(runs["off"], runs["on"], receipt_times)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    parser.add_argument("--seconds", type=int, default=30)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--reverse-order", action="store_true", help="run storage on before off in each pair")
    parser.add_argument("--receipt-times", action="store_true", help="measure host response and stored-record arrival times")
    parser.add_argument("--download-mib", type=int, choices=(2, 5, 8), default=5, help="size of each chunked download")
    args = parser.parse_args()
    if args.rounds < 2 or args.seconds < 1:
        parser.error("use at least two rounds and a positive duration to measure recurrence")
    with tempfile.TemporaryDirectory(prefix="mitten-load-", dir="/tmp") as tmp:
        report = benchmark(args.engine.resolve(), args.seconds, args.rounds, Path(tmp), args.reverse_order,
                           receipt_times=args.receipt_times, download_mib=args.download_mib)
    print(json.dumps(report, indent=1, allow_nan=False))
    summary = report["summary"]
    for warning in summary["warnings"]:
        print("WARN: " + warning)
    failures = summary["failures"]
    if failures:
        print("FAIL: " + "; ".join(failures))
    elif not summary["warnings"]:
        print("PASS")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()

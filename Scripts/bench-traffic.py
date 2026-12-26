#!/usr/bin/env python3
"""Run Mitten's synthetic traffic benchmark and summarise CPU, main-thread stalls, memory and delivery.

Each run launches one isolated Debug preview in the background with the busy socket fixture and the
bench probe (Mitten/UI/BusyBench.swift), waits for its report, and stops that process. Builds given
with --app alternate within every scenario so that host noise affects them equally.
See docs/performance.md for the method and how to read the table.
"""

from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

# name: (description, bench environment, extra launch arguments, seconds override)
SCENARIOS = {
    "idle": ("Live window, 5,000 rows, no traffic", {"IDLE": "1", "SEED": "5000", "SELECT": "none"}, [], 30),
    "fill": ("Empty table filling, inspector hidden", {"SELECT": "none", "BODY": "small"}, [], None),
    "evict": ("Full table evicting, inspector hidden", {"SEED": "5000", "SELECT": "none", "BODY": "small"}, [], None),
    "domains": ("Full table evicting across 300 domains in the sidebar",
                {"SEED": "5000", "SELECT": "none", "BODY": "small", "HOSTS": "300"}, [], None),
    "evict-selected": ("Full table evicting, selected row and inspector",
                       {"SEED": "5000", "SELECT": "first", "BODY": "small"}, [], None),
    "filter-text": ("Full table, text filter", {"SEED": "5000", "SELECT": "first", "BODY": "small"},
                    ["--traffic-filter", "warehouses"], None),
    "filter-host": ("Full table, host filter", {"SEED": "5000", "SELECT": "first", "BODY": "small"},
                    ["--traffic-filter", "host:localhost"], None),
    "filter-status": ("Full table, status filter", {"SEED": "5000", "SELECT": "first", "BODY": "small"},
                      ["--traffic-filter", "status:5xx"], None),
    "filter-body": ("Full table, body content filter", {"SEED": "5000", "SELECT": "first", "BODY": "small"},
                    ["--traffic-filter", "body:status"], None),
    "filter-fullbody": ("Full table, full-body search with encrypted 16 KiB bodies",
                        {"SEED": "5000", "SELECT": "first", "BODY": "small", "STORED_BYTES": "16384", "SPOOL": "1"},
                        ["--traffic-filter", "fullbody:status"], None),
    "large-text": ("Full table, 64 KiB truncated text previews", {"SEED": "5000", "SELECT": "first", "BODY": "large"}, [], None),
    "large-json": ("Full table, 48 KiB JSON bodies", {"SEED": "5000", "SELECT": "first", "BODY": "json"}, [], None),
    "binary": ("Full table, 5 MiB binary downloads", {"SEED": "5000", "SELECT": "first", "BODY": "binary"}, [], None),
    "websocket": ("Full table, HTTP plus 8 sockets at 200 messages a second, socket selected",
                  {"SEED": "5000", "SELECT": "ws", "BODY": "small", "WS": "8", "WS_MESSAGES": "10"}, [], None),
    "interact": ("Full table, selecting and scrolling during traffic",
                 {"SEED": "5000", "SELECT": "first", "BODY": "small", "INTERACT": "select,scroll"}, [], None),
    "minimised": ("Full table evicting, window minimised",
                  {"SEED": "5000", "SELECT": "first", "BODY": "small", "MINIMIZE": "1"}, [], None),
    "stored": ("Full table, encrypted 16 KiB bodies in the spool",
               {"SEED": "5000", "SELECT": "first", "BODY": "small", "STORED_BYTES": "16384", "SPOOL": "1"}, [], None),
    "trace": ("One value trace during stored traffic",
              {"SEED": "5000", "SELECT": "first", "BODY": "small", "STORED_BYTES": "16384", "SPOOL": "1",
               "INTERACT": "trace"}, [], None),
    "legacy-order": ("Full table, fixture start times out of arrival order",
                     {"SEED": "5000", "SELECT": "first", "BODY": "small", "REBASE": "0"}, [], None),
}
DEFAULT = [name for name in SCENARIOS if name not in ("stored", "filter-fullbody", "trace", "legacy-order")]


def percentile(values, fraction):
    """Nearest rank, with ranks starting at one."""
    if not values:
        return None
    ordered = sorted(values)
    return ordered[max(0, math.ceil(fraction * len(ordered)) - 1)]


def preview_pid(executable: Path, token: str):
    processes = subprocess.check_output(["ps", "-wwaxo", "pid=,command="], text=True)
    for line in processes.splitlines():
        fields = line.strip().split(maxsplit=1)
        if len(fields) == 2 and f"--busy-launch-token {token}" in fields[1] and fields[1].startswith(str(executable)):
            return int(fields[0])
    return None


def wait_for(predicate, deadline, description):
    while time.monotonic() < deadline:
        if result := predicate():
            return result
        time.sleep(0.2)
    raise RuntimeError(f"Timed out waiting for {description}")


def read_json(path: Path):
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return None


def read_receipt(path: Path):
    """Read the traffic ledger and validate the fields used in the comparison."""
    def require_counts(values, *keys):
        if any(type(values[key]) is not int or values[key] < 0 for key in keys):
            raise ValueError(f"expected nonnegative integers for {', '.join(keys)}")

    try:
        receipt = json.loads(path.read_text(encoding="utf-8"))
        if receipt["outcome"] not in ("completed", "overflowed", "producerError", "readerError", "incomplete", "cancelled"):
            raise ValueError("unrecognised outcome")
        require_counts(receipt, "plannedFrames", "unappliedSuffix", "unappliedWithinPrefix")
        if receipt["plannedFrames"] == 0:
            raise ValueError("plannedFrames must be positive")
        writer = receipt["writer"]
        if not isinstance(writer, dict):
            raise ValueError("expected a writer object")
        require_counts(writer, *(key for key in ("scheduleStartedNS", "endedNS") if key in writer))
        receiver = receipt["receiver"]
        require_counts(receiver, "optionalDrops", "highWaterFrames", "highWaterBytes")
        ordinals = receiver["appliedOrdinals"]
        planned = receipt["plannedFrames"]
        if not isinstance(ordinals, list) or any(type(ordinal) is not int or not 1 <= ordinal <= planned
                                                 for ordinal in ordinals):
            raise ValueError("expected applied ordinals between 1 and plannedFrames")
        if receipt["outcome"] == "completed" and any(a >= b for a, b in zip(ordinals, ordinals[1:])):
            raise ValueError("completed receipt must have strictly increasing applied ordinals")
        acknowledgements = receiver["acknowledgements"]
        if not isinstance(acknowledgements, list):
            raise ValueError("expected a list of acknowledgements")
        for acknowledgement in acknowledgements:
            require_counts(acknowledgement, "handlerNS", "enqueueToHandlerNS", "enqueueToAcknowledgementNS")
        require_counts(receipt["retention"], "rows", "evicted")
        return receipt
    except FileNotFoundError as error:
        raise RuntimeError(f"missing traffic ledger at {path}") from error
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise RuntimeError(f"invalid traffic ledger at {path}: {error}") from error


def ms(nanoseconds):
    return None if nanoseconds is None else round(nanoseconds / 1e6, 3)


def measure(report, receipt):
    """Reduce one run's raw report and ledger to the figures the summary compares."""
    writer = (receipt or {}).get("writer", {})
    start = writer.get("scheduleStartedNS") or report["startedNS"]
    end = writer.get("endedNS") or report["endedNS"]
    if end <= start:
        raise RuntimeError("benchmark measurement interval must be positive")
    samples = [s for s in report["samples"] if start <= s["atNS"] <= end + 1_000_000_000]
    result = {"seconds": round((end - start) / 1e9, 2), "window": report["window"]}
    if len(samples) >= 2:
        first, last = samples[0], samples[-1]
        wall = last["atNS"] - first["atNS"]
        result["cpuAverage"] = round(100 * (last["processCPUNS"] - first["processCPUNS"]) / wall, 1)
        result["mainAverage"] = round(100 * (last["mainCPUNS"] - first["mainCPUNS"]) / wall, 1)
        # Instructions and cycles measure work done whatever clock speed the cores ran at. A guest reports zero.
        for key, name in (("instructions", "instructionsPerSecondM"), ("cycles", "cyclesPerSecondM")):
            done = last.get(key, 0) - first.get(key, 0)
            result[name] = round(done / (wall / 1e9) / 1e6, 1) if done > 0 else None
        steps = list(zip(samples, samples[1:]))
        result["cpuPeak"] = round(max(100 * (b["processCPUNS"] - a["processCPUNS"]) / (b["atNS"] - a["atNS"]) for a, b in steps), 1)
        result["mainPeak"] = round(max(100 * (b["mainCPUNS"] - a["mainCPUNS"]) / (b["atNS"] - a["atNS"]) for a, b in steps), 1)
        footprints = [s["footprint"] / 1048576 for s in samples]
        result["footprintStartMiB"] = round(footprints[0], 1)
        result["footprintPeakMiB"] = round(max(footprints), 1)
        result["footprintGrowthMiB"] = round(footprints[-1] - footprints[0], 1)
        result["rowsStart"], result["rowsEnd"] = first["rows"], last["rows"]
        result["evicted"] = last["evicted"] - first["evicted"]
    pings = [latency for sent, latency in zip(report["pingSentNS"], report["pingLatencyNS"]) if start <= sent <= end]
    if pings:
        minutes = (end - start) / 60e9
        result["ping"] = {"count": len(pings), "p50": ms(percentile(pings, 0.5)), "p95": ms(percentile(pings, 0.95)),
                          "p99": ms(percentile(pings, 0.99)), "max": ms(max(pings)),
                          "over17PerMinute": round(sum(p > 16_700_000 for p in pings) / minutes, 1),
                          "over50PerMinute": round(sum(p > 50_000_000 for p in pings) / minutes, 1),
                          "over100PerMinute": round(sum(p > 100_000_000 for p in pings) / minutes, 1)}
    for kind in ("select", "scroll", "trace"):
        settled = [i["settleNS"] for i in report["interactions"] if i["kind"] == kind]
        if settled:
            result[kind] = {"count": len(settled), "p50": ms(percentile(settled, 0.5)),
                            "p95": ms(percentile(settled, 0.95)), "max": ms(max(settled))}
    result["selection"] = {"start": report.get("selectionAtStart"), "end": report.get("selectionAtEnd")}
    if receipt:
        receiver = receipt["receiver"]
        applied = len(receiver["appliedOrdinals"])
        handler = [a["handlerNS"] for a in receiver["acknowledgements"]]
        waiting = [a["enqueueToHandlerNS"] for a in receiver["acknowledgements"]]
        delivery = [a["enqueueToAcknowledgementNS"] for a in receiver["acknowledgements"]]
        result["delivery"] = {
            "outcome": receipt["outcome"], "plannedFrames": receipt["plannedFrames"], "appliedFrames": applied,
            "droppedOptional": receiver["optionalDrops"], "unapplied": receipt["unappliedSuffix"] + receipt["unappliedWithinPrefix"],
            "framesPerSecond": round(applied / ((end - start) / 1e9), 1), "deliveries": len(handler),
            "highWaterFrames": receiver["highWaterFrames"], "highWaterBytes": receiver["highWaterBytes"],
            "waitP50": ms(percentile(waiting, 0.5)), "waitP95": ms(percentile(waiting, 0.95)), "waitP99": ms(percentile(waiting, 0.99)),
            "handlerP50": ms(percentile(handler, 0.5)), "handlerP95": ms(percentile(handler, 0.95)),
            "handlerP99": ms(percentile(handler, 0.99)), "handlerMax": ms(max(handler, default=None)),
            "totalP50": ms(percentile(delivery, 0.5)), "totalP95": ms(percentile(delivery, 0.95)),
            "totalP99": ms(percentile(delivery, 0.99)), "totalMax": ms(max(delivery, default=None)),
            "rows": receipt["retention"]["rows"], "evictions": receipt["retention"]["evicted"],
        }
    return result


def run_once(app: Path, label: str, scenario: str, seconds: int, output: Path, compact: bool, keep_raw: bool):
    description, bench, extra, fixed = SCENARIOS[scenario]
    seconds = fixed or seconds
    executable = (app / "Contents/MacOS/Mitten").resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix=f"{scenario}-{label}-", dir=output))
    scratch = work / "tmp"
    scratch.mkdir(mode=0o700)
    report_path, ledger = work / "report.json", work / "receipt.json"
    token = str(uuid.uuid4())
    bench = dict(bench)
    spool = bench.pop("SPOOL", None) == "1"
    environment = {"TMPDIR": str(scratch), "MITTEN_BUSY_SCRATCH": str(scratch), "MITTEN_BUSY_LEDGER": str(ledger),
                   "MITTEN_BUSY_PREBUILT": "1", "MITTEN_BUSY_BUILD": label, "MITTEN_BENCH_REPORT": str(report_path),
                   "MITTEN_BENCH_SECONDS": str(seconds), **{f"MITTEN_BENCH_{key}": value for key, value in bench.items()}}
    environment.update(item.split("=", 1) for item in os.environ.get("MITTEN_BENCH_EXTRA_ENV", "").split(",") if "=" in item)
    launch = ["open", "-g", "-n", "--stdout", str(work / "stdout.log"), "--stderr", str(work / "stderr.log")]
    for key, value in environment.items():
        launch += ["--env", f"{key}={value}"]
    launch += [str(app), "--args", "--preview", "--busy-fixture", "--busy-launch-token", token, "--dark",
               "-NSTreatUnknownArgumentsAsOpen", "NO", "-ApplePersistenceIgnoreState", "YES"]
    launch += [] if spool else ["--empty-preview"]
    launch += ["--compact"] if compact else []
    launch += extra
    load = os.getloadavg()[0]
    pid = None
    try:
        subprocess.run(launch, check=True)
        pid = wait_for(lambda: preview_pid(executable, token), time.monotonic() + 20, "the preview process")
        report = wait_for(lambda: read_json(report_path), time.monotonic() + seconds + 180, "the bench report")
        receipt = None if scenario == "idle" else read_receipt(ledger)
        result = measure(report, receipt)
        if scenario == "trace" and "trace" not in result:
            raise RuntimeError("no completed value trace")
    finally:
        if (current := preview_pid(executable, token)) and (pid is None or current == pid):
            try:
                os.kill(current, signal.SIGTERM)
            except ProcessLookupError:
                pass
            wait_for(lambda: not preview_pid(executable, token), time.monotonic() + 15, "the preview to exit")
        shutil.rmtree(scratch, ignore_errors=True)
    result.update({"scenario": scenario, "description": description, "build": label, "loadAverage": round(load, 2),
                   "directory": str(work)})
    (work / "result.json").write_text(json.dumps(result, indent=1))
    if not keep_raw:
        report_path.unlink(missing_ok=True)
        ledger.unlink(missing_ok=True)
    return result


COLUMNS = [
    ("CPU %", lambda r: r.get("cpuAverage")), ("CPU peak %", lambda r: r.get("cpuPeak")),
    ("Main thread %", lambda r: r.get("mainAverage")), ("Instr M/s", lambda r: r.get("instructionsPerSecondM")),
    ("Cycles M/s", lambda r: r.get("cyclesPerSecondM")),
    ("Stall p95 ms", lambda r: r.get("ping", {}).get("p95")), ("Stall p99 ms", lambda r: r.get("ping", {}).get("p99")),
    ("Stall max ms", lambda r: r.get("ping", {}).get("max")),
    (">50 ms /min", lambda r: r.get("ping", {}).get("over50PerMinute")),
    ("Apply p95 ms", lambda r: r.get("delivery", {}).get("handlerP95")),
    ("Delivery p99 ms", lambda r: r.get("delivery", {}).get("totalP99")),
    ("Peak MiB", lambda r: r.get("footprintPeakMiB")), ("Growth MiB", lambda r: r.get("footprintGrowthMiB")),
    ("Select p95 ms", lambda r: r.get("select", {}).get("p95")), ("Scroll p95 ms", lambda r: r.get("scroll", {}).get("p95")),
]


def spread(values):
    values = [v for v in values if v is not None]
    if not values:
        return "n/a"
    middle = statistics.median(values)
    if len(values) == 1:
        return f"{middle:g}"
    return f"{middle:g} ({min(values):g} to {max(values):g})"


def summarise(results, labels):
    lines = ["| Scenario | Build | Runs | " + " | ".join(name for name, _ in COLUMNS) + " | Frames applied | Lost |",
             "| --- | --- | ---: | " + " | ".join("---:" for _ in COLUMNS) + " | ---: | ---: |"]
    for scenario in dict.fromkeys(r["scenario"] for r in results):
        for label in labels:
            runs = [r for r in results if r["scenario"] == scenario and r["build"] == label]
            if not runs:
                continue
            cells = [spread([column(r) for r in runs]) for _, column in COLUMNS]
            applied = spread([r.get("delivery", {}).get("appliedFrames") for r in runs])
            lost = 0
            for run in runs:
                if delivery := run.get("delivery"):
                    lost += max(delivery["unapplied"] + delivery["droppedOptional"],
                                delivery["plannedFrames"] - delivery["appliedFrames"])
                    lost += delivery["outcome"] != "completed"
            lines.append(f"| {scenario} | {label} | {len(runs)} | " + " | ".join(cells) + f" | {applied} | {lost} |")
    return "\n".join(lines)


def regressions(results, labels, limit):
    """Where the last build does more work than the first by over `limit` percent, and any run that lost frames."""
    problems = []
    for scenario in dict.fromkeys(r["scenario"] for r in results):
        if limit is None:
            continue

        def middle(label, key):
            values = [r.get(key) for r in results if r["scenario"] == scenario and r["build"] == label]
            if not values or any(value is None or not math.isfinite(value) for value in values):
                return None
            return statistics.median(values)
        # Instructions are the steadier measure. A guest reports none, so CPU time stands in there.
        for key in ("instructionsPerSecondM", "cpuAverage"):
            before, after = middle(labels[0], key), middle(labels[-1], key)
            if before is not None and after is not None:
                if after > before * (1 + limit / 100):
                    problems.append(f"{scenario}: {key} rose from {before:g} to {after:g}")
                break
        else:
            problems.append(f"{scenario}: insufficient measurements to compare {labels[0]} and {labels[-1]}")
    for result in results:
        if delivery := result.get("delivery"):
            planned, applied = delivery["plannedFrames"], delivery["appliedFrames"]
            if delivery["outcome"] != "completed" or delivery["unapplied"] or delivery["droppedOptional"] or applied != planned:
                problems.append(f"{result['scenario']} {result['build']}: {delivery['outcome']}, "
                                f"{applied}/{planned} frames applied, {delivery['unapplied']} unapplied, "
                                f"{delivery['droppedOptional']} dropped")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", action="append", default=[], metavar="LABEL=PATH",
                        help="a Debug Mitten.app to measure; repeat to alternate builds")
    parser.add_argument("--scenario", action="append", choices=sorted(SCENARIOS), help="default: the standard set")
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--seconds", type=int, default=40, help="timed traffic per run (5 to 600)")
    parser.add_argument("--output", type=Path, help="directory for run folders and the summary")
    parser.add_argument("--compact", action="store_true", help="900 x 600 window instead of 1280 x 800")
    parser.add_argument("--keep-raw", action="store_true", help="keep each run's full report and ledger")
    parser.add_argument("--fail-over", type=float, metavar="PERCENT",
                        help="exit nonzero if the last --app does this much more work than the first in any scenario")
    parser.add_argument("--list", action="store_true", help="list the scenarios and exit")
    args = parser.parse_args()
    if args.list:
        for name, (description, *_rest) in SCENARIOS.items():
            print(f"{name:16} {description}")
        return 0
    if not args.app:
        parser.error("give at least one --app LABEL=PATH")
    if args.repeats < 1:
        parser.error("--repeats must be positive")
    if not 5 <= args.seconds <= 600:
        parser.error("--seconds must be between 5 and 600")
    if args.fail_over is not None:
        if not math.isfinite(args.fail_over) or args.fail_over < 0:
            parser.error("--fail-over must be a finite nonnegative percentage")
        if len(args.app) < 2:
            parser.error("--fail-over requires at least two --app arguments")
    apps = []
    labels = []
    for item in args.app:
        label, _, path = item.partition("=")
        label = label.strip()
        if not label or "/" in label or not path.strip():
            parser.error("expected --app LABEL=PATH with a nonempty label, no slash in the label and a path")
        if label in labels:
            parser.error(f"duplicate --app label: {label}")
        labels.append(label)
        apps.append((label, Path(path).resolve()))
    for _, app in apps:
        if not (app / "Contents/MacOS/Mitten").is_file():
            parser.error(f"missing Mitten executable in {app}")
    output = (args.output or Path(tempfile.mkdtemp(prefix="mitten-bench-"))).resolve()
    output.mkdir(parents=True, exist_ok=True)
    results = []
    failures = 0
    for repeat in range(args.repeats):
        for scenario in args.scenario or DEFAULT:
            # Rotate the order so no build always runs first, or always after the same neighbour.
            order = apps[repeat % len(apps):] + apps[:repeat % len(apps)]
            for label, app in order:
                try:
                    result = run_once(app, label, scenario, args.seconds, output, args.compact, args.keep_raw)
                except (RuntimeError, subprocess.CalledProcessError, KeyError) as error:
                    failures += 1
                    print(f"{scenario} {label} #{repeat + 1}: failed: {error}", flush=True)
                    continue
                results.append(result)
                delivery = result.get("delivery", {})
                print(f"{scenario} {label} #{repeat + 1}: cpu {result.get('cpuAverage')}% main {result.get('mainAverage')}%"
                      f" instr {result.get('instructionsPerSecondM')} M/s cycles {result.get('cyclesPerSecondM')} M/s"
                      f" stall p99 {result.get('ping', {}).get('p99')} ms apply p95 {delivery.get('handlerP95')} ms"
                      f" outcome {delivery.get('outcome', 'n/a')} load {result['loadAverage']}"
                      f" visible {result['window']['visibleAtStart']}", flush=True)
                (output / "results.json").write_text(json.dumps(results, indent=1))
    table = summarise(results, labels)
    (output / "summary.md").write_text(table + "\n")
    print(f"\n{table}\n\nResults: {output}")
    problems = regressions(results, labels, args.fail_over)
    for problem in problems:
        print(f"Regression: {problem}")
    return 1 if failures or problems else 0


if __name__ == "__main__":
    sys.exit(main())

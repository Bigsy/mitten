#!/usr/bin/env python3
"""Summarize the observed native and headless load samples."""

import argparse
from collections import defaultdict
import json
import math
from pathlib import Path
import statistics

MIB = 1024 * 1024


def percentile(values, fraction):
    return sorted(values)[math.ceil(len(values) * fraction) - 1] if values else None


def memory(samples, baseline_phases, active_phases):
    baseline = [row for row in samples if row["phase"] in baseline_phases]
    active = [row for row in samples if row["phase"] in active_phases]
    return {
        "rss_baseline_mib": round(statistics.median(row["rss"] for row in baseline) / MIB, 2),
        "rss_growth_mib": round((max(row["rss"] for row in active) -
                                 statistics.median(row["rss"] for row in baseline)) / MIB, 2),
        "footprint_peak_mib": round(max(row["footprint"] for row in active) / MIB, 2),
        "footprint_high_mib": round(max(row["footprint_high"] for row in active) / MIB, 2),
        "disk_bytes": max(row["spool_bytes"] for row in active),
        "disk_allocated": max(row["spool_allocated"] for row in active),
    }


def native(directory):
    data = json.loads((directory / "samples.json").read_text())
    stop = {key: value["ms"] for key, value in data["milestones"].items()
            if key.startswith("pending-stop-") and "ms" in value}
    traces = (directory / "app-heartbeat.tsv").read_text().splitlines()
    delay = [float(line.split()[1]) for line in traces if line.split()[2] == "live"]
    return {
        "samples": {name: memory(samples, {"idle"}, {"upload-fill", "upload-held", "upload-finish"})
                    for name, samples in data["samples"].items()},
        "live_heartbeat_p95_ms": round(percentile(delay, 0.95), 2),
        "live_heartbeat_max_ms": round(max(delay), 2),
        "upload_slowest_ms": round(max(data["milestones"]["upload"]["completion_ms"]), 2),
        "stop_ms": stop,
    }


def wire(directory, log):
    metrics = defaultdict(list)
    for row in map(json.loads, log.read_text().splitlines()):
        name, trial = row["label"].rsplit("-", 2)[0], row["label"]
        sample = json.loads((directory / f"{trial}.samples.json").read_text())
        baseline = {"warm"}
        active = {"headers", "fill", "held", "completion"}
        rtt = [ms for phase, ms in sample["ping"] if phase in active and ms is not None]
        summary = {"name": name, "trial": trial, **memory(sample["rusage"], baseline, active)}
        summary.update({"ping_p95_ms": percentile(rtt, 0.95), "ping_max_ms": max(rtt, default=None),
                        "missed": row["missing_pings"], "canary_ms": row.get("canary_ms", [])})
        if "engine_exit_and_closure_ms" in row:
            summary["engine_exit_and_closure_ms"] = row["engine_exit_and_closure_ms"]
        metrics[row["limit"]].append(summary)
    return metrics


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directories", nargs="+", type=Path)
    parser.add_argument("--wire-log", type=Path)
    args = parser.parse_args()
    if args.wire_log:
        measurements = wire(args.directories[0], args.wire_log)
    else:
        measurements = {str(directory): native(directory) for directory in args.directories}
    print(json.dumps(measurements, indent=2))

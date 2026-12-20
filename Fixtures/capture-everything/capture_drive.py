#!/usr/bin/env python3
"""Run one CaptureLoad command in the guest and sample CPU and load while it runs (moved from the spike).

  python3 capture_drive.py --fifo F --results R --out OUT --label LABEL -- bulk RUN 4 128

Appends one JSON line to OUT: the label, CaptureLoad's own summary, the engine's and the provider's CPU
seconds and the engine's peak RSS over the command, CaptureLoad's CPU seconds, whole-system CPU from the
cumulative OS CPU ticks (host_processor_info, which keeps the work of processes that exited during the
run), mean sampled guest CPU and the load averages. Give every invocation a fresh run ID: the driver
accepts only a result with the command's run, phase and count. Works with the guest's /usr/bin/python3.
"""
import ctypes
import argparse
import json
import os
import subprocess
import threading
import time


def ps(pid, fields):
    try:
        out = subprocess.run(["/bin/ps", "-o", fields, "-p", str(pid)], capture_output=True, text=True).stdout
    except OSError:
        return None
    # Fields named with "=" print no header line.
    lines = [line for line in out.splitlines() if line.strip()]
    return lines[0].split() if lines else None


def cpu_seconds(text):
    # ps time: [[dd-]hh:]mm:ss.cc
    days = 0
    if "-" in text:
        day, text = text.split("-", 1)
        days = int(day)
    parts = [float(part) for part in text.split(":")]
    while len(parts) < 3:
        parts.insert(0, 0.0)
    return days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]


def pgrep(name, argument=None):
    """The unique process with this exact name (and this argument, when given)."""
    candidates = subprocess.run(["/usr/bin/pgrep", "-x", name], capture_output=True, text=True).stdout.split()
    matching = []
    for candidate in candidates:
        if argument:
            command = subprocess.run(["/bin/ps", "-ww", "-o", "command=", "-p", candidate],
                                     capture_output=True, text=True).stdout
            if argument not in command:
                continue
        matching.append(int(candidate))
    return matching[0] if len(matching) == 1 else None


def provider_pid():
    """The Network Extension provider (runs as root, so it is found by its path)."""
    out = subprocess.run(["/usr/bin/pgrep", "-f", "Mitten.NetworkExtension.systemextension/Contents/MacOS/"],
                         capture_output=True, text=True).stdout.split()
    return int(out[0]) if len(out) == 1 else None


def cputime(pid):
    row = ps(pid, "time=") if pid else None
    return cpu_seconds(row[0]) if row else None


def cpu_ticks():
    """Cumulative (busy, total) CPU ticks over every processor, from host_processor_info."""
    try:
        system = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        system.mach_host_self.restype = ctypes.c_uint
        host = system.mach_host_self()
        count = ctypes.c_uint()
        info = ctypes.POINTER(ctypes.c_int)()
        info_count = ctypes.c_uint()
        # PROCESSOR_CPU_LOAD_INFO: per CPU, user, system, idle and nice ticks.
        if system.host_processor_info(host, 2, ctypes.byref(count), ctypes.byref(info), ctypes.byref(info_count)) != 0:
            return None
        values = [info[index] & 0xFFFFFFFF for index in range(info_count.value)]
        task = ctypes.c_uint.in_dll(system, "mach_task_self_")
        system.vm_deallocate(task, ctypes.cast(info, ctypes.c_void_p), info_count.value * 4)
        busy = sum(values[cpu * 4] + values[cpu * 4 + 1] + values[cpu * 4 + 3] for cpu in range(count.value))
        return busy, sum(values)
    except (OSError, ValueError, AttributeError):
        return None


def total_cpu():
    out = subprocess.run(["/bin/ps", "-A", "-o", "%cpu="], capture_output=True, text=True).stdout.split()
    return sum(float(value) for value in out) / os.cpu_count()


def expected_result(command):
    """The (run, phase, count) a CaptureLoad command's result must carry; SystemExit for a malformed command."""
    shapes = {"bulk": 4, "small": 5, "reset": 4, "stream": 4, "reset-delimited": 4}
    if not command or command[0] not in shapes or len(command) != shapes[command[0]]:
        raise SystemExit(f"not a CaptureLoad command: {command!r}")
    kind, run = command[0], command[1]
    if kind == "small":
        return run, ("small-new" if command[4] == "1" else "small-reuse"), int(command[2])
    return run, kind, int(command[2])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--fifo", required=True)
    parser.add_argument("--results", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--label", required=True)
    parser.add_argument("--engine-pid", type=int, help="the engine to sample (default: the only local-mode mitmdump)")
    parser.add_argument("--provider-pid", type=int, help="the provider to sample (default: found by path)")
    parser.add_argument("--routed", action="store_true", help="require continuous engine and provider CPU samples")
    parser.add_argument("command", nargs="+")
    args = parser.parse_args()
    expected = expected_result(args.command)
    engine = args.engine_pid or pgrep("mitmdump", "--mode local")
    load = pgrep("CaptureLoad")
    provider = args.provider_pid or provider_pid()
    if args.routed and (not engine or not provider):
        raise SystemExit("identify the routed engine and provider explicitly with --engine-pid and --provider-pid")
    started_at = {name: ps(pid, "lstart=") if pid else None for name, pid in (("engine", engine), ("provider", provider))}
    before_lines = sum(1 for _ in open(args.results)) if os.path.exists(args.results) else 0
    samples, peak_rss, stop = [], [0], threading.Event()

    def sample():
        while not stop.is_set():
            samples.append(total_cpu())
            if engine:
                row = ps(engine, "rss=")
                if row:
                    peak_rss[0] = max(peak_rss[0], int(row[0]))
            stop.wait(0.5)

    engine_before = cputime(engine)
    load_before = cputime(load)
    provider_before = cputime(provider)
    load_avg_before = os.getloadavg()
    ticks_before = cpu_ticks()
    thread = threading.Thread(target=sample, daemon=True)
    started = time.time()
    thread.start()
    deadline = time.monotonic() + 1800
    # Opening a FIFO for writing blocks until a reader exists; open it nonblocking so a vanished
    # workload fails at once instead of hanging before any deadline applies.
    try:
        fd = os.open(args.fifo, os.O_WRONLY | os.O_NONBLOCK)
    except OSError as error:
        raise SystemExit(f"CaptureLoad is not reading {args.fifo}: {error}")
    with os.fdopen(fd, "w") as fifo:
        fifo.write(" ".join(args.command) + "\n")
    summary = None
    while summary is None:
        time.sleep(0.2)
        with open(args.results) as handle:
            lines = handle.readlines()
        if len(lines) > before_lines:
            summary = json.loads(lines[before_lines])
        elif time.monotonic() > deadline or (load and subprocess.run(["/bin/kill", "-0", str(load)]).returncode != 0):
            raise SystemExit("CaptureLoad went away or did not answer within 30 minutes")
    # The result must be this command's: same run, same phase and the same count.
    if (summary.get("run"), summary.get("kind"), summary.get("count")) != expected:
        raise SystemExit(f"result {summary.get('run')!r}/{summary.get('kind')!r}/{summary.get('count')!r} "
                         f"does not belong to {args.command!r}")
    wall = time.time() - started
    stop.set()
    thread.join()
    ticks_after = cpu_ticks()
    engine_after = cputime(engine)
    load_after = cputime(load)
    provider_after = cputime(provider)
    # The same processes before and after, or the sample is not evidence.
    for name, pid in (("engine", engine), ("provider", provider)):
        if pid and (ps(pid, "lstart=") != started_at[name]):
            raise SystemExit(f"the {name} process {pid} changed during the command")
    if args.routed and (not all(started_at.values()) or not all(
            before is not None and after is not None and after >= before
            for before, after in [(engine_before, engine_after), (provider_before, provider_after)])):
        raise SystemExit("missing or discontinuous engine or provider CPU counters")
    record = dict(label=args.label, command=" ".join(args.command), wall=round(wall, 3), summary=summary,
                  engine_pid=engine, engine_started=started_at["engine"], provider_started=started_at["provider"],
                  engine_cpu_seconds=None if engine_before is None or engine_after is None else round(engine_after - engine_before, 2),
                  engine_peak_rss_mib=round(peak_rss[0] / 1024, 1) if engine else None,
                  provider_pid=provider,
                  provider_cpu_seconds=None if provider_before is None or provider_after is None else round(provider_after - provider_before, 2),
                  workload_cpu_seconds=None if load_before is None or load_after is None else round(load_after - load_before, 2),
                  guest_cpu_percent_mean=round(sum(samples) / len(samples), 1) if samples else None,
                  system_cpu_percent=(round(100 * (ticks_after[0] - ticks_before[0]) / (ticks_after[1] - ticks_before[1]), 1)
                                      if ticks_before and ticks_after and ticks_after[1] > ticks_before[1] else None),
                  loadavg_before=[round(value, 2) for value in load_avg_before],
                  loadavg_after=[round(value, 2) for value in os.getloadavg()])
    if record["engine_cpu_seconds"] is not None and summary.get("seconds"):
        record["engine_cpu_percent_of_one_core"] = round(100 * record["engine_cpu_seconds"] / summary["seconds"], 1)
    with open(args.out, "a") as out:
        out.write(json.dumps(record, sort_keys=True) + "\n")
    print(json.dumps(record, sort_keys=True))
    if expected[1] in ("reset", "reset-delimited") and sum(summary["errors"].values()) != expected[2]:
        raise SystemExit("a marked reset did not reach the client as a transport error")


if __name__ == "__main__":
    main()

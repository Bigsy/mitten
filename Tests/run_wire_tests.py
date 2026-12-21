"""Run the pinned-engine wire fixtures, keeping each fixture's output together."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
import subprocess
import sys
from time import monotonic


# A fixture and the arguments after its engine path. Start the longer fixtures first and
# leave the pacing measurements towards the end, after the other engines have settled.
TESTS = (
    ("mock_origin.py",),
    ("control_origin.py",),
    ("body_origin.py",),
    ("stream_origin.py",),
    ("tunnel_origin.py", "transport"),
    ("local_project_wire.py",),
    ("map_remote_origin.py",),
    ("rewrite_origin.py",),
    ("conditions_origin.py",),
    ("tunnel_origin.py", "domain", "quiesce"),
    ("tunnel_origin.py", "idle"),
    ("loopback_origin.py",),
    ("watched_port_origin.py",),
    ("listener_origin.py",),
    ("body_cleanup.py",),
    ("network_simulation_origin.py",),
    ("timing_origin.py",),
    ("simulation_h2_origin.py",),
)
TEST_DIR = Path(__file__).resolve().parent


def run(engine, test):
    script, *arguments = test
    started = monotonic()
    result = subprocess.run(
        [sys.executable, "-B", str(TEST_DIR / script), engine, *arguments],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
    )
    return " ".join(test), result, monotonic() - started


def report(name, result, elapsed):
    print(f"--- {name} ({elapsed:.2f}s, exit {result.returncode}) ---", flush=True)
    if result.stdout:
        print(result.stdout, end="" if result.stdout.endswith("\n") else "\n", flush=True)
    return result.returncode == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine")
    parser.add_argument("--jobs", type=int, required=True, help="fixtures to run at once (make test's WIRE_TEST_JOBS)")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")

    jobs = min(args.jobs, len(TESTS))
    print(f"Running wire tests with {jobs} worker(s)", flush=True)
    with ThreadPoolExecutor(max_workers=jobs) as workers:
        pending = [workers.submit(run, args.engine, test) for test in TESTS]
        try:
            results = [report(*task.result()) for task in as_completed(pending)]
        except KeyboardInterrupt:
            for task in pending:
                task.cancel()
            raise
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())

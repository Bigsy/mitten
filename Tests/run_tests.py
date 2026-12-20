"""Run every test suite at once: Xcode's output streams, and each other suite's prints when it ends.

make test builds for testing first, so the bundled engine exists before the engine and wire suites start.
Every suite runs to the end, so one run reports all of their failures.
"""
import argparse
from contextlib import ExitStack
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory, TemporaryFile

ROOT = Path(__file__).resolve().parents[1]


def suites(engine, wire_jobs, conf):
    python = [sys.executable, "-B"]
    return (
        ("Python unit tests", python + ["-m", "unittest", "discover", "-s", "Tests", "-p", "test_*.py"]),
        # Engine tests run in the pinned runtime, which bundles cryptography (Tests/run_engine_tests.py).
        ("Engine tests", [engine, "-q", "--listen-host", "127.0.0.1", "--listen-port", "0",
                          "--set", f"confdir={conf}", "-s", "Tests/run_engine_tests.py"]),
        ("Wire tests", python + ["Tests/run_wire_tests.py", engine, "--jobs", str(wire_jobs)]),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", required=True, help="the bundled mitmdump")
    parser.add_argument("--wire-jobs", type=int, required=True, help="make test's WIRE_TEST_JOBS")
    parser.add_argument("native", nargs=argparse.REMAINDER, help="the xcodebuild command for the native tests")
    args = parser.parse_args()
    if not args.native:
        parser.error("give the xcodebuild command for the native tests")

    with TemporaryDirectory(prefix="mitten-engine-conf-") as conf, ExitStack() as stack:
        running = []
        for name, command in suites(args.engine, args.wire_jobs, conf):
            log = stack.enter_context(TemporaryFile(mode="w+", encoding="utf-8", errors="replace"))
            process = stack.enter_context(subprocess.Popen(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT))
            running.append((name, process, log))
        print("Running Python unit, engine and wire tests alongside Xcode", flush=True)
        try:
            results = [("Xcode tests", subprocess.run(args.native, cwd=ROOT).returncode)]
            for name, process, log in running:
                status = process.wait()
                log.seek(0)
                print(f"--- {name} (exit {status}) ---", flush=True)
                print(log.read(), end="", flush=True)
                results.append((name, status))
        except BaseException:
            for _, process, _ in running:
                process.terminate()
            raise

    print("--- Summary ---")
    for name, status in results:
        print(f"{name}: {'passed' if status == 0 else f'failed (exit {status})'}")
    return next((status for _, status in results if status), 0)


if __name__ == "__main__":
    sys.exit(main())

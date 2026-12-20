"""Exercise the addon runner in disposable subprocesses with controlled loader scheduling."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest


RUNNER = Path(__file__).with_name("run_engine_tests.py")
HARNESS = """
import asyncio
from contextlib import ExitStack
import runpy
import sys
import threading
import traceback
import types
import unittest
from unittest.mock import patch

probe = types.ModuleType("runner_probe")
probe.restored = False
probe.order = []
sys.modules[probe.__name__] = probe
pending = []
release = threading.Event()
finished = threading.Event()
original_print_exc = traceback.print_exc

def report_exception():
    original_print_exc()
    if sys.argv[2] == "early-join" and threading.current_thread() is threading.main_thread():
        release.set()
        assert finished.wait(3), "worker did not finish after join failure"
        print("early-join worker finished", flush=True)

if sys.argv[2] == "flush":
    original_stderr = sys.stderr
    class FailingFlush:
        def write(self, text):
            return original_stderr.write(text)
        def flush(self):
            if threading.current_thread() is threading.main_thread():
                raise RuntimeError("synthetic flush failure")
            return original_stderr.flush()
    sys.stderr = FailingFlush()

class ScheduledThread(threading.Thread):
    # Model a worker that the OS does not schedule until the loader waits or returns.
    def run(self):
        if sys.argv[2] == "early-join":
            assert release.wait(3), "owner did not report join failure"
        try:
            super().run()
        finally:
            finished.set()

    def start(self):
        if self.name == "engine tests":
            if sys.argv[2] == "startup":
                raise RuntimeError("synthetic startup failure")
            pending.append(self)
        else:
            super().start()

    def join(self, *args, **kwargs):
        if self in pending:
            pending.remove(self)
            super().start()
        if sys.argv[2] == "early-join":
            raise RuntimeError("synthetic early join failure")
        result = super().join(*args, **kwargs)
        if sys.argv[2] == "join":
            raise RuntimeError("synthetic join failure")
        return result

async def load():
    oldpath = sys.path
    sys.path.insert(0, str(__import__("pathlib").Path(sys.argv[1]).parent))
    try:
        with ExitStack() as stack:
            stack.enter_context(patch.object(threading, "Thread", ScheduledThread))
            stack.enter_context(patch.object(traceback, "print_exc", report_exception))
            if sys.argv[2] == "discovery":
                stack.enter_context(patch.object(unittest.defaultTestLoader, "discover",
                                                side_effect=RuntimeError("synthetic discovery failure")))
            if sys.argv[2] == "runner":
                threading.Thread(target=threading.Event().wait).start()
                stack.enter_context(patch.object(unittest.TextTestRunner, "run",
                                                side_effect=RuntimeError("synthetic runner failure")))
            runpy.run_path(sys.argv[1])
    finally:
        # The pinned loader restores by slice assignment to the CURRENT list, even when
        # a fixture replaced it. A runner returning here must never report success.
        probe.restored = True
        sys.path[:] = oldpath
        for worker in pending[:]:
            worker.join()
    raise RuntimeError("runner returned to the addon loader")

asyncio.run(load())
"""


class EngineTestRunnerTests(unittest.TestCase):
    def run_runner(self, mode="pass"):
        with tempfile.TemporaryDirectory(prefix="mitten-runner-test-") as directory:
            root = Path(directory)
            shutil.copy2(RUNNER, root / RUNNER.name)
            (root / "engine_test_a.py").write_text(textwrap.dedent("""
                import asyncio
                import runner_probe as probe
                import threading
                import unittest
                assert not probe.restored, "loader restored during discovery"
                assert threading.current_thread() is not threading.main_thread()
                probe.order.append("a")
                class First(unittest.TestCase):
                    def test_async_loop(self):
                        async def value():
                            return 42
                        self.assertEqual(asyncio.run(value()), 42)
                """))
            (root / "engine_test_z.py").write_text(textwrap.dedent("""
                import runner_probe as probe
                import threading
                import unittest
                assert not probe.restored, "loader restored during discovery"
                assert probe.order == ["a"], probe.order
                probe.order.append("z")
                class Last(unittest.TestCase):
                    def test_last(self):
                        self.assertEqual(probe.order, ["a", "z"])
                """))
            if mode == "collection":
                (root / "engine_test_bad.py").write_text("import synthetic_missing_engine_sibling\n")
            elif mode == "assertion":
                (root / "engine_test_bad.py").write_text(
                    "import unittest\nclass Bad(unittest.TestCase):\n"
                    "    def test_bad(self): self.fail('synthetic assertion failure')\n")
            elif mode == "teardown":
                with (root / "engine_test_z.py").open("a") as source:
                    source.write("\nthreading.Thread(target=threading.Event().wait).start()\n")
            return subprocess.run(
                [sys.executable, "-B", "-c", HARNESS, str(root / RUNNER.name), mode],
                cwd=root, env={"PATH": "/usr/bin:/bin", "HOME": directory, "TMPDIR": directory,
                               "PYTHONDONTWRITEBYTECODE": "1"},
                capture_output=True, text=True, timeout=10)

    def test_waits_for_discovery_and_tests_before_loader_restoration(self):
        result = self.run_runner()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Ran 2 tests", result.stderr)

    def test_failures_exit_nonzero_without_returning_to_loader(self):
        for mode, diagnostic in (("collection", "synthetic_missing_engine_sibling"),
                                 ("assertion", "synthetic assertion failure"),
                                 ("discovery", "synthetic discovery failure"),
                                 ("runner", "synthetic runner failure"),
                                 ("join", "synthetic join failure"),
                                 ("early-join", "synthetic early join failure"),
                                 ("flush", "synthetic flush failure")):
            with self.subTest(mode=mode):
                result = self.run_runner(mode)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(diagnostic, result.stderr)
                self.assertNotIn("runner returned", result.stderr)
                if mode in ("join", "early-join", "flush"):
                    self.assertIn("Ran 2 tests", result.stderr)
                    self.assertIn("\nOK\n", result.stderr)
                if mode == "early-join":
                    self.assertEqual(result.stdout, "early-join worker finished\n")

    def test_thread_start_failure_exits_nonzero(self):
        result = self.run_runner("startup")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertNotIn("runner returned", result.stderr)

    def test_exit_does_not_wait_for_test_threads(self):
        result = self.run_runner("teardown")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Ran 2 tests", result.stderr)


if __name__ == "__main__":
    unittest.main()

from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from bridge_test_support import load_script

bench = load_script("bench_traffic", "Scripts/bench-traffic.py")


class BenchTrafficTests(unittest.TestCase):
    def test_nearest_rank_percentiles(self):
        self.assertIsNone(bench.percentile([], 0.95))
        self.assertEqual(bench.percentile([7], 0.5), 7)
        for n, fraction, expected in ((100, 0.95, 95), (100, 0.99, 99), (20, 0.95, 19),
                                      (21, 0.95, 20), (6, 0.5, 3), (5, 0.5, 3)):
            self.assertEqual(bench.percentile(range(n, 0, -1), fraction), expected)

    def test_invalid_arguments_fail_before_launch_or_output(self):
        with tempfile.TemporaryDirectory() as work:
            output = Path(work) / "results"
            executable = Path(work) / "Contents/MacOS/Mitten"
            executable.parent.mkdir(parents=True)
            executable.touch()
            base = ["bench-traffic.py", "--app", f"base={work}", "--output", str(output)]
            for args, reason in [
                (["--app", f"base={work}"], "duplicate"),
                (["--app", f"={work}"], "LABEL=PATH"),
                (["--app", "new="], "LABEL=PATH"),
                (["--app", "new"], "LABEL=PATH"),
                (["--repeats", "0"], "--repeats"),
                (["--repeats", "-1"], "--repeats"),
                (["--seconds", "4"], "--seconds"),
                (["--seconds", "601"], "--seconds"),
                (["--fail-over", "10"], "at least two"),
                (["--fail-over", "nan"], "finite"),
                (["--fail-over", "-1"], "nonnegative"),
            ]:
                errors = io.StringIO()
                with self.subTest(args=args), patch.object(sys, "argv", base + args), redirect_stderr(errors), \
                     patch.object(bench, "run_once") as launch, self.assertRaises(SystemExit) as exit_status:
                    bench.main()
                self.assertEqual(exit_status.exception.code, 2)
                self.assertIn(reason, errors.getvalue())
                launch.assert_not_called()
                self.assertFalse(output.exists())

    def test_comparisons_require_measurements_and_handle_zero_cpu(self):
        runs = [{"scenario": "idle", "build": label} for label in ("base", "new")]
        labels = ["base", "new"]
        self.assertEqual(bench.regressions(runs, labels, None), [])
        self.assertIn("insufficient", bench.regressions(runs, labels, 10)[0])
        runs[0]["cpuAverage"], runs[1]["cpuAverage"] = 0, 20
        self.assertIn("cpuAverage rose", bench.regressions(runs, labels, 10)[0])
        runs[0]["instructionsPerSecondM"], runs[1]["instructionsPerSecondM"] = 100, 105
        self.assertEqual(bench.regressions(runs, labels, 10), [])

    def run_bench(self, scenario, receipt_bytes=None):
        report = {
            "startedNS": 1_000_000_000, "endedNS": 2_000_000_000,
            "window": {"visibleAtStart": False}, "samples": [], "pingSentNS": [],
            "pingLatencyNS": [], "interactions": [],
        }

        def launch(arguments, **_kwargs):
            environment = dict(option.split("=", 1) for option in arguments
                               if option.startswith(("MITTEN_BENCH_REPORT=", "MITTEN_BUSY_LEDGER=")))
            Path(environment["MITTEN_BENCH_REPORT"]).write_text(json.dumps(report))
            if receipt_bytes is not None:
                Path(environment["MITTEN_BUSY_LEDGER"]).write_bytes(receipt_bytes)

        with tempfile.TemporaryDirectory() as work:
            app = Path(work) / "Mitten.app"
            executable = app / "Contents/MacOS/Mitten"
            executable.parent.mkdir(parents=True)
            executable.touch()
            argv = ["bench-traffic.py", "--app", f"test={app}", "--scenario", scenario, "--repeats", "1",
                    "--output", str(Path(work) / "results")]
            output = io.StringIO()
            with patch.object(sys, "argv", argv), patch.dict(bench.os.environ, {"MITTEN_BENCH_EXTRA_ENV": ""}), \
                 patch.object(bench.subprocess, "run", side_effect=launch), \
                 patch.object(bench, "preview_pid", side_effect=[100, None]), redirect_stdout(output):
                status = bench.main()
            return status, output.getvalue()

    def receipt(self, ordinals=(1, 2), *, optional_drops=0, **changes):
        return json.dumps({
            "writer": {"scheduleStartedNS": 1_100_000_000, "endedNS": 1_900_000_000},
            "plannedFrames": 2, "outcome": "completed", "unappliedSuffix": 0, "unappliedWithinPrefix": 0,
            "receiver": {"appliedOrdinals": list(ordinals), "optionalDrops": optional_drops,
                         "highWaterFrames": 2, "highWaterBytes": 128,
                         "acknowledgements": [{"handlerNS": 100, "enqueueToHandlerNS": 50,
                                               "enqueueToAcknowledgementNS": 150}]},
            "retention": {"rows": 1, "evicted": 0},
            **changes,
        }).encode()

    def test_idle_succeeds_without_receipt(self):
        status, output = self.run_bench("idle")
        self.assertEqual(status, 0, output)
        self.assertIn("| idle | test |", output)

    def test_traffic_requires_a_receipt(self):
        status, output = self.run_bench("fill")
        self.assertEqual(status, 1, output)
        self.assertIn("missing traffic ledger", output)

    def test_trace_requires_a_completed_interaction(self):
        status, output = self.run_bench("trace", self.receipt())
        self.assertEqual(status, 1, output)
        self.assertIn("no completed value trace", output)

    def test_traffic_rejects_malformed_receipts(self):
        for receipt in (b"", b"{", b"{}", b"null", b"\xff", self.receipt(ordinals="12"),
                        self.receipt(plannedFrames=True), self.receipt(unappliedSuffix=-1),
                        self.receipt(ordinals=(1, 1)), self.receipt(ordinals=(2, 1)),
                        self.receipt(ordinals=(1, 3)), self.receipt(ordinals=(1, 2, 3))):
            with self.subTest(receipt=receipt):
                status, output = self.run_bench("fill", receipt)
                self.assertEqual(status, 1, output)
                self.assertIn("invalid traffic ledger", output)

    def test_complete_without_loss_succeeds(self):
        status, output = self.run_bench("fill", self.receipt())
        self.assertEqual(status, 0, output)
        self.assertIn("| 2 | 0 |", output)

    def test_traffic_rejects_lost_or_mismatched_frames(self):
        cases = [
            (self.receipt(ordinals=(1,)), "1/2 frames applied", "| 1 | 1 |"),
            (self.receipt(optional_drops=1), "1 dropped", "| 2 | 1 |"),
            (self.receipt(unappliedWithinPrefix=1), "1 unapplied", "| 2 | 1 |"),
            (self.receipt(outcome="incomplete"), "incomplete", "| 2 | 1 |"),
        ]
        for receipt, detail, summary in cases:
            with self.subTest(detail=detail):
                status, output = self.run_bench("fill", receipt)
                self.assertEqual(status, 1, output)
                self.assertIn("Regression: fill test", output)
                self.assertIn(detail, output)
                self.assertIn(summary, output)

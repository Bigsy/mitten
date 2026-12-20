"""Deterministic checks for the manual body storage benchmark."""
import contextlib
import io
import json
import socket
from collections import Counter
from dataclasses import replace
import tempfile
import time
import threading
from pathlib import Path
import unittest
from unittest import mock

import body_load


def sample(*, stalls=0, lag=0, small=10, download=100, **values):
    result = dict(stallsOverTarget=stalls, collectionStallsOverTarget=0, maxLoopLagMs=lag,
                  allStallsOverTarget=stalls, maxAllLoopLagMs=lag, seconds=30,
                  small={"p95ms": small}, large={"p95ms": 25}, download={"p95ms": download},
                  throughputMiBps=26, rssMiB=140, errors=0, flows=3000, stored=3000,
                  integrity={}, eventReader=dict(ended=True, termination="cleanEOF", pending_bytes=0),
                  drained=dict(origin=True, responses=True, flush=True), engineLogClean=True, readyFrames=1,
                  sessionMatches=True, samplingStopped=True, flushAnswers=1, engineExitCode=0,
                  rssSamples=30, samplingErrors=[], schedule={"valid": True}, clientDeadlineMet=True)
    result.update(values)
    return result


class BodyLoadTests(unittest.TestCase):
    def test_gc_before_load_can_overlap_a_late_tick_and_always_warns(self):
        metrics = body_load.loop_metrics({"lags": [(10.02, .2)], "collections": [(9.95, 9.951)]}, 10, 30)
        self.assertEqual(metrics["collectionStallsOverTarget"], 1)
        self.assertEqual(metrics["stallsOverTarget"], 0)
        self.assertEqual(metrics["longestCollectionMs"], 0)
        result = body_load.assess([sample()] * 2, [sample(), sample(**metrics)])
        self.assertEqual(result["on"]["collectionStallsOverTarget"], 1)
        self.assertIn("overlapped GC", result["warnings"][0])
        self.assertFalse(result["failures"])

    def test_overlapping_collections_include_both_window_edges_and_mid_stall(self):
        metrics = body_load.loop_metrics({
            "lags": [(10.04, .07), (15, .1), (19.99, .08)],
            "collections": [(9, 10.01), (14.93, 14.96), (19.98, 21)],
        }, 10, 10)
        self.assertEqual(metrics["collectionStallsOverTarget"], 3)
        self.assertEqual(metrics["stallsOverTarget"], 0)
        self.assertEqual(metrics["longestCollectionMs"], 30)

    def fixture(self, spool_on=True, payloads=body_load.PAYLOADS):
        paths = {"/small/run/0": "small", "/download/run/1": "download"}
        clients, completed, events, files = [], [], [], {}
        for index, (path, kind) in enumerate(paths.items()):
            flow = f"00000000-0000-0000-0000-{index:012d}"
            size = len(payloads[kind])
            disk = body_load.disk_size(size)
            clients.append(body_load.FetchResult(path, .01, .001, 200, size, path, True))
            completed.append((path, size))
            fields = dict(flowID=flow, url=f"http://127.0.0.1{path}")
            events.extend([
                dict(type="request", method="GET", request={"headers": []}, **fields),
                dict(type="request", flowID=flow, request={"body": {}}),
                dict(type="response", status=200, response={"headers": [[body_load.MARKER_HEADER, path]]}, **fields),
            ])
            if spool_on:
                events.append(dict(type="stored", bodies=[dict(flowID=flow, side="response", complete=True,
                                                                bytes=size, diskBytes=disk)]))
                files[f"{flow}.response"] = disk
        return dict(paths=paths, clients=clients, origin_requests=list(paths), origin_completed=completed,
                    events=events, spool_on=spool_on, evicted={}, retained=files)

    def assert_mismatch(self, fixture, check):
        checks, _ = body_load.integrity(**fixture)
        self.assertGreater(checks[check]["missing"] + checks[check]["extra"], 0, checks)

    def test_schedule_markers_are_unique_and_request_mix_is_unchanged(self):
        first, second = body_load.schedule(2, "first"), body_load.schedule(2, "second")
        self.assertEqual(len(first), 200)
        self.assertFalse(first.keys() & second.keys())
        self.assertEqual(Counter(first.values()), {"small": 172, "large": 18, "download": 10})
        self.assertEqual(len(body_load.PAYLOADS["download"]), 5 * body_load.MiB)

    def test_receipt_times_are_observed_through_the_real_reader_without_changing_events(self):
        fixture = self.fixture()
        timing = body_load.ReceiptTimes(fixture["paths"], body_load.PAYLOADS)
        started = time.monotonic() - 1
        sender, receiver = socket.socketpair()
        with sender, receiver:
            reader = body_load.EventReader(receiver, on_batch=timing.observe)
            sender.sendall(b"".join(json.dumps(e).encode() + b"\n" for e in fixture["events"]))
            sender.shutdown(socket.SHUT_WR)
            reader.thread.join(timeout=3)
            self.assertEqual(reader.diagnostics()["termination"], "cleanEOF")
            self.assertEqual(reader.seen(), fixture["events"])
        report = timing.summarize(fixture["clients"], started)
        for kind in ("small", "download"):
            self.assertEqual(report[kind]["evidenceCount"], 1)
            self.assertGreaterEqual(report[kind]["storedP95ms"], 0)
            self.assertGreaterEqual(report[kind]["storedFromStartP95ms"], report[kind]["storedP95ms"])

    def test_receipt_times_join_unique_response_and_storage_by_marker(self):
        fixture = self.fixture()
        timing = body_load.ReceiptTimes(fixture["paths"], body_load.PAYLOADS)
        small_response, small_stored = fixture["events"][2:4]
        download_response, download_stored = fixture["events"][6:8]
        timing.observe([small_response], 10.02)
        timing.observe([download_response, small_stored], 10.04)
        timing.observe([download_stored], 10.06)
        # Repeated frames and foreign paths cannot inflate the measured set or replace timestamps.
        timing.observe([small_response, small_stored, download_stored,
                        dict(small_response, url="http://127.0.0.1/unknown")], 10.2)
        report = timing.summarize(fixture["clients"], 10)
        self.assertEqual(report["small"], dict(evidenceCount=1, storedP50ms=20, storedP95ms=20,
                                                storedP99ms=20, storedMaxMs=20, storedFromStartP95ms=39))
        self.assertEqual(report["download"], dict(evidenceCount=1, storedP50ms=20, storedP95ms=20,
                                                   storedP99ms=20, storedMaxMs=20, storedFromStartP95ms=49))
        self.assertEqual(report["large"]["evidenceCount"], 0)
        self.assertIsNone(report["large"]["storedP95ms"])
        self.assertEqual(len(timing.responses), len(fixture["paths"]))
        self.assertEqual(len(timing.stored), len(fixture["paths"]))

    def test_receipt_time_requires_a_preceding_response_and_complete_matching_storage(self):
        for change in (dict(side="request"), dict(complete=False), dict(bytes=1), dict(diskBytes=1),
                       dict(reason="backlog"), dict(flowID="00000000-0000-0000-0000-999999999999")):
            with self.subTest(change=change):
                fixture = self.fixture()
                timing = body_load.ReceiptTimes(fixture["paths"], body_load.PAYLOADS)
                response, stored = fixture["events"][2:4]
                stored["bodies"][0].update(change)
                timing.observe([response, stored], 10.02)
                self.assertEqual(timing.summarize(fixture["clients"], 10)["small"]["evidenceCount"], 0)
        fixture = self.fixture()
        timing = body_load.ReceiptTimes(fixture["paths"], body_load.PAYLOADS)
        response, stored = fixture["events"][2:4]
        timing.observe([stored, response], 10.02)
        self.assertEqual(timing.summarize(fixture["clients"], 10)["small"]["evidenceCount"], 0)
        timing.observe([stored], 10.03)
        self.assertEqual(timing.summarize([], 10)["small"]["evidenceCount"], 0)
        self.assertEqual(timing.summarize(fixture["clients"], 10)["small"]["storedP95ms"], 10)

    def test_missing_receipt_times_fail_only_when_enabled_and_storage_is_on(self):
        on = sample(scheduled=2, flows=2, stored=2)
        on["small"]["evidenceCount"] = 1
        on["download"]["evidenceCount"] = 1
        off = sample(scheduled=2, flows=2, stored=0)
        self.assertFalse(body_load.assess([off], [on], receipt_times=True)["failures"])
        on["download"]["evidenceCount"] = 0
        self.assertFalse(body_load.assess([off], [on])["failures"])
        failures = body_load.assess([off], [on], receipt_times=True)["failures"]
        self.assertEqual(failures, ["round 1 storage on: receipt times for 1/2 scheduled flows"])

    def test_download_payload_selected_once_per_benchmark(self):
        for size in (2, 5, 8):
            with self.subTest(size=size), mock.patch.object(body_load, "run", return_value=sample()) as run:
                report = body_load.benchmark(Path("engine"), 30, 2, Path("tmp"), download_mib=size)
                payloads = run.call_args_list[0].kwargs["payloads"]
                self.assertEqual(report["downloadMiB"], size)
                self.assertFalse(report["receiptTimes"])
                self.assertEqual(len(payloads["download"]), size * body_load.MiB)
                self.assertIs(payloads["small"], body_load.SMALL)
                self.assertIs(payloads["large"], body_load.LARGE)
                for call in run.call_args_list:
                    self.assertIs(call.kwargs["payloads"], payloads)
                    self.assertFalse(call.kwargs["receipt_times"])
        self.assertEqual(len(body_load.PAYLOADS["download"]), 5 * body_load.MiB)

    def test_selected_download_size_is_used_in_receipt_validation(self):
        payloads = {**body_load.PAYLOADS, "download": b"d" * (8 * body_load.MiB)}
        fixture = self.fixture(payloads=payloads)
        checks, complete = body_load.integrity(**fixture, payloads=payloads)
        self.assertEqual(complete, 2)
        self.assertTrue(all(not entry["missing"] and not entry["extra"] for entry in checks.values()))
        self.assert_mismatch(fixture, "clientResponses")
        timing = body_load.ReceiptTimes(fixture["paths"], payloads)
        timing.observe(fixture["events"], 10.02)
        self.assertEqual(timing.summarize(fixture["clients"], 10)["download"]["evidenceCount"], 1)

    def test_benchmark_enables_receipt_times_in_both_modes(self):
        result = sample(scheduled=1, flows=1, stored=1)
        result["download"]["evidenceCount"] = 1
        with mock.patch.object(body_load, "run", return_value=result) as run:
            report = body_load.benchmark(Path("engine"), 30, 2, Path("tmp"), receipt_times=True, download_mib=8)
        self.assertTrue(report["receiptTimes"])
        self.assertFalse(report["summary"]["failures"])
        self.assertTrue(all(call.kwargs["receipt_times"] for call in run.call_args_list))

    def test_cli_passes_optional_receipt_times_and_download_size(self):
        with mock.patch("sys.argv", ["body_load.py", "engine", "--receipt-times", "--download-mib", "8"]), \
                mock.patch.object(body_load, "benchmark", return_value={"summary": {"failures": [], "warnings": []}}) as run, \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as complete:
            body_load.main()
        self.assertEqual(complete.exception.code, 0)
        self.assertEqual(run.call_args.kwargs, {"receipt_times": True, "download_mib": 8})
        with mock.patch("sys.argv", ["body_load.py", "engine", "--download-mib", "4"]), \
                contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as invalid:
            body_load.main()
        self.assertEqual(invalid.exception.code, 2)

    def test_exact_receipts_and_disk_bytes_in_each_mode(self):
        for spool in (False, True):
            with self.subTest(spool=spool):
                fixture = self.fixture(spool)
                if spool:
                    name = next(iter(fixture["retained"]))
                    fixture["evicted"][name] = fixture["retained"].pop(name)
                checks, complete = body_load.integrity(**fixture)
                self.assertTrue(all(not entry["missing"] and not entry["extra"] for entry in checks.values()), checks)
                self.assertEqual(complete, 2 if spool else 0)

    def test_client_and_origin_substitution_with_same_totals_fails(self):
        fixture = self.fixture()
        fixture["clients"][1] = fixture["clients"][0]
        self.assert_mismatch(fixture, "clientRequests")
        self.assert_mismatch(fixture, "clientResponses")
        fixture = self.fixture()
        fixture["origin_requests"][1] = fixture["origin_requests"][0]
        fixture["origin_completed"][1] = fixture["origin_completed"][0]
        self.assert_mismatch(fixture, "originRequests")
        self.assert_mismatch(fixture, "originResponses")

    def test_client_must_receive_matching_marker_payload_and_size(self):
        for values in (dict(marker="wrong"), dict(payload_matches=False), dict(size=1), dict(status=500)):
            with self.subTest(values=values):
                fixture = self.fixture()
                fixture["clients"][0] = replace(fixture["clients"][0], **values)
                self.assert_mismatch(fixture, "clientResponses")

    def test_bridge_request_head_body_and_response_are_matched_by_id(self):
        fixture = self.fixture()
        fixture["events"][4]["flowID"] = fixture["events"][0]["flowID"]
        self.assert_mismatch(fixture, "bridgeUniqueIDs")
        fixture = self.fixture()
        fixture["events"][5]["flowID"] = fixture["events"][0]["flowID"]
        self.assert_mismatch(fixture, "bridgeRequestBodies")
        fixture = self.fixture()
        fixture["events"][6]["flowID"] = fixture["events"][0]["flowID"]
        self.assert_mismatch(fixture, "bridgeResponses")
        fixture = self.fixture()
        fixture["events"][2]["response"]["headers"][0][1] = "/wrong"
        self.assert_mismatch(fixture, "bridgeResponses")
        fixture = self.fixture()
        fixture["events"].append(dict(type="error", flowID=fixture["events"][0]["flowID"]))
        self.assert_mismatch(fixture, "bridgeErrors")

    def test_storage_fails_on_wrong_count_side_completeness_or_bytes(self):
        for stored_change in (dict(complete=False), dict(side="request"), dict(bytes=1), dict(diskBytes=1),
                              dict(reason="backlog"), dict(flowID="00000000-0000-0000-0000-000000000009")):
            with self.subTest(change=stored_change):
                fixture = self.fixture()
                fixture["events"][3]["bodies"][0].update(stored_change)
                self.assert_mismatch(fixture, "storedCompleteBytes")
        fixture = self.fixture()
        fixture["events"].append(fixture["events"][3])
        self.assert_mismatch(fixture, "storedRecords")
        fixture = self.fixture()
        fixture["events"].pop(3)
        self.assert_mismatch(fixture, "storedRecords")
        fixture = self.fixture(False)
        fixture["events"].append(self.fixture()["events"][3])
        self.assert_mismatch(fixture, "storedRecords")

    def test_storage_requires_actual_files_and_no_duplicate_retirement(self):
        fixture = self.fixture()
        name = next(iter(fixture["retained"]))
        fixture["retained"][name] = 1
        self.assert_mismatch(fixture, "spoolFiles")
        fixture = self.fixture()
        name = next(iter(fixture["retained"]))
        fixture["evicted"][name] = fixture["retained"][name]
        self.assert_mismatch(fixture, "spoolFiles")
        fixture = self.fixture(False)
        fixture["retained"] = self.fixture()["retained"]
        self.assert_mismatch(fixture, "spoolFiles")

    def test_eviction_waits_for_completed_receipt_and_retains_actual_size(self):
        fixture = self.fixture()
        receipt = fixture["events"][3]
        closed, opened = list(fixture["retained"])
        app = mock.Mock(condition=threading.Condition(), events=[])
        with tempfile.TemporaryDirectory() as tmp:
            spool = Path(tmp)
            for name in (closed, opened):
                (spool / name).write_bytes(b"bytes")
            evictions = body_load.Evictions()
            evictions.collect(app, spool, 10)
            self.assertTrue((spool / opened).exists())
            app.events.append(receipt)
            evictions.collect(app, spool, 20)
            evictions.collect(app, spool, 21.9)
            self.assertTrue((spool / closed).exists())
            evictions.collect(app, spool, 22)
            self.assertFalse((spool / closed).exists())
            self.assertTrue((spool / opened).exists())
            self.assertEqual(evictions.evicted, {closed: 5})
            app.events.append(receipt)
            evictions.collect(app, spool, 25)
            self.assertFalse(evictions.pending)

    def test_reversed_order_still_pairs_the_same_round(self):
        with mock.patch.object(body_load, "run", side_effect=[sample(), sample(), sample(), sample()]) as run:
            report = body_load.benchmark(Path("engine"), 30, 2, Path("tmp"), True)
            self.assertEqual(report["pairOrder"], ("on", "off"))
            self.assertEqual([(call.args[2], call.args[3].name) for call in run.call_args_list],
                             [(True, "on-0"), (False, "off-0"), (True, "on-1"), (False, "off-1")])

    def test_integrity_reader_drain_and_ready_failures_are_independent_of_timing(self):
        cases = [dict(integrity={"bridgeResponses": {"missing": 1, "extra": 0}}),
                 dict(eventReader=dict(ended=True, termination="partialFrameEOF", pending_bytes=1)),
                 dict(drained=dict(origin=True, responses=True, flush=False)),
                 dict(readyFrames=2), dict(flushAnswers=2), dict(sessionMatches=False), dict(engineLogClean=False),
                 dict(engineExitCode=1), dict(samplingStopped=False), dict(rssSamples=0), dict(samplingErrors=["rss"]),
                 dict(schedule={"valid": False}), dict(clientDeadlineMet=False)]
        for case in cases:
            with self.subTest(case=case):
                report = body_load.assess([sample(**case), sample()], [sample(), sample()])
                self.assertTrue(report["failures"])

    def test_schedule_pressure_invalidates_load_at_more_than_five_percent_late(self):
        item = self.fixture()["clients"][0]
        late = replace(item, schedule_wait=.051)
        boundary = replace(item, schedule_wait=.050)
        self.assertTrue(body_load.schedule_metrics([boundary] * 19 + [late])["valid"])
        bad = body_load.schedule_metrics([item] * 18 + [late] * 2)
        self.assertEqual(bad["lateStarts"], 2)
        self.assertFalse(bad["valid"])
        self.assertFalse(body_load.schedule_metrics([])["valid"])

    def test_expired_client_window_stops_active_clients_and_rejects_new_ones(self):
        active = body_load.ActiveClients()
        connection = mock.Mock()
        self.assertTrue(active.add(connection))
        active.abort()
        connection.shutdown.assert_called_once()
        self.assertFalse(active.add(mock.Mock()))
        with mock.patch.object(body_load, "CLIENT_GRACE", 0):
            results, deadline_met = body_load.run_clients(1, {"/first": "small"}, time.monotonic() - 1, 0)
        self.assertEqual(results, [])
        self.assertFalse(deadline_met)

    def test_delayed_client_is_released_when_the_run_deadline_expires(self):
        started, released = threading.Event(), threading.Event()
        connection = mock.Mock()
        connection.shutdown.side_effect = lambda *_: released.set()

        def delayed(port, path, payload, due, deadline, active):
            self.assertTrue(active.add(connection))
            started.set()
            self.assertTrue(released.wait(1))
            active.remove(connection)
            return body_load.FetchResult(path, 0, 0, -1, 0, None, False)

        def deadline(futures, timeout):
            self.assertTrue(started.wait(1))
            return set(), set(futures)

        with mock.patch.object(body_load, "fetch", side_effect=delayed), \
                mock.patch.object(body_load.concurrent.futures, "wait", side_effect=deadline):
            results, deadline_met = body_load.run_clients(1, {"/request": "small"}, time.monotonic(), 1)
        self.assertFalse(deadline_met)
        self.assertEqual(len(results), 1)
        self.assertFalse(results[0].valid())
        connection.shutdown.assert_called_once()

    def test_origin_arrival_delay_uses_each_markers_scheduled_time(self):
        paths = {"/first": "small", "/second": "download", "/third": "small"}
        arrivals = [("/second", 10.1), ("/first", 10.03), ("/third", 10.03), ("/unknown", 10.5)]
        delays = body_load.origin_arrival_delays(paths, arrivals, 10)
        self.assertEqual([round(value, 2) for value in delays["small"]], [.03, .01])
        self.assertEqual([round(value, 2) for value in delays["download"]], [.09])
        self.assertEqual(delays["large"], [])

    def test_gc_sensitivity_displays_an_all_stalls_majority_without_changing_gate(self):
        metrics = body_load.loop_metrics({"lags": [(10.2, .2)], "collections": [(10.1, 10.101)]}, 10, 30)
        self.assertEqual(metrics["allStallsOverTarget"], 1)
        self.assertEqual(metrics["maxAllLoopLagMs"], 200)
        result = body_load.assess([sample()] * 2, [sample(**metrics)] * 2)
        self.assertEqual(result["allStallOverBudgetRounds"], [1, 2])
        self.assertEqual(result["overBudgetRounds"]["loop"], [])
        self.assertFalse(result["failures"])
        self.assertTrue(any("would change" in warning for warning in result["warnings"]))

    def test_failed_run_preserves_prior_samples_without_exception_contents(self):
        with mock.patch.object(body_load, "run", side_effect=[sample(), sample(), ValueError("sensitive")]):
            report = body_load.benchmark(Path("engine"), 30, 3, Path("tmp"))
        self.assertEqual(report["off"], [sample()])
        self.assertEqual(report["on"], [sample()])
        self.assertIn("round 2 storage off", report["summary"]["failures"][0])
        self.assertNotIn("sensitive", str(report))

    def test_interrupted_reader_diagnostics_are_preserved(self):
        marker = "fixture"
        app = mock.Mock()
        app.diagnostics.return_value = {"ended": False, "frame_counts": {"response": 1}}
        with self.assertRaises(body_load.InterruptedRun) as caught:
            with body_load.report_reader_failures(app, marker):
                raise ValueError("secret")
        with mock.patch.object(body_load, "run", side_effect=caught.exception):
            report = body_load.benchmark(Path("engine"), 30, 2, Path("tmp"))
        self.assertEqual(report["interrupted"]["marker"], marker)
        self.assertEqual(report["interrupted"]["eventReader"], app.diagnostics.return_value)
        self.assertNotIn("secret", str(report))

    def test_cli_requires_repeated_pairs(self):
        with mock.patch("sys.argv", ["body_load.py", "engine", "--rounds", "1"]), \
                contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
            body_load.main()
        self.assertEqual(error.exception.code, 2)

    def test_stalls_use_full_window_and_separate_collection_ticks(self):
        recorded = {
            "lags": [(9, .2), (12, .050), (14, .051), (16, .08), (17, .06), (41, .3)]
                    + [(at, .055) for at in range(20, 27)],
            "collections": [(15.91, 15.96), (16.99, 17.01)],
        }
        result = body_load.loop_metrics(recorded, 10, 30)
        self.assertEqual(result["stallsOverTarget"], 8)
        self.assertEqual(result["collectionStallsOverTarget"], 2)
        self.assertEqual(result["worstStallsMs"], [55] * 5)
        self.assertEqual(result["worstCollectionStallsMs"], [80, 60])
        self.assertEqual(result["maxLoopLagMs"], 55)

    def test_isolated_stall_warns_and_counts_toward_frequency(self):
        result = body_load.assess([sample()] * 3, [sample(), sample(stalls=1, lag=53.4), sample()])
        self.assertFalse(result["failures"])
        self.assertTrue(result["warnings"])
        self.assertEqual(result["overBudgetRounds"]["loop"], [2])
        self.assertEqual(result["on"]["stallsOverTarget"], 1)
        self.assertEqual(result["on"]["stallsPerMinute"], .67)

    def test_repeated_stall_frequency_or_severity_fails(self):
        control = sample(stalls=1, lag=60)
        for regression in (sample(stalls=2, lag=55), sample(stalls=1, lag=70.1)):
            with self.subTest(regression=regression):
                result = body_load.assess([control] * 3, [regression, sample(), regression])
                self.assertTrue(result["failures"])
                self.assertEqual(result["overBudgetRounds"]["loop"], [1, 3])

    def test_noisy_control_stays_visible_without_blame(self):
        result = body_load.assess([sample(stalls=1, lag=60)] * 3, [sample(stalls=1, lag=70)] * 3)
        self.assertFalse(result["failures"])
        self.assertTrue(result["warnings"])
        self.assertEqual(result["off"]["stallsPerMinute"], 2)

    def test_latency_uses_paired_budgets_and_same_kind_majority(self):
        controls = [sample(), sample(small=20), sample()]
        runs = [sample(small=10), sample(small=26), sample(small=16)]
        result = body_load.assess(controls, runs)
        self.assertEqual(result["on"]["medianP95ms"]["small"], 16)
        self.assertEqual(result["overBudgetRounds"]["small"], [2, 3])
        self.assertTrue(result["failures"])
        # A 5 ms or 10% increase is allowed. Different isolated misses stay separate.
        runs = [sample(small=15, download=110), sample(small=26), sample(download=111)]
        result = body_load.assess(controls, runs)
        self.assertEqual(result["overBudgetRounds"]["small"], [2])
        self.assertEqual(result["overBudgetRounds"]["download"], [3])
        self.assertFalse(result["failures"])
        self.assertEqual(len(result["warnings"]), 2)

    def test_short_or_tied_runs_cannot_establish_a_recurring_timing_miss(self):
        for count in (1, 2, 4):
            with self.subTest(count=count):
                runs = [sample(small=50)] * max(1, count // 2)
                result = body_load.assess([sample()] * count, runs + [sample()] * (count - len(runs)))
                self.assertTrue(result["warnings"])
                self.assertFalse(result["failures"])

    def test_non_timing_failures_are_never_downgraded(self):
        for issue in (dict(stored=2999), dict(errors=1), dict(rssMiB=205), dict(throughputMiBps=23)):
            with self.subTest(issue=issue):
                self.assertTrue(body_load.assess([sample()], [sample(**issue)])["failures"])
        self.assertTrue(body_load.assess([sample(errors=1)], [sample(errors=1)])["failures"])

    def test_incomplete_pairs_rejected(self):
        for left, right in (([], []), ([sample()], []), ([sample()], [sample()] * 2)):
            with self.assertRaises(ValueError):
                body_load.assess(left, right)

"""Unit checks for Tests/origin_helpers.py, the helpers the loopback acceptance scripts share.

They pin what the scripts relied on before the helpers moved: wait_for's 100 polls 50 ms
apart, its order of checks and its two failure messages. The newer helpers are checked against
real sockets, processes and certificates.
"""
import asyncio
from contextlib import ExitStack
import http.server
import io
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest import mock

import control_origin
import h2_client
import mock_origin
import origin_helpers


class Clock:
    def __init__(self):
        self.sleeps = []

    def sleep(self, seconds):
        self.sleeps.append(seconds)

    def monotonic(self):
        return sum(self.sleeps)


class Process:
    """Stands in for subprocess.Popen: poll() sets returncode once the process has exited."""

    def __init__(self, exits_on_poll=None, code=3):
        self.polls = 0
        self.exits_on_poll = exits_on_poll
        self.code = code
        self.returncode = None

    def poll(self):
        self.polls += 1
        if self.exits_on_poll is not None and self.polls >= self.exits_on_poll:
            self.returncode = self.code
        return self.returncode


class Predicate:
    def __init__(self, *results):
        self.results = list(results)
        self.calls = 0

    def __call__(self):
        self.calls += 1
        return self.results.pop(0) if self.results else None


class WaitForTests(unittest.TestCase):
    def wait(self, predicate, process):
        clock = Clock()
        with mock.patch.object(origin_helpers, "time", clock):
            try:
                return origin_helpers.wait_for(predicate, process), clock
            except Exception as error:
                error.clock = clock
                raise

    def test_returns_the_predicates_own_value_once_it_is_truthy(self):
        ready = ['{"ports": {}}']
        predicate, process = Predicate([], None, 0, "", ready), Process()
        result, clock = self.wait(predicate, process)
        self.assertIs(result, ready)
        self.assertEqual(predicate.calls, 5)
        self.assertEqual(process.polls, 4)
        self.assertEqual(clock.sleeps, [.05] * 4)

    def test_returns_at_once_without_polling_or_sleeping(self):
        predicate, process = Predicate(True), Process(exits_on_poll=1)
        result, clock = self.wait(predicate, process)
        self.assertIs(result, True)
        self.assertEqual((predicate.calls, process.polls, clock.sleeps), (1, 0, []))

    def test_a_ready_predicate_wins_over_an_exited_process(self):
        # The predicate is checked before the process on every pass.
        predicate, process = Predicate(None, "ready"), Process(exits_on_poll=2)
        result, clock = self.wait(predicate, process)
        self.assertEqual(result, "ready")
        self.assertEqual((predicate.calls, process.polls, clock.sleeps), (2, 1, [.05]))

    def test_an_early_exit_raises_with_the_return_code(self):
        predicate, process = Predicate(), Process(exits_on_poll=3, code=3)
        with self.assertRaises(RuntimeError) as raised:
            self.wait(predicate, process)
        self.assertIs(type(raised.exception), RuntimeError)
        self.assertEqual(str(raised.exception), "Fixture process exited with 3")
        self.assertEqual((predicate.calls, process.polls, raised.exception.clock.sleeps), (3, 3, [.05, .05]))

    def test_an_exit_with_status_zero_still_counts_as_an_exit(self):
        predicate, process = Predicate(), Process(exits_on_poll=1, code=0)
        with self.assertRaises(RuntimeError) as raised:
            self.wait(predicate, process)
        self.assertEqual(str(raised.exception), "Fixture process exited with 0")
        self.assertEqual((predicate.calls, process.polls, raised.exception.clock.sleeps), (1, 1, []))

    def test_an_exit_on_the_first_poll_raises_before_any_sleep(self):
        predicate, process = Predicate(), Process(exits_on_poll=1, code=-15)
        with self.assertRaises(RuntimeError) as raised:
            self.wait(predicate, process)
        self.assertEqual(str(raised.exception), "Fixture process exited with -15")
        self.assertEqual((predicate.calls, process.polls, raised.exception.clock.sleeps), (1, 1, []))

    def test_times_out_after_100_polls_50_ms_apart(self):
        # A predicate that would succeed on the 101st call is never consulted.
        predicate, process = Predicate(*([None] * 100), "too late"), Process()
        with self.assertRaises(TimeoutError) as raised:
            self.wait(predicate, process)
        self.assertIs(type(raised.exception), TimeoutError)
        self.assertEqual(str(raised.exception), "Fixture did not become ready")
        self.assertEqual((predicate.calls, process.polls), (100, 100))
        self.assertEqual(raised.exception.clock.sleeps, [.05] * 100)


class OptionalProcessTests(unittest.TestCase):
    def test_without_a_process_it_only_polls(self):
        clock = Clock()
        predicate = Predicate(None, None, "ready")
        with mock.patch.object(origin_helpers, "time", clock):
            self.assertEqual(origin_helpers.wait_for(predicate), "ready")
        self.assertEqual(clock.sleeps, [.05, .05])

    def test_attempts_bound_the_polls(self):
        clock = Clock()
        predicate = Predicate()
        with mock.patch.object(origin_helpers, "time", clock), self.assertRaises(TimeoutError):
            origin_helpers.wait_for(predicate, Process(), attempts=200)
        self.assertEqual((predicate.calls, len(clock.sleeps)), (200, 200))


class PollUntilTests(unittest.TestCase):
    def test_returns_the_first_truthy_value(self):
        predicate = Predicate(0, [], "ready")
        self.assertEqual(origin_helpers.poll_until(predicate, timeout=1, interval=0), "ready")
        self.assertEqual(predicate.calls, 3)

    def test_returns_the_last_falsy_value_after_the_timeout_without_raising(self):
        started = time.monotonic()
        self.assertEqual(origin_helpers.poll_until(lambda: 0, timeout=.05, interval=.01), 0)
        self.assertGreaterEqual(time.monotonic() - started, .05)

    def test_the_async_twin_lets_the_loop_run_between_polls(self):
        async def check():
            state = []
            asyncio.get_running_loop().call_later(.02, state.append, "done")
            return await origin_helpers.async_poll_until(lambda: state, timeout=1, interval=.005)
        self.assertEqual(asyncio.run(check()), ["done"])
        self.assertEqual(asyncio.run(origin_helpers.async_poll_until(lambda: None, timeout=.02)), None)


class SettingsTests(unittest.TestCase):
    def test_default_limits_are_the_ones_the_fixtures_spelled_out(self):
        self.assertEqual(origin_helpers.DEFAULT_LIMITS, "body=67108864,ceiling=1342177280,floor=1,queue=33554432")
        self.assertEqual(origin_helpers.limits(body=4 << 20, ceiling=512 << 20),
                         "body=4194304,ceiling=536870912,floor=1,queue=33554432")

    def test_policy_inspects_nothing_unless_named(self):
        self.assertEqual(origin_helpers.policy(), {"revision": 1, "apps": [], "httpsApps": [], "httpsDomains": [],
                                                   "system": False, "paused": False})
        self.assertEqual(origin_helpers.policy(domains=("a.test",), development=True, revision=2)["httpsDomains"], ["a.test"])
        self.assertEqual(origin_helpers.policy(revision=2)["revision"], 2)


class ProcessTests(unittest.TestCase):
    def test_spawn_engine_logs_output_and_stops_the_process_on_exit(self):
        with ExitStack() as resources:
            root = origin_helpers.fixture_root(resources, "mitten-helpers-")
            self.assertTrue(str(root).startswith("/tmp/mitten-helpers-"), root)
            process = origin_helpers.spawn_engine(
                resources, [sys.executable, "-c", "import time; print('started', flush=True); time.sleep(30)"],
                root / "engine.log")
            origin_helpers.wait_for(lambda: "started" in (root / "engine.log").read_text(), process)
        self.assertIsNotNone(process.returncode)

    def test_stop_kills_a_process_that_ignores_terminate(self):
        process = mock.Mock()
        process.poll.return_value = None
        process.wait.side_effect = [subprocess.TimeoutExpired("engine", 5), 0]
        origin_helpers.stop(process)
        self.assertEqual([call[0] for call in process.mock_calls], ["poll", "terminate", "wait", "kill", "wait"])

    def test_log_tail_prints_the_end_of_the_log_when_the_block_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "engine.log"
            log.write_text("x" * 10 + "tail")
            output = io.StringIO()
            with mock.patch.object(sys, "stderr", output), self.assertRaises(KeyError):
                with origin_helpers.log_tail(log, "engine log", size=4):
                    raise KeyError
        self.assertEqual(output.getvalue(), "--- engine log ---\ntail\n")

    def test_assert_clean_log_counts_an_error_logged_while_the_engine_stops(self):
        with ExitStack() as resources:
            root = origin_helpers.fixture_root(resources, "mitten-helpers-")
            (root / "clean.log").write_text("started\n")
            self.assertEqual(origin_helpers.assert_clean_log(root / "clean.log"), "started\n")
            script = ("import signal, sys, time\n"
                      "signal.signal(signal.SIGTERM, lambda *_: sys.exit(print('Addon error: done', flush=True)))\n"
                      "print('started', flush=True)\n"
                      "time.sleep(30)\n")
            process = origin_helpers.spawn_engine(resources, [sys.executable, "-c", script], root / "engine.log")
            origin_helpers.wait_for(lambda: "started" in (root / "engine.log").read_text(), process)
            with self.assertRaisesRegex(AssertionError, "Addon error: done"):
                origin_helpers.assert_clean_log(root / "engine.log", process)
            self.assertEqual(process.returncode, 0)


class EventReaderTests(unittest.TestCase):
    def setUp(self):
        self.app, self.engine, self.reader = self.make_reader()

    def make_reader(self, receive_error=None):
        app, engine = socket.socketpair()
        connection = app
        if receive_error is not None:
            class FailingEOF:
                def recv(self, size):
                    chunk = app.recv(size)
                    if not chunk:
                        raise receive_error
                    return chunk
            connection = FailingEOF()
        reader = origin_helpers.EventReader(connection)

        def close():
            # Closing the peer wakes recv. Join outside condition before closing the reader's socket.
            engine.close()
            reader.thread.join(2)
            app.close()
            self.assertFalse(reader.thread.is_alive())

        self.addCleanup(close)
        return app, engine, reader

    def ended(self, reader=None):
        reader = reader or self.reader
        reader.thread.join(2)
        self.assertFalse(reader.thread.is_alive())
        self.assertTrue(reader.ended)
        return reader.diagnostics()

    def emit(self, *events):
        self.engine.sendall(b"".join(json.dumps(event).encode() + b"\n" for event in events))

    def test_optional_observer_gets_one_timestamp_per_nonempty_decoded_batch(self):
        connection = mock.Mock()
        connection.recv.side_effect = [b'{"type":"res', b'ponse"}\n{"type":"stored"}\n', b""]
        observed = mock.Mock()
        clock = mock.Mock()
        clock.monotonic.return_value = 42.25
        with mock.patch.object(origin_helpers, "time", clock):
            reader = origin_helpers.EventReader(connection, on_batch=observed)
            self.assertEqual(self.ended(reader)["termination"], "cleanEOF")
        observed.assert_called_once_with([{"type": "response"}, {"type": "stored"}], 42.25)
        clock.monotonic.assert_called_once_with()
        self.assertEqual(reader.seen(), [{"type": "response"}, {"type": "stored"}])

    def test_default_reader_does_not_sample_the_clock_for_frames(self):
        connection = mock.Mock()
        connection.recv.side_effect = [b'{"type":"response"}\n', b""]
        clock = mock.Mock()
        with mock.patch.object(origin_helpers, "time", clock):
            reader = origin_helpers.EventReader(connection)
            self.assertEqual(self.ended(reader)["termination"], "cleanEOF")
        clock.monotonic.assert_not_called()

    def test_wait_keeps_events_unless_asked_to_consume_them(self):
        self.emit({"type": "ready"}, {"type": "request", "flowID": "a"})
        self.assertEqual(self.reader.wait(lambda event: event["type"] == "request")["flowID"], "a")
        self.assertEqual(len(self.reader.seen()), 2)
        self.reader.wait(lambda event: event["type"] == "ready", consume=True)
        self.assertEqual(self.reader.seen(), [{"type": "request", "flowID": "a"}])

    def test_wait_all_returns_every_match_so_far(self):
        self.emit({"type": "tunnel", "n": 1}, {"type": "tunnel", "n": 2}, {"type": "other"})
        self.reader.wait(lambda event: event["type"] == "other")
        self.assertEqual([event["n"] for event in self.reader.wait_all(lambda event: event["type"] == "tunnel")], [1, 2])

    def test_a_closed_socket_ends_the_wait_before_its_timeout(self):
        self.engine.sendall(b'{"type": "ready"}\n\n')
        self.engine.close()
        started = time.monotonic()
        with self.assertRaises(AssertionError):
            self.reader.wait(lambda event: event["type"] == "answer", timeout=5)
        self.assertLess(time.monotonic() - started, 2)
        self.assertEqual(self.reader.seen(), [{"type": "ready"}])
        metadata = self.ended()
        self.assertEqual(metadata["termination"], "cleanEOF")
        self.assertEqual(metadata["pending_bytes"], 0)
        self.assertEqual(metadata["decoded_frames"], 1)
        self.assertEqual(metadata["frame_counts"], {"ready": 1})

    def test_partial_frame_eof_keeps_the_valid_prefix_and_reports_only_metadata(self):
        first = b'{"type":"request","flowID":"private-id","body":"private body"}\n'
        partial = b'{"type":"stored","private":"private pending bytes"}'
        self.engine.sendall(first + partial)
        self.engine.shutdown(socket.SHUT_WR)
        metadata = self.ended()
        self.assertEqual(metadata["termination"], "partialFrameEOF")
        self.assertEqual(metadata["received_bytes"], len(first + partial))
        self.assertEqual(metadata["pending_bytes"], len(partial))
        self.assertEqual(metadata["decoded_frames"], 1)
        self.assertEqual(metadata["frame_counts"], {"request": 1})
        self.assertEqual(len(self.reader.seen()), 1)
        with self.assertRaises(AssertionError) as failure:
            self.reader.wait(lambda event: event["type"] == "stored")
        self.assertIn("partialFrameEOF", str(failure.exception))
        self.assertNotIn("private", str(failure.exception))
        self.assertTrue(failure.exception.__suppress_context__)

    def test_malformed_json_retains_earlier_valid_frames_and_wakes_waiters(self):
        first = b'{"type":"ready"}\n'
        malformed = b'{"type":"stored","private":"malformed secret",}\n'
        self.engine.sendall(first + malformed)
        # Leave the peer open: the decoding failure itself must end the reader and wake waiters.
        with self.assertRaises(AssertionError) as failure:
            self.reader.wait(lambda event: event["type"] == "stored")
        metadata = self.ended()
        self.assertEqual(metadata["termination"], "malformedFrame")
        self.assertEqual(metadata["received_bytes"], len(first + malformed))
        self.assertEqual(metadata["pending_bytes"], len(malformed))
        self.assertEqual(metadata["frame_counts"], {"ready": 1})
        self.assertEqual(self.reader.seen(), [{"type": "ready"}])
        self.assertNotIn("secret", str(failure.exception))

    def test_non_event_json_frames_fail_instead_of_reaching_predicates(self):
        for frame in (b'null\n', b'["private"]\n', b'{"private":"secret"}\n', b'{"type":42}\n'):
            with self.subTest(frame_length=len(frame)):
                _, peer, reader = self.make_reader()
                peer.sendall(frame)
                metadata = self.ended(reader)
                self.assertEqual(metadata["termination"], "malformedFrame")
                self.assertEqual(metadata["pending_bytes"], len(frame))
                self.assertEqual(reader.seen(), [])
                with self.assertRaises(AssertionError):
                    reader.wait(lambda event: event["type"] == "stored")

    def test_invalid_utf8_is_a_decode_failure_without_exception_or_frame_text(self):
        frame = b'{"type":"stored","private":"\xff"}\n'
        self.engine.sendall(frame)
        metadata = self.ended()
        self.assertEqual(metadata["termination"], "decodeFailure")
        self.assertEqual(metadata["pending_bytes"], len(frame))
        self.assertEqual(metadata["decoded_frames"], 0)
        with self.assertRaises(AssertionError) as failure:
            self.reader.wait(lambda event: False)
        self.assertNotIn("private", str(failure.exception))
        self.assertNotIn("codec", str(failure.exception))

    def test_unexpected_decoder_exception_is_also_body_free(self):
        with mock.patch.object(origin_helpers.json, "loads", side_effect=RuntimeError("private exception text")):
            self.engine.sendall(b'{"type":"request"}\n')
            metadata = self.ended()
        self.assertEqual(metadata["termination"], "decodeFailure")
        with self.assertRaises(AssertionError) as failure:
            self.reader.wait(lambda event: False)
        self.assertNotIn("private", str(failure.exception))

    def test_receive_errors_always_end_and_wake_the_reader_without_exception_text(self):
        for error, expected in ((ConnectionResetError("private socket detail"), "socketError"),
                                (RuntimeError("private receive detail"), "readerError"),
                                (KeyboardInterrupt("private thread detail"), "readerError")):
            with self.subTest(termination=expected):
                _, peer, reader = self.make_reader(receive_error=error)
                partial = b'{"private":"secret"}'
                peer.sendall(partial)
                with mock.patch.object(threading, "excepthook") as unhandled:
                    peer.shutdown(socket.SHUT_WR)
                    metadata = self.ended(reader)
                unhandled.assert_not_called()
                self.assertEqual(metadata["termination"], expected)
                self.assertEqual(metadata["pending_bytes"], len(partial))
                with self.assertRaises(AssertionError) as failure:
                    reader.wait(lambda event: False)
                self.assertNotIn("private", str(failure.exception))
                self.assertNotIn("secret", str(failure.exception))

    def test_live_partial_frame_times_out_without_ending_reader_then_completes(self):
        prefix = b'{"type":"response","body":"private'
        self.engine.sendall(prefix)
        with self.reader.condition:
            self.assertTrue(self.reader.condition.wait_for(lambda: self.reader.pending_bytes == len(prefix), timeout=2))
        with self.assertRaises(AssertionError) as failure:
            self.reader.wait(lambda event: event["type"] == "response", timeout=0)
        metadata = self.reader.diagnostics()
        self.assertFalse(metadata["ended"])
        self.assertIsNone(metadata["termination"])
        self.assertEqual(metadata["pending_bytes"], len(prefix))
        self.assertEqual(metadata["decoded_frames"], 0)
        self.assertNotIn("private", str(failure.exception))
        self.engine.sendall(b' body"}\n')
        self.assertEqual(self.reader.wait(lambda event: event["type"] == "response")["body"], "private body")
        self.engine.shutdown(socket.SHUT_WR)
        self.assertEqual(self.ended()["termination"], "cleanEOF")

    def test_stalled_decode_does_not_hold_the_waiters_lock(self):
        entered, release = threading.Event(), threading.Event()
        loads = json.loads

        def decode(line):
            entered.set()
            if not release.wait(2):
                raise RuntimeError("Test did not release decoder")
            return loads(line)

        frame = b'{"type":"response","body":"private body"}\n'
        with mock.patch.object(origin_helpers.json, "loads", side_effect=decode):
            try:
                self.engine.sendall(frame)
                self.assertTrue(entered.wait(2))
                with self.assertRaises(AssertionError) as failure:
                    self.reader.wait(lambda event: False, timeout=0)
                metadata = self.reader.diagnostics()
                self.assertFalse(metadata["ended"])
                self.assertEqual(metadata["pending_bytes"], len(frame))
                self.assertEqual(metadata["decoded_frames"], 0)
                self.assertNotIn("private", str(failure.exception))
            finally:
                release.set()
                self.engine.shutdown(socket.SHUT_WR)
                metadata = self.ended()
        self.assertEqual(metadata["termination"], "cleanEOF")
        self.assertEqual(metadata["pending_bytes"], 0)
        self.assertEqual(metadata["frame_counts"], {"response": 1})

    def test_sparse_counts_never_use_traffic_labels_and_survive_consumption(self):
        self.emit({"type": "private unknown type", "body": "private payload"}, {"type": "ready"})
        self.reader.wait(lambda event: event["type"] == "ready", consume=True)
        self.engine.shutdown(socket.SHUT_WR)
        metadata = self.ended()
        self.assertEqual(metadata["decoded_frames"], 2)
        self.assertEqual(metadata["frame_counts"], {"other": 1, "ready": 1})
        metadata["frame_counts"]["other"] = 100
        self.assertEqual(self.reader.diagnostics()["frame_counts"]["other"], 1)
        with self.assertRaises(AssertionError) as failure:
            self.reader.wait(lambda event: False)
        self.assertNotIn("private", str(failure.exception))
        self.assertLess(len(str(failure.exception)), 500)

    def test_send_command_writes_one_line(self):
        self.reader.send_command("c1", "ping", extra=1)
        self.assertEqual(json.loads(self.engine.recv(1024)), {"v": 1, "id": "c1", "type": "ping", "extra": 1})


class CertificateTests(unittest.TestCase):
    def test_a_leaf_from_the_test_authority_verifies_by_name_and_address(self):
        with ExitStack() as resources:
            root = origin_helpers.fixture_root(resources, "mitten-helpers-")
            authority = origin_helpers.make_ca(root, "ca", "Helper CA")
            key, cert = origin_helpers.issue_leaf(root, "leaf", authority, "DNS:origin.mitten.test,IP:127.0.0.1")
            context = origin_helpers.server_context(cert, key)
            listener = resources.enter_context(socket.create_server(("127.0.0.1", 0)))
            port = listener.getsockname()[1]

            def accept():
                connection, _ = listener.accept()
                with context.wrap_socket(connection, server_side=True) as tls:
                    tls.sendall(b"ok")

            for host in ("origin.mitten.test", "127.0.0.1"):
                worker = threading.Thread(target=accept)
                worker.start()
                with origin_helpers.connect(port, authority[1], host) as tls:
                    self.assertEqual(tls.recv(2), b"ok")
                worker.join()

    def test_a_self_signed_origin_serves_https(self):
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(204)
                self.end_headers()

            def log_message(self, *_):
                pass

        with ExitStack() as resources:
            root = origin_helpers.fixture_root(resources, "mitten-helpers-")
            cert, key = origin_helpers.self_signed(root, "origin", "DNS:localhost,IP:127.0.0.1", "localhost")
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            server.socket = origin_helpers.server_context(cert, key).wrap_socket(server.socket, server_side=True)
            origin_helpers.serve(resources, server)
            client = origin_helpers.http_client(server.server_port, cert)
            try:
                client.request("GET", "/")
                self.assertEqual(client.getresponse().status, 204)
            finally:
                client.close()


class PortLeaseTests(unittest.TestCase):
    def test_two_active_fixtures_do_not_reuse_a_leased_port(self):
        probe = mock.MagicMock()
        with tempfile.TemporaryDirectory() as directory, ExitStack() as first, ExitStack() as second:
            with mock.patch.object(origin_helpers, "gettempdir", return_value=directory), \
                    mock.patch.object(origin_helpers, "ephemeral_ranges", return_value=(range(0, 20000), range(20002, 65536))), \
                    mock.patch.object(origin_helpers.random, "sample", side_effect=lambda sequence, count: sequence), \
                    mock.patch.object(origin_helpers, "bound_socket", probe):
                self.assertEqual(origin_helpers.lease_port(first), 20000)
                self.assertEqual(origin_helpers.lease_port(second), 20001)
                first.close()
                with ExitStack() as third:
                    self.assertEqual(origin_helpers.lease_port(third), 20000)


class ConsumerTests(unittest.TestCase):
    def test_parcel_waits_for_complete_record_after_a_cold_start(self):
        log = mock.Mock()
        log.open.side_effect = lambda *args: io.BytesIO(next(lines))
        lines = iter([b""] * 600 + [b'{"ports":', b'{"ports": {}}\n{"marker":"later"}\n'])
        clock = Clock()
        with mock.patch.object(origin_helpers, "time", clock), mock.patch.object(sys, "stderr", io.StringIO()) as errors:
            self.assertEqual(origin_helpers.parcel_config(log, Process()), {"ports": {}})
        self.assertEqual(clock.sleeps, [.05] * 601)
        self.assertIn("Parcel startup record received after 30.", errors.getvalue())
        self.assertNotIn("marker", errors.getvalue())

    def test_parcel_startup_is_bounded_and_still_fails_on_child_exit(self):
        log = mock.Mock()
        log.open.side_effect = lambda *args: io.BytesIO(b'{"ports":')
        clock = Clock()
        with mock.patch.object(origin_helpers, "time", clock):
            with self.assertRaisesRegex(RuntimeError, "exited with 3"):
                origin_helpers.parcel_config(log, Process(exits_on_poll=1))
            self.assertEqual(clock.sleeps, [])
            with self.assertRaisesRegex(TimeoutError, "no complete startup record after 60.0s"):
                origin_helpers.parcel_config(log, Process())

    def test_both_scripts_use_the_shared_parcel_config(self):
        for script in (mock_origin, control_origin):
            with self.subTest(script=script.__name__):
                self.assertIs(script.parcel_config, origin_helpers.parcel_config)

    def test_both_scripts_use_the_shared_h2_client(self):
        for script in (mock_origin, control_origin):
            with self.subTest(script=script.__name__):
                self.assertIs(script.H2, h2_client.H2)

    def test_mock_fixture_waits_for_queue_release_after_the_body_is_stored(self):
        size = 16 << 20
        rows = [
            {"type": "response", "status": 203, "flowID": "flow",
             "response": {"headers": [["X-Mitten-Test", "large-mock"]]}},
            {"type": "stored", "bodies": [{"flowID": "flow", "side": "response", "complete": True, "bytes": size}]},
        ]
        log = "".join(json.dumps(row) + "\n" for row in rows).encode()
        events = types.SimpleNamespace(open=lambda _: io.BytesIO(log))
        send = mock.Mock(side_effect=[{"queued": size + 27}, {"queued": 0}])
        clock = Clock()
        with mock.patch.object(origin_helpers, "time", clock):
            mock_origin.wait_for_stored_response(events, Process(), send, 0, "large-mock", 203, size)
        self.assertEqual(send.call_args_list, [mock.call("probe"), mock.call("probe")])
        self.assertEqual(clock.sleeps, [.05])


if __name__ == "__main__":
    unittest.main()

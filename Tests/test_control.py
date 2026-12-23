"""Control channel tests: the app's commands on the event socket and the engine's answers."""
import asyncio
import collections
import itertools
import json
import os
from pathlib import Path
import select
import socket
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch


if __package__:
    from .bridge_test_support import patch_engine, with_state
    from .origin_helpers import poll_until
    from .control_test_support import bridge, module, Flow, hold
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import patch_engine, with_state
        from origin_helpers import poll_until
        from control_test_support import bridge, module, Flow, hold


class CommandReaderTests(unittest.TestCase):
    def test_lines_join_across_chunks_and_split_within_one(self):
        reader = bridge.CommandReader()
        self.assertEqual(reader.feed(b'{"a"'), [])
        self.assertEqual(reader.feed(b':1}\n{"b":2}\n{"c"'), [b'{"a":1}', b'{"b":2}'])
        self.assertEqual(reader.feed(b""), [])
        self.assertEqual(reader.feed(b':3}\n\n'), [b'{"c":3}', b""])

    def test_oversized_line_is_reported_once_and_skipped_to_its_newline(self):
        reader = bridge.CommandReader(limit=8)
        self.assertEqual(reader.feed(b"12345678\n"), [b"12345678"])
        self.assertEqual(reader.feed(b"1234"), [])
        self.assertEqual(reader.feed(b"56789"), [None])
        self.assertEqual(reader.feed(b"more bytes without an end"), [])
        self.assertEqual(reader.feed(b"tail\nok\n"), [b"ok"])
        self.assertEqual(reader.feed(b"x" * 20 + b"\nlast\n"), [None, b"last"])
        self.assertEqual(reader.partial, bytearray())


def with_paused_reader(test):
    """Run the test with a reader that stops just after the kernel reports the app's close."""
    test.pause_reader = True
    return test


class PausingWatch:
    """The reader's kqueue. It holds the reader after kqueue reports the app's close, which is
    after the reader has observed the loss and before it can publish it."""

    def __init__(self, events, paused, release):
        self.events, self.paused, self.release = events, paused, release

    def control(self, changes, count, timeout=None):
        ready = self.events.control(changes, count, timeout)
        if any(event.flags & select.KQ_EV_EOF for event in ready):
            self.paused.set()
            self.release.wait(5)
        return ready

    def close(self):
        self.events.close()


def with_stale_readiness(test):
    """Run the test with a reader whose kqueue can report readiness with no data behind it."""
    test.stale_readiness = True
    return test


class StaleWatch:
    """The reader's kqueue. Once armed it reports the connection readable when nothing is there."""

    def __init__(self, events, fd, armed, delivered):
        self.events, self.fd, self.armed, self.delivered = events, fd, armed, delivered

    def control(self, changes, count, timeout=None):
        if self.armed.is_set() and not self.delivered.is_set():
            self.delivered.set()
            return [select.kevent(self.fd, select.KQ_FILTER_READ, 0)]
        return self.events.control(changes, count, timeout)

    def close(self):
        self.events.close()


class ControlTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.loop = asyncio.get_running_loop()
        self.shutdowns = []
        addon = self.addon = bridge.AllAppsBridge()
        addon.session = "control"
        addon.loop = self.loop
        addon.parent = os.getppid()
        addon.closed = threading.Event()
        self.directory = tempfile.TemporaryDirectory()

        def shutdown():
            self.shutdowns.append(self.loop.time())
            addon.closed.set()

        addon.master = SimpleNamespace(shutdown=shutdown, addons=[])
        engine, self.app = socket.socketpair()
        # The app reads continuously on its own thread. These tests read between steps instead.
        engine.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
        self.app.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
        engine.settimeout(0.25)
        self.app.setblocking(False)
        addon.connection = engine
        self.ids = itertools.count(1)
        self.buffer = b""
        self.frames = []
        self.reader_paused, self.reader_release = threading.Event(), threading.Event()
        self.addCleanup(self.reader_release.set)
        if getattr(getattr(self, self._testMethodName), "pause_reader", False):
            addon.watch = PausingWatch(addon.open_watch(), self.reader_paused, self.reader_release)
        self.stale_armed, self.stale_delivered = threading.Event(), threading.Event()
        if getattr(getattr(self, self._testMethodName), "stale_readiness", False):
            addon.watch = StaleWatch(addon.open_watch(), engine.fileno(), self.stale_armed, self.stale_delivered)
        self.thread = threading.Thread(target=addon.watch_parent, daemon=True)
        self.thread.start()

    async def asyncTearDown(self):
        # Setting closed also keeps the reader from exiting the test process.
        self.addon.closed.set()
        self.thread.join(5)
        self.addon.connection.close()
        self.app.close()
        self.directory.cleanup()

    async def receive(self, predicate, timeout=2):
        deadline = self.loop.time() + timeout
        while True:
            for frame in self.frames:
                if predicate(frame):
                    self.frames.remove(frame)
                    return frame
            remaining = deadline - self.loop.time()
            if remaining <= 0:
                self.fail(f"No matching event among {self.frames}")
            try:
                chunk = await asyncio.wait_for(self.loop.sock_recv(self.app, 65536), remaining)
            except asyncio.TimeoutError:
                continue
            self.assertTrue(chunk, "The engine closed the event socket")
            self.buffer += chunk
            *lines, self.buffer = self.buffer.split(b"\n")
            self.frames += [json.loads(line) for line in lines]

    async def write(self, data):
        await self.loop.sock_sendall(self.app, data)

    async def command(self, **fields):
        fields.setdefault("v", 1)
        ident = fields.setdefault("id", f"c{next(self.ids)}")
        await self.write(json.dumps(fields).encode() + b"\n")
        return await self.receive(lambda frame: frame["type"] == "answer" and frame["id"] == ident)

    async def error_for(self, **fields):
        answer = await self.command(**fields)
        self.assertFalse(answer["ok"], answer)
        return answer["error"]

    async def unidentified(self, line):
        await self.write(line)
        answer = await self.receive(lambda frame: frame["type"] == "answer")
        self.assertIsNone(answer["id"])
        self.assertFalse(answer["ok"])
        return answer["error"]

    async def released(self, flow_id):
        return await self.receive(lambda frame: frame["type"] == "released" and frame["flowID"] == flow_id)

    def hold(self, *phases):
        hold(self.addon, *phases)

    async def test_commands_split_across_writes_and_batched_in_one_are_answered_in_order(self):
        first = json.dumps({"v": 1, "id": "first", "type": "ping"}).encode()
        await self.write(first[:9])
        await asyncio.sleep(0.05)
        await self.write(first[9:])
        await asyncio.sleep(0.05)
        self.assertFalse([frame for frame in self.frames if frame["type"] == "answer"])
        second = {"v": 1, "id": "second", "type": "ping"}
        await self.write(b"\n" + json.dumps(second).encode() + b"\n")
        answers = [await self.receive(lambda frame: frame["type"] == "answer") for _ in range(2)]
        self.assertEqual([(answer["id"], answer["ok"]) for answer in answers], [("first", True), ("second", True)])
        self.assertTrue(all(answer["sessionID"] == "control" and answer["v"] == 1 for answer in answers))

    async def test_oversized_and_malformed_commands_are_answered_without_an_id(self):
        self.assertEqual(bridge.COMMAND_LIMIT, bridge.FRAME_LIMIT)
        oversized = json.dumps({"v": 1, "id": "big", "type": "setRules", "rules": [], "pad": "x" * bridge.COMMAND_LIMIT})
        self.assertEqual(await self.unidentified(oversized.encode() + b"\n"), "oversizedCommand")
        # A command at the limit is read in full, so the engine can name it in its answer.
        envelope = json.dumps({"v": 1, "id": "large", "type": "setRules", "rules": [], "pad": ""},
                              separators=(",", ":")).encode()
        large = envelope.replace(b'"pad":""', b'"pad":"' + b"x" * (bridge.COMMAND_LIMIT - len(envelope)) + b'"')
        self.assertEqual(len(large), bridge.COMMAND_LIMIT)
        await self.write(large + b"\n")
        answer = await self.receive(lambda frame: frame["type"] == "answer" and frame["id"] == "large")
        self.assertEqual(answer["error"], "invalidCommand")
        for line in (b"{not json", b"[]", b'"setRules"', b"\xff\xfe{}", b'{"v":1,"type":"setRules","rules":[]}',
                     b'{"v":1,"id":"","type":"setRules","rules":[]}', b'{"v":1,"id":"two words","type":"setRules"}',
                     b'{"v":1,"id":7,"type":"setRules","rules":[]}', b"[" * 60000, b""):
            with self.subTest(line=line[:40]):
                self.assertEqual(await self.unidentified(line + b"\n"), "malformedCommand")
        # The stream stays usable and the session continues.
        self.assertTrue((await self.command(type="ping"))["ok"])
        self.assertEqual(self.shutdowns, [])

    async def test_unknown_versions_commands_and_fields_are_rejected_by_id(self):
        for version in (2, 0, True, 1.0, "1", None):
            with self.subTest(version=version):
                self.assertEqual(await self.error_for(v=version, type="setRules", rules=[]), "unsupportedVersion")
        missing = json.dumps({"id": "unversioned", "type": "setRules", "rules": []}).encode() + b"\n"
        await self.write(missing)
        answer = await self.receive(lambda frame: frame["type"] == "answer" and frame["id"] == "unversioned")
        self.assertEqual(answer["error"], "unsupportedVersion")
        for kind in ("pause", "", ["resume"], None):
            with self.subTest(kind=kind):
                self.assertEqual(await self.error_for(type=kind), "unknownCommand")
        self.assertEqual(await self.error_for(type="setRules", rules=[], session="other"), "invalidCommand")
        self.assertEqual(await self.error_for(type="setRules"), "invalidCommand")
        self.assertEqual(await self.error_for(type="resume", flowID="one"), "invalidCommand")
        self.assertEqual(await self.error_for(type="abort", flowID=["one"], phase="request"), "invalidCommand")
        self.assertEqual(await self.error_for(type="abort", flowID="one", phase="headers"), "invalidCommand")
        # Rules without a policy revision were the retired PID scope's breakpoint table.
        for rules in ([], {}, [{"key": "0" * 64, "phases": ["request"]}]):
            with self.subTest(rules=rules):
                self.assertEqual(await self.error_for(type="setRules", rules=rules), "invalidRules")

    async def test_pause_resume_and_abort_by_flow_and_phase(self):
        self.hold("request", "response")
        flow = Flow("one")
        self.addon.pause(flow, "request")
        paused = await self.receive(lambda frame: frame["type"] == "paused")
        self.assertEqual((paused["flowID"], paused["phase"], paused["sessionID"]), ("one", "request", "control"))
        self.assertAlmostEqual(paused["expires"], time.time() + bridge.PAUSE_TIMEOUT, delta=5)
        self.assertTrue(flow.intercepted)

        for edits in ({"request": {"body": "{}"}}, {"response": {}}):
            with self.subTest(edits=edits):
                self.assertEqual(await self.error_for(type="resume", flowID="one", phase="request", **edits),
                                 "editsUnsupported")
        # A hold with no held message to check them against takes no edits.
        self.assertEqual(await self.error_for(type="resume", flowID="one", phase="request", edits={}), "invalidEdits")
        self.assertTrue(flow.intercepted)
        self.assertEqual(await self.error_for(type="resume", flowID="one", phase="response"), "notPaused")
        self.assertEqual(await self.error_for(type="resume", flowID="two", phase="request"), "notPaused")

        await self.write(json.dumps({"v": 1, "id": "go", "type": "resume", "flowID": "one", "phase": "request"}).encode() + b"\n")
        released = await self.receive(lambda frame: frame["type"] in ("released", "answer"))
        answer = await self.receive(lambda frame: frame["type"] == "answer")
        self.assertEqual((released["type"], released["flowID"], released["phase"], released["reason"]),
                         ("released", "one", "request", "resume"))
        self.assertEqual((answer["id"], answer["ok"]), ("go", True))
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertEqual(await self.error_for(type="resume", flowID="one", phase="request"), "notPaused")

        # The same flow can pause again for its response, and abort kills it.
        self.addon.pause(flow, "response")
        paused = await self.receive(lambda frame: frame["type"] == "paused")
        self.assertEqual(paused["phase"], "response")
        self.assertTrue((await self.command(type="abort", flowID="one", phase="response"))["ok"])
        self.assertEqual((await self.released("one"))["reason"], "abort")
        self.assertEqual(flow.log, ["intercept", "resume", "intercept", "resume", "kill"])
        self.assertEqual(await self.error_for(type="abort", flowID="one", phase="response"), "notPaused")

        # Streamed responses, flows the rule does not select and other phases never pause.
        streamed, other, request_only = Flow("streamed", stream=True), Flow("other"), Flow("request-only")
        other.metadata["held"] = False
        self.addon.pause(streamed, "response")
        self.addon.pause(other, "request")
        self.hold("request")
        self.addon.pause(request_only, "response")
        self.assertEqual([streamed.log, other.log, request_only.log], [[], [], []])
        self.assertEqual(self.addon.paused, {})

    async def test_timeout_resumes_unchanged_and_late_commands_are_rejected(self):
        self.addon.pause_timeout = 0.05
        self.hold("request")
        flow = Flow("slow")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        self.assertEqual((await self.released("slow"))["reason"], "timeout")
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertEqual(await self.error_for(type="resume", flowID="slow", phase="request"), "notPaused")
        self.assertEqual(await self.error_for(type="abort", flowID="slow", phase="request"), "notPaused")
        self.assertEqual(flow.log, ["intercept", "resume"])

    async def test_default_pause_timeout_is_five_minutes(self):
        self.assertEqual(bridge.PAUSE_TIMEOUT, 300)
        self.assertEqual(bridge.AllAppsBridge().pause_timeout, bridge.PAUSE_TIMEOUT)

    async def test_breakpoint_release_keeps_the_original_decision(self):
        self.hold("request", "response")
        self.addon.close_writer_after_kill = lambda _client: None
        rule = bridge.SavedRule("0DEFF370-5525-4FB7-BE29-9F4298DE7678", None, True,
                                bridge.RuleMatch(b"POST", url=b"http://parcel.test/orders"),
                                phases=frozenset(("request", "response")))
        for i, (reason, abort, outcome) in enumerate((
                ("resume", False, "continued"), ("abort", True, "aborted"), ("timeout", False, "timedOut"),
                ("revoked", True, "revoked"), ("closed", False, "clientClosed"), ("clientClosed", False, "clientClosed"),
                ("stop", False, "stopped"), ("stop", True, "stoppedAborted"))):
            with self.subTest(reason=reason, abort=abort):
                phase = "response" if i % 2 else "request"
                flow = Flow(f"hold-{i}")
                flow.request = SimpleNamespace(is_http2=False)
                bridge.flow_state(flow).breakpoint = (rule, None)
                self.assertTrue(self.addon.pause(flow, phase))
                held = await self.receive(lambda frame: frame["type"] == "paused" and frame["flowID"] == flow.id)
                decision = dict(id=rule.id, scope="anyApp", match="exactURL", action="breakpoint",
                                phase=phase, outcome="held")
                self.assertEqual(held["ruleDecision"], decision)
                bridge.flow_state(flow).breakpoint = (bridge.replace(rule, id="fixture-new-rule"), None)
                self.addon.release(flow.id, reason, abort=abort)
                self.assertEqual((await self.released(flow.id))["ruleDecision"], dict(decision, outcome=outcome))

        hidden = Flow("hidden")
        with_state(bridge, hidden, breakpoint=(rule, None), hidden=True)
        self.assertIsNone(self.addon.pause(hidden, "request"))
        self.assertNotIn(hidden.id, self.addon.paused)

    async def test_hold_frame_cutoff_counts_the_rule_decision(self):
        self.hold("request")
        del self.addon.hold_snapshot
        flow = Flow("cutoff")
        flow.request = SimpleNamespace()
        rule = bridge.SavedRule("0DEFF370-5525-4FB7-BE29-9F4298DE7678", None, True,
                                bridge.RuleMatch(b"POST", url=b"http://parcel.test/orders"))
        bridge.flow_state(flow).breakpoint = (rule, None)
        snapshot = dict(method="POST", url="http://parcel.test/orders", headers=[], body="x" * 256)
        expires = 1000.0 + self.addon.pause_timeout
        old_frame = self.addon.envelope("paused", flowID=flow.id, phase="request", expires=expires, hold=snapshot)
        limit = len(bridge.encode_frame(old_frame))
        with (patch_engine(bridge, "breakpoint_snapshot", return_value=snapshot),
              patch_engine(bridge, "FRAME_LIMIT", limit), patch.object(time, "time", return_value=1000.0)):
            self.assertTrue(self.addon.pause(flow, "request"))
        held = await self.receive(lambda frame: frame["type"] == "paused")
        self.assertEqual(held["ruleDecision"]["id"], rule.id)
        self.assertEqual(held["ruleDecision"]["outcome"], "held")
        self.assertEqual(held["hold"]["url"], "http://parcel.test/orders")
        self.assertNotIn("body", held["hold"])
        self.assertIn("bodyProblem", held["hold"])
        self.assertLessEqual(len(bridge.encode_frame(held)), limit)
        self.addon.release(flow.id, "resume")

    async def test_removing_or_disabling_rules_leaves_paused_flows_paused(self):
        self.hold("request", "response")
        held, other = Flow("held"), Flow("other")
        self.addon.pause(held, "request")
        await self.receive(lambda frame: frame["type"] == "paused" and frame["flowID"] == "held")
        # Disable the rule's request phase, then remove every rule.
        self.hold("response")
        self.hold()
        self.addon.drop_rules()
        await asyncio.sleep(0.05)
        self.assertEqual((held.log, list(self.addon.paused)), (["intercept"], ["held"]))
        self.assertFalse([frame for frame in self.frames if frame["type"] == "released"])
        # New flows no longer pause, and the held one still answers to resume.
        self.addon.pause(other, "request")
        self.assertEqual(other.log, [])
        self.assertTrue((await self.command(type="resume", flowID="held", phase="request"))["ok"])
        self.assertEqual((await self.released("held"))["reason"], "resume")
        self.assertEqual(held.log, ["intercept", "resume"])

    async def test_resumed_flow_does_not_time_out_later(self):
        self.addon.pause_timeout = 0.1
        self.hold("request", "response")
        flow = Flow("quick")
        self.addon.pause(flow, "request")
        self.assertTrue((await self.command(type="resume", flowID="quick", phase="request"))["ok"])
        self.addon.pause_timeout = 30
        self.addon.pause(flow, "response")
        await asyncio.sleep(0.25)
        self.assertTrue(flow.intercepted)
        self.assertEqual(self.addon.paused["quick"].phase, "response")

    async def test_close_during_pause_resumes_every_flow_then_stops(self):
        self.hold("request", "response")
        waiting, responding = Flow("waiting"), Flow("responding", client="b")
        self.addon.pause(waiting, "request")
        self.addon.pause(responding, "response")
        await self.receive(lambda frame: frame["type"] == "paused" and frame["flowID"] == "responding")
        self.app.close()
        for _ in range(100):
            if not self.addon.paused:
                break
            await asyncio.sleep(0.02)
        self.assertEqual([waiting.log, responding.log], [["intercept", "resume"]] * 2)
        self.assertTrue(self.addon.disconnected)
        self.assertEqual(self.addon.saved_rules, ())
        # Both clients may still be receiving their responses, including the resumed response.
        self.assertEqual(self.addon.closing_clients, {"a", "b"})
        late = Flow("late")
        self.addon.pause(late, "request")
        self.addon.handle_command(b'{"v":1,"id":"x","type":"ping"}')
        self.assertEqual((late.log, self.addon.paused), ([], {}))
        self.addon.client_disconnected(SimpleNamespace(id="a"))
        self.addon.client_disconnected(SimpleNamespace(id="unrelated"))
        await asyncio.sleep(0.3)
        self.assertEqual(self.shutdowns, [])
        started = self.loop.time()
        self.addon.client_disconnected(SimpleNamespace(id="b"))
        await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 2), 3)
        self.assertLess(self.shutdowns[0] - started, 0.1)
        self.thread.join(2)
        self.assertFalse(self.thread.is_alive())

    async def test_overload_is_bounded_and_close_releases_pauses_ahead_of_the_backlog(self):
        self.hold("request")
        flow = Flow("held")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        handled, depths = [], []
        original = self.addon.handle_command

        def slow(line):
            # Stand in for a busy event loop: each command takes 5 ms.
            depths.append((len(self.addon.pending), self.addon.pending_bytes))
            handled.append(line)
            time.sleep(0.005)
            original(line)

        self.addon.handle_command = slow
        command = json.dumps({"v": 1, "id": "flood", "type": "resume", "flowID": "nobody", "phase": "request"}).encode() + b"\n"
        large = json.dumps({"v": 1, "id": "large", "type": "setRules", "rules": [], "pad": "x" * 300_000}).encode() + b"\n"
        flood = command * 3000 + large * 4 + command * 3000

        def writer():
            view = memoryview(flood)
            while view:
                try:
                    view = view[self.app.send(view):]
                except BlockingIOError:
                    time.sleep(0.001)
                except OSError:
                    return

        sender = threading.Thread(target=writer, daemon=True)
        sender.start()
        await asyncio.sleep(0.5)
        # The reader stopped at its bounds, and the loop handled commands in batches with other work between.
        self.assertTrue(handled)
        self.assertTrue(all(count <= bridge.PENDING_COMMANDS and size <= bridge.PENDING_BYTES for count, size in depths))
        self.assertGreater(max(count for count, _ in depths), bridge.COMMAND_BATCH)
        ticks = []
        self.loop.call_soon(lambda: ticks.append(len(handled)))
        await asyncio.sleep(0.1)
        # The callback ran between batches, while the backlog was still being handled.
        self.assertTrue(ticks)
        self.assertLess(ticks[0], len(handled))
        self.assertTrue(flow.intercepted)

        # Closing with thousands of commands still queued releases the pause at once.
        before = len(handled)
        self.app.shutdown(socket.SHUT_RDWR)
        for _ in range(100):
            if not flow.intercepted:
                break
            await asyncio.sleep(0.01)
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertLess(len(handled) - before, 3 * bridge.COMMAND_BATCH)
        self.assertEqual((len(self.addon.pending), self.addon.pending_bytes), (0, 0))
        await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 3), 4)
        sender.join(2)

    async def test_abort_still_queued_when_the_app_closes_never_runs(self):
        self.hold("request")
        flow = Flow("held")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        abort = {"v": 1, "id": "late", "type": "abort", "flowID": "held", "phase": "request"}
        # Hold the event loop, as a busy proxy would, while the reader frames the abort and then
        # sees the app close. Its drain is then queued on the loop ahead of the disconnect.
        self.app.send(json.dumps(abort).encode() + b"\n")
        poll_until(lambda: self.addon.pending, 2, 0.005)
        self.assertEqual(len(self.addon.pending), 1)
        self.app.shutdown(socket.SHUT_RDWR)
        time.sleep(0.5)
        await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 3), 4)
        # The flow fails open: resumed unchanged, never killed.
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertIsNone(flow.error)

    async def lose_app_between_two_commands_of_one_batch(self, lose):
        self.hold("request")
        flow = Flow("held")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        original, started = self.addon.handle_command, []

        def handle(line):
            started.append(json.loads(line)["id"])
            original(line)
            if len(started) == 1:
                # The first command has run. The app goes now, while the abort waits in this
                # batch, and the reader stops after seeing that and before publishing it.
                lose()
                self.assertTrue(self.reader_paused.wait(3), "The reader never observed the loss")
                threading.Timer(0.3, self.reader_release.set).start()

        self.addon.handle_command = handle
        ping = {"v": 1, "id": "ping", "type": "ping"}
        abort = {"v": 1, "id": "abort", "type": "abort", "flowID": "held", "phase": "request"}
        # Hold the loop until both commands are queued, so a single drain takes both.
        self.app.send(json.dumps(ping).encode() + b"\n" + json.dumps(abort).encode() + b"\n")
        poll_until(lambda: len(self.addon.pending) >= 2, 2, 0.005)
        self.assertEqual(len(self.addon.pending), 2)
        await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 5), 6)
        self.assertEqual(started, ["ping", "abort"])
        # The abort had not started when the app went, so the flow fails open.
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertIsNone(flow.error)

    @with_paused_reader
    async def test_abort_in_the_batch_never_starts_after_end_of_file(self):
        await self.lose_app_between_two_commands_of_one_batch(lambda: self.app.shutdown(socket.SHUT_RDWR))

    async def test_abort_in_the_batch_never_starts_after_the_parent_exits(self):
        parent, lost = os.getppid(), threading.Event()

        def getppid():
            if not lost.is_set():
                return parent
            if threading.current_thread() is self.thread and not self.reader_release.is_set():
                # The reader has the new parent and stops before it can publish the loss.
                self.reader_paused.set()
                self.reader_release.wait(5)
            return -1

        changed = patch.object(bridge.os, "getppid", side_effect=getppid)
        changed.start()
        self.addCleanup(changed.stop)
        await self.lose_app_between_two_commands_of_one_batch(lost.set)

    @with_stale_readiness
    async def test_stale_readiness_neither_delays_commands_nor_ends_the_capture(self):
        self.hold("request")
        flow = Flow("held")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        # The reader is told the connection is readable when no command is waiting.
        self.stale_armed.set()
        self.assertTrue(await self.loop.run_in_executor(None, self.stale_delivered.wait, 2))
        started = time.monotonic()
        self.addon.handle_command(json.dumps({"v": 1, "id": "prompt", "type": "ping"}).encode())
        admitted = time.monotonic() - started
        self.assertLess(admitted, 0.1, "The command waited behind the reader's read")
        answer = await self.receive(lambda frame: frame["type"] == "answer" and frame["id"] == "prompt")
        self.assertTrue(answer["ok"], answer)
        # The capture stays live: nothing was released, and later commands still work.
        await asyncio.sleep(0.4)
        self.assertFalse(self.addon.disconnected or self.addon.app_gone.is_set())
        self.assertEqual((flow.log, self.shutdowns), (["intercept"], []))
        self.assertTrue((await self.command(type="resume", flowID="held", phase="request"))["ok"])
        self.assertEqual(flow.log, ["intercept", "resume"])

    async def test_localhost_tls_revocation_keeps_plaintext_hold_on_same_port(self):
        addon = self.addon
        app, port = "bundle:parcel.fixture", 8787
        policy = dict(revision=1, development=True, localhostHTTPS=True, localhostPorts={app: port},
                      httpsApps=[], httpsDomains=[], paused=False, system=False,
                      apps=[dict(app=app, binding="PARCEL1234", roots=["/Applications/Parcel.app"],
                                 developmentCode=dict(path="/Applications/Parcel.app/Contents/MacOS/Parcel",
                                                      cdHash="a" * 40))])
        addon.policy = bridge.Policy.parse(policy)
        addon.acknowledged_routing = addon.policy.routing_part()
        addon.scoped_localhost = True
        addon.development_app = lambda _client: app
        addon.rule_eligible = lambda _flow: True
        addon.hold_snapshot = lambda *_: None
        rules = [dict(id=scheme, app=app, enabled=True, localhostPort=port, action={"break": ["request"]},
                      match=dict(kind="exact", method="POST", url=f"{scheme}://localhost:{port}/orders"))
                 for scheme in ("http", "https")]
        self.assertTrue((await self.command(type="setRules", policyRevision=1, rules=rules))["ok"])
        plaintext, tls = Flow("http", client="plain"), Flow("https", client="tls")
        for flow, rule in zip((plaintext, tls), addon.saved_rules):
            flow.request = SimpleNamespace(scheme=flow.id, is_http2=False)
            bridge.flow_state(flow).breakpoint = (rule, addon.policy.apps[app])
            self.assertTrue(addon.pause(flow, "request"))

        with patch.object(addon, "close_writer_after_kill") as close:
            answer = await self.command(type="setPolicy", **dict(policy, revision=2, localhostHTTPS=False))
            self.assertTrue(answer["ok"], answer)
            close.assert_called_once_with(tls.client_conn)
        self.assertEqual((await self.released(tls.id))["reason"], "revoked")
        self.assertEqual(tls.log, ["intercept", "resume", "kill"])
        self.assertEqual(await self.error_for(type="resume", flowID=tls.id, phase="request"), "notPaused")
        self.assertEqual(plaintext.log, ["intercept"])
        self.assertTrue((await self.command(type="resume", flowID=plaintext.id, phase="request"))["ok"])
        self.assertEqual(plaintext.log, ["intercept", "resume"])

    async def test_abort_answered_before_the_app_closes_stays_aborted(self):
        self.hold("request")
        flow = Flow("held")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        self.assertTrue((await self.command(type="abort", flowID="held", phase="request"))["ok"])
        self.app.shutdown(socket.SHUT_RDWR)
        await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 3), 4)
        self.assertEqual(flow.log, ["intercept", "resume", "kill"])
        self.assertEqual(flow.error, "Connection killed.")

    async def test_close_grace_bounds_a_resumed_request_that_never_finishes(self):
        self.hold("request")
        flow = Flow("stuck")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        with patch_engine(bridge, "CLOSE_GRACE", 0.2):
            started = self.loop.time()
            self.app.close()
            await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 2), 3)
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertGreaterEqual(self.shutdowns[0] - started, 0.15)

    async def test_close_without_pauses_stops_at_once(self):
        self.app.close()
        await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 2), 3)
        self.assertEqual(len(self.shutdowns), 1)

    async def test_parent_exit_during_pause_resumes_unchanged(self):
        self.hold("response")
        flow = Flow("orphan")
        self.addon.pause(flow, "response")
        await self.receive(lambda frame: frame["type"] == "paused")
        self.addon.parent = -1
        await asyncio.wait_for(self.loop.run_in_executor(None, self.addon.closed.wait, 2), 3)
        self.assertEqual(flow.log, ["intercept", "resume"])

    async def test_client_disconnect_releases_only_that_clients_flows(self):
        self.hold("request")
        mine, theirs = Flow("mine", client="a"), Flow("theirs", client="b")
        self.addon.pause(mine, "request")
        self.addon.pause(theirs, "request")
        self.addon.client_disconnected(SimpleNamespace(id="a"))
        self.assertEqual((await self.released("mine"))["reason"], "clientClosed")
        self.assertEqual((mine.log, theirs.log), (["intercept", "resume"], ["intercept"]))
        self.assertEqual(list(self.addon.paused), ["theirs"])
        self.assertEqual(await self.error_for(type="resume", flowID="mine", phase="request"), "notPaused")

    async def test_pause_limit_passes_further_flows_through(self):
        self.hold("request")
        flows = [Flow(f"f{index}") for index in range(bridge.PAUSE_LIMIT + 1)]
        for flow in flows:
            self.addon.pause(flow, "request")
        diagnostic = await self.receive(lambda frame: frame["type"] == "diagnostic")
        self.assertEqual(diagnostic["category"], "pauseLimit")
        self.assertEqual(len(self.addon.paused), bridge.PAUSE_LIMIT)
        self.assertEqual(flows[-1].log, [])

    async def test_stop_releases_paused_flows(self):
        self.hold("request")
        flow = Flow("held")
        self.addon.pause(flow, "request")
        await self.receive(lambda frame: frame["type"] == "paused")
        self.addon.rules_path = self.directory.name + "/rules"
        self.addon.rules_socket = socket.socket(socket.AF_UNIX)
        self.addon.done()
        self.assertEqual((await self.released("held"))["reason"], "stop")
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertEqual((self.addon.paused, self.addon.saved_rules), ({}, ()))

    async def frames_through_answer(self, ident, timeout=3):
        """Every frame up to and including the answer to `ident`, in arrival order."""
        seen, deadline = list(self.frames), self.loop.time() + timeout
        self.frames = []
        while not any(frame["type"] == "answer" and frame["id"] == ident for frame in seen):
            remaining = deadline - self.loop.time()
            if remaining <= 0:
                self.fail(f"No answer to {ident} among {seen}")
            try:
                chunk = await asyncio.wait_for(self.loop.sock_recv(self.app, 65536), remaining)
            except asyncio.TimeoutError:
                continue
            self.assertTrue(chunk, "The engine closed the event socket")
            self.buffer += chunk
            *lines, self.buffer = self.buffer.split(b"\n")
            seen += [json.loads(line) for line in lines]
        index = next(i for i, frame in enumerate(seen) if frame["type"] == "answer" and frame["id"] == ident)
        self.frames = seen[index + 1:]
        return seen[:index + 1]

    async def test_flush_sends_every_record_the_writer_posts_before_its_answer(self):
        spool = self.addon.spool = WriterSpool()
        records = [{"flowID": f"{index:08x}-0000-4000-8000-000000000000", "side": "response", "bytes": 1,
                    "diskBytes": 53, "complete": True} for index in range(bridge.STORED_BATCH + 6)]
        with patch_engine(bridge, "STORED_INTERVAL", 30):
            # An earlier record is held to coalesce, far longer than a flush may take.
            spool.post(records[0])
            self.addon.schedule_stored()
            await self.write(b'{"v":1,"id":"flush","type":"flush"}\n')
            # The writer has not reached the flush yet: nothing is answered, and other commands still are.
            self.assertTrue((await self.command(type="ping"))["ok"])
            self.assertEqual(self.frames, [])
            self.assertEqual(len(spool.barriers), 1)
            # The writer finishes the bodies closed before the flush, then reaches it.
            started = self.loop.time()
            for record in records[1:]:
                spool.post(record)
            threading.Thread(target=spool.reach).start()
            frames = await self.frames_through_answer("flush")
        self.assertLess(self.loop.time() - started, 1)
        self.assertEqual([frame["type"] for frame in frames], ["stored", "stored", "answer"])
        self.assertEqual([record for frame in frames[:2] for record in frame["bodies"]], records)
        self.assertTrue(frames[-1]["ok"], frames[-1])
        self.assertIsNone(self.addon.stored_timer, "The held send is cancelled, not repeated")

    async def test_flush_answers_at_once_without_a_spool_or_after_it_stopped(self):
        self.assertTrue((await self.command(type="flush"))["ok"])
        spool = self.addon.spool = WriterSpool()
        spool.stopped = True
        spool.post({"flowID": "00000000-0000-4000-8000-000000000000", "side": "request", "bytes": 1,
                    "diskBytes": 53, "complete": True})
        frames = []
        await self.write(b'{"v":1,"id":"stopped","type":"flush"}\n')
        frames = await self.frames_through_answer("stopped")
        # A record already posted still goes, ahead of the answer.
        self.assertEqual([frame["type"] for frame in frames], ["stored", "answer"])
        self.assertTrue(frames[-1]["ok"])

    async def test_flush_answers_at_its_limit_when_the_writer_never_reaches_it(self):
        spool = self.addon.spool = WriterSpool()
        record = {"flowID": "00000000-0000-4000-8000-000000000000", "side": "response", "bytes": 1,
                  "diskBytes": 53, "complete": True}
        spool.post(record)
        with patch_engine(bridge, "FLUSH_LIMIT", 0.3):
            started = self.loop.time()
            await self.write(b'{"v":1,"id":"slow","type":"flush"}\n')
            frames = await self.frames_through_answer("slow")
        self.assertGreaterEqual(self.loop.time() - started, 0.25)
        self.assertEqual([frame["type"] for frame in frames], ["stored", "answer"])
        self.assertEqual(frames[0]["bodies"], [record])
        self.assertEqual((frames[-1]["ok"], frames[-1]["error"]), (False, "flushTimedOut"))
        # The writer reaching it later sends nothing more.
        spool.reach()
        await asyncio.sleep(0.05)
        self.assertEqual(self.unread_frames(), [])

    async def test_flush_takes_no_arguments(self):
        self.assertEqual(await self.error_for(type="flush", flowID="x"), "invalidCommand")

    async def test_flush_waits_for_a_response_that_ended_before_its_hook_ran(self):
        spool = self.addon.spool = WriterSpool()
        ended, streaming, stale = ResponseFlow("ended"), ResponseFlow("streaming", ended=False), ResponseFlow("stale")
        # A flow that ended some other way without its hook holds nothing.
        stale.live = False
        self.addon.responding.update({flow.id: flow for flow in (ended, streaming, stale)})
        await self.write(b'{"v":1,"id":"hook","type":"flush"}\n')
        await asyncio.sleep(0.1)
        self.assertEqual(spool.barriers, [], "The barrier waits for the pending response hook")
        self.assertEqual(self.unread_frames(), [])
        # The response hook runs: it sends its event and closes the body, whose record the writer posts.
        self.addon.responding.pop("ended")
        record = {"flowID": "00000000-0000-4000-8000-000000000000", "side": "response", "bytes": 1,
                  "diskBytes": 53, "complete": True}
        spool.post(record)
        for _ in range(100):
            if spool.barriers:
                break
            await asyncio.sleep(0.01)
        self.assertEqual(len(spool.barriers), 1, "A response still streaming does not hold the flush")
        threading.Thread(target=spool.reach).start()
        frames = await self.frames_through_answer("hook")
        self.assertEqual([frame["type"] for frame in frames], ["stored", "answer"])
        self.assertTrue(frames[-1]["ok"])

    async def test_flush_limit_covers_a_response_hook_that_never_runs(self):
        spool = self.addon.spool = WriterSpool()
        ended = ResponseFlow("ended")
        self.addon.responding["ended"] = ended
        with patch_engine(bridge, "FLUSH_LIMIT", 0.3):
            await self.write(b'{"v":1,"id":"never","type":"flush"}\n')
            frames = await self.frames_through_answer("never")
        self.assertEqual((frames[-1]["ok"], frames[-1]["error"]), (False, "flushTimedOut"))
        self.assertEqual(spool.barriers, [])

    async def test_a_closing_client_leaves_a_body_whose_response_ended_to_its_hook(self):
        module.ctx.master = SimpleNamespace(addons={})
        spool = self.addon.spool = WriterSpool()
        ended, killed = ResponseFlow("ended", client="gone"), ResponseFlow("killed", client="gone")
        open_ = ResponseFlow("open", ended=False, client="gone")
        other = ResponseFlow("other", client="other")
        # Its response hook has run; only an upload keeps it followed.
        uploading = ResponseFlow("uploading", client="gone")
        self.addon.followed = {flow.id: flow for flow in (ended, killed, open_, other, uploading)}
        self.addon.responding.update({flow.id: flow for flow in (ended, killed, open_, other)})
        # The upload of "ended" is still open; that of "killed" has already been closed complete.
        spool.open = {("ended", "request")}
        self.addon.client_disconnected(SimpleNamespace(id="gone"))
        self.assertEqual(sorted(spool.interrupted), ["open", "uploading"])
        # The cut-short upload is closed now, the completed response is left to its hook, and a closed
        # upload gets no second record.
        self.assertEqual(spool.finished, [(("ended", "request"), "interrupted")])
        self.assertEqual(sorted(self.addon.followed), ["ended", "killed", "other"])

        # If the response hook never runs, the existing paths still close the body:
        # a killed flow gets the error hook, which interrupts what is open ...
        killed.error = SimpleNamespace(timestamp=2, msg="Connection killed.")
        self.addon.error(killed)
        self.assertEqual(spool.interrupted[-1], "killed")
        self.assertNotIn("killed", self.addon.responding)
        # ... a flow that ends any other way is interrupted by the follow poll once it is no longer live ...
        ended.live = False
        self.addon.watch_followed()
        self.addCleanup(lambda: self.addon.follow_timer and self.addon.follow_timer.cancel())
        self.assertEqual(spool.interrupted[-1], "ended")
        self.assertEqual(sorted(self.addon.followed), ["other"])
        # ... (the next flush forgets the flow itself, test_a_flush_forgets_a_flow_that_ended_without_its_hooks)
        # ... and when the engine stops, the spool keeps nothing more; the app deletes every file that
        # no stored record describes once the engine has exited (FlowStore.settleBodies).
        self.addon.disconnect()
        self.assertTrue(spool.halted)

    async def test_a_flush_forgets_a_flow_that_ended_without_its_hooks(self):
        spool = self.addon.spool = WriterSpool()
        gone = ResponseFlow("gone")
        gone.live = False
        self.addon.responding["gone"] = gone
        await self.write(b'{"v":1,"id":"prune","type":"flush"}\n')
        for _ in range(100):
            if spool.barriers:
                break
            await asyncio.sleep(0.01)
        self.assertEqual(len(spool.barriers), 1, "A flow that ended without its hooks holds nothing")
        self.assertNotIn("gone", self.addon.responding)
        threading.Thread(target=spool.reach).start()
        self.assertTrue((await self.frames_through_answer("prune"))[-1]["ok"])

    def unread_frames(self):
        try:
            chunk = self.app.recv(65536)
        except BlockingIOError:
            return []
        return [json.loads(line) for line in (self.buffer + chunk).split(b"\n") if line]


class ResponseFlow:
    """A flow whose response has started: ended at the upstream end of message (timestamp_end), or not."""

    def __init__(self, flow_id, ended=True, client="a"):
        self.id = flow_id
        self.live = True
        self.client_conn = SimpleNamespace(id=client)
        self.response = SimpleNamespace(timestamp_end=2.0 if ended else None)
        self.request = SimpleNamespace(first_line_format="relative", host_header="localhost", scheme="http",
                                       path="/", data=SimpleNamespace(method=b"GET"), timestamp_start=1)


class WriterSpool:
    """The spool as a flush sees it: records the writer posts, and barriers it reaches when the test says.
    It also notes the bodies the bridge interrupts and whether it was halted."""

    def __init__(self):
        self.records = collections.deque()
        self.barriers = []
        self.stopped = False
        self.interrupted = []
        self.halted = False
        # Bodies being written, by (flow ID, side), and the ones closed with a reason.
        self.open = set()
        self.finished = []

    def interrupt(self, flow_id):
        self.interrupted.append(flow_id)

    def following(self, key):
        return key in self.open

    def finish(self, key, reason=None):
        if key in self.open:
            self.open.discard(key)
            self.finished.append((key, reason))

    def halt(self):
        self.halted = self.stopped = True

    def barrier(self, callback):
        if self.stopped:
            return False
        self.barriers.append(callback)
        return True

    def reach(self):
        # On a writer thread, as the real spool calls it.
        for callback in self.barriers:
            callback()

    def post(self, record):
        self.records.append(record)

    def take(self, limit):
        return [self.records.popleft() for _ in range(min(limit, len(self.records)))]

    def has_records(self):
        return bool(self.records)


if __name__ == "__main__":
    unittest.main()

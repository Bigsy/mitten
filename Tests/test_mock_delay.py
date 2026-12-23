"""Delayed Map Local replies: their holds, timers, release and revocation."""
import asyncio
from hashlib import sha256
from pathlib import Path
import sys
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch


if __package__:
    from .bridge_test_support import record_sends, with_state
    from .control_test_support import bridge, module, Flow
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import record_sends, with_state
        from control_test_support import bridge, module, Flow


class FakeClock:
    def __init__(self):
        self.now = 0
        self.pending = []

    def call_later(self, delay, callback, *args):
        item = SimpleNamespace(at=self.now + delay, callback=callback, args=args, cancelled=False)
        item.cancel = lambda: setattr(item, "cancelled", True)
        self.pending.append(item)
        return item

    def advance(self, deadline):
        while due := min((item for item in self.pending if item.at <= deadline),
                         key=lambda item: item.at, default=None):
            self.pending.remove(due)
            self.now = due.at
            if not due.cancelled:
                due.callback(*due.args)
        self.now = deadline

    def active(self):
        return [item for item in self.pending if not item.cancelled]


class MockDelayTests(unittest.IsolatedAsyncioTestCase):
    app = "bundle:parcel.fixture"
    port = 8787
    url = "http://localhost:8787/orders"
    ident = "0DEFF370-5525-4FB7-BE29-9F4298DE7678"

    def setUp(self):
        def made(status, body, headers):
            self.replies.append((status, body))
            return SimpleNamespace(status=status, body=body, headers=dict(headers))

        response = patch.object(module.http, "Response", SimpleNamespace(make=made), create=True)
        response.start()
        self.addCleanup(response.stop)
        self.reset_bridge()

    def reset_bridge(self):
        self.clock = FakeClock()
        self.addon = bridge.AllAppsBridge()
        self.addon.loop = self.clock
        self.addon.policy = bridge.Policy.parse(self.policy())
        self.addon.development_app = lambda _client: self.app
        self.addon.stream_reset = lambda flow: flow.reset
        self.addon.close_writer_after_kill = lambda _client: None
        self.addon.redirector = lambda: None
        self.addon.master = SimpleNamespace(shutdown=lambda: None)
        self.events = record_sends(self.addon)
        self.replies = []

    def policy(self, revision=1, revoked=False, code="a", https=True):
        root = "/Applications/Parcel.app"
        return dict(revision=revision, development=True, localhostHTTPS=https,
                    localhostPorts={} if revoked else {self.app: self.port},
                    httpsApps=[], httpsDomains=[], paused=False, system=False,
                    apps=[dict(app=self.app, binding="PARCEL1234", roots=[root],
                               developmentCode=dict(path=root + "/Contents/MacOS/Parcel", cdHash=code * 40))])

    def rule(self, delay=2000, *, file=False, port=True):
        mock = dict(status=569, headers=[["X-Test", "synthetic"]], body="saved")
        if file:
            del mock["body"]
            mock["bodyFile"] = dict(name="00000000-0000-4000-8000-000000000010", bytes=5,
                                    sha256=sha256(b"saved").hexdigest(), mode="editable")
        if delay is not None:
            mock["delayMs"] = delay
        fields = dict(id=self.ident, app=self.app, enabled=True, action=dict(mock=mock),
                      match=dict(kind="exact", method="POST", url=self.url))
        if port:
            fields["localhostPort"] = self.port
        return bridge.SavedRule.parse(fields, self.addon.policy, allow_files=file)

    def flow(self, ident="request", scheme="http", h2=False):
        flow = Flow(ident)
        flow.client_conn.connected, flow.reset = True, False
        flow.client_conn.tls = scheme == "https"
        if scheme == "https":
            self.addon.intercepted[flow.client_conn.id] = ("localhost", self.app, (self.addon.policy.apps[self.app], self.port))
        flow.request = SimpleNamespace(scheme=scheme, is_http2=h2, data=SimpleNamespace(method=b"POST"))
        flow.response = None
        return flow

    def admit(self, flow=None, rule=None):
        rule = rule or self.rule()
        if flow is None:
            flow = self.flow()
            self.addon.install_rules(1, (rule,))
        self.addon.apply_development_rule(flow, (self.app, self.port, self.addon.policy.apps[self.app], rule))
        return flow

    def assert_settled(self):
        self.assertEqual(self.addon.mock_delays, {})
        self.assertEqual(self.addon.paused, {})
        self.assertIsNone(self.addon.reset_timer)
        self.assertEqual(self.clock.active(), [])

    def test_valid_boundaries_and_scope(self):
        for value in (None, 0, 100, 5000):
            with self.subTest(value=value):
                self.assertEqual(self.rule(value).mock.delay_ms, value or 0)
        for value in (-1, 1, 99, 5001, 100.0, True, "100", [], {}):
            with self.subTest(value=value), self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
                self.rule(value)
        self.assertEqual(self.rule(port=False).mock.delay_ms, 2000)
        with self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
            bridge.RuleMock.parse(dict(status=200, headers=[], body="", delayMs=None), b"GET")
        self.assertEqual(self.rule(None).pending_action(), self.rule(0).pending_action())
        self.assertNotEqual(self.rule(100).pending_action(), self.rule(5000).pending_action())

    def test_absent_and_zero_replies_are_immediate(self):
        for value in (None, 0):
            flow = self.admit(rule=self.rule(value))
            self.assertEqual(flow.response.body, b"saved")
            self.assertEqual(flow.log, [])
            self.assert_settled()

    def test_scoped_tls_delay_requires_the_original_localhost_inspection_basis(self):
        for evidence in ("absent", "wrongScope", "wrongPort", "approved"):
            with self.subTest(evidence=evidence):
                self.reset_bridge()
                flow = self.flow(scheme="https")
                self.addon.clients[flow.client_conn.id] = bridge.ClientState(localhost_port=self.port)
                grant = self.addon.policy.apps[self.app]
                basis = self.addon.consent(flow.client_conn, "localhost")
                self.assertEqual(basis, ("localhost", self.app, (grant, self.port)))
                if evidence == "absent":
                    self.addon.intercepted.clear()
                else:
                    self.addon.intercepted[flow.client_conn.id] = {
                        "wrongScope": ("app", self.app, grant),
                        "wrongPort": ("localhost", self.app, (grant, self.port + 1)),
                        "approved": basis,
                    }[evidence]
                rule = self.rule()
                self.addon.install_rules(1, (rule,))
                self.admit(flow, rule)
                self.clock.advance(2)
                if evidence == "approved":
                    self.assertEqual(flow.response.body, b"saved")
                    self.assertEqual(flow.log, ["intercept", "resume"])
                else:
                    self.assertIsNone(flow.response)
                    self.assertEqual(flow.log, ["kill"])
                    self.assertEqual(self.addon.rule_decision_fields(flow), {})
                self.assert_settled()

    def test_expiry_installs_once_with_fresh_timestamp_after_unchanged_republication(self):
        original = self.rule(file=True)
        new_file = bridge.replace(original.mock.file, name="00000000-0000-4000-8000-000000000011")
        replacement = bridge.replace(original, mock=bridge.replace(original.mock, body=b"saved", file=new_file))

        def apply_file(flow, mock):
            self.assertIs(mock, replacement.mock)
            flow.response = module.http.Response.make(mock.status, mock.body, mock.headers)
            return True

        self.addon.apply_file_mock = apply_file
        flow = self.admit(rule=original)
        self.addon.install_rules(1, (replacement,))
        self.clock.advance(1.999)
        self.assertIsNone(flow.response)
        self.assertEqual(self.replies, [])
        self.assertEqual(self.addon.rule_decision_fields(flow), {})
        with patch.object(bridge.time, "time", return_value=1005):
            self.clock.advance(2)
        self.addon.finish_mock_delay(flow.id, True)
        self.assertEqual(self.replies, [(569, b"saved")])
        self.assertEqual(flow.response.timestamp_start, 1005)
        self.assertEqual(flow.log, ["intercept", "resume"])
        self.assertEqual(self.addon.rule_decision_fields(flow), {
            "ruleDecision": dict(id=self.ident, scope="development", match="exactURL", action="mock",
                                 phase="request", outcome="prepared")})
        self.assert_settled()

    def test_replacement_removal_and_disable_cancel(self):
        original = self.rule()
        for rules in ((self.rule(100),), (), (bridge.replace(original, enabled=False),)):
            with self.subTest(rules=rules):
                flow = self.admit(rule=original)
                self.addon.install_rules(1, rules)
                self.addon.finish_mock_delay(flow.id, True)
                self.assertIsNone(flow.response)
                self.assertEqual(self.addon.rule_decision_fields(flow), {})
                self.assertEqual(flow.log, ["intercept", "resume", "kill"])
                self.assert_settled()

    def test_control_loss_between_validation_and_release_gate_cancels_reply(self):
        flow = self.admit()
        held_gate = self.addon.gate

        class Gate:
            def __enter__(gate):
                # Model the socket reader acquiring the gate and latching loss
                # after identity validation but before release acquires it.
                with held_gate:
                    self.addon.app_gone.set()
                held_gate.acquire()

            def __exit__(gate, *_):
                held_gate.release()

        self.addon.gate = Gate()
        self.clock.advance(2)
        self.assertIsNone(flow.response)
        self.assertEqual(flow.log, ["intercept", "resume", "kill"])
        self.assert_settled()

    def test_install_and_resume_run_inside_control_loss_gate(self):
        flow = self.admit()
        apply = self.addon.apply_rule_mock
        resume = flow.resume

        def apply_under_gate(*args):
            self.assertTrue(self.addon.gate.locked())
            apply(*args)

        def resume_under_gate():
            self.assertTrue(self.addon.gate.locked())
            resume()

        self.addon.apply_rule_mock = apply_under_gate
        flow.resume = resume_under_gate
        self.clock.advance(2)
        self.assertEqual(self.replies, [(569, b"saved")])
        self.assert_settled()

    def test_expiry_races_have_one_terminal_path(self):
        for event in ("stop", "controlLatch", "replace", "disconnect", "reset", "appExit", "rebound"):
            for cancel_first in (True, False):
                with self.subTest(event=event, cancel_first=cancel_first):
                    self.reset_bridge()
                    flow = self.flow(h2=event == "reset")

                    def cancel():
                        if event == "stop":
                            self.addon.disconnect()
                        elif event == "controlLatch":
                            self.addon.app_gone.set()
                        elif event == "replace":
                            self.addon.install_rules(1, (self.rule(100),))
                        elif event == "disconnect":
                            self.addon.client_disconnected(flow.client_conn)
                        elif event == "reset":
                            flow.reset = True
                        elif event == "appExit":
                            self.addon.development_app = lambda _client: None
                        else:
                            self.addon.commit_policy(bridge.Policy.parse(self.policy(revision=2, code="b")))

                    if cancel_first:
                        self.clock.call_later(2, cancel)
                    self.addon.install_rules(1, (self.rule(),))
                    self.admit(flow)
                    if not cancel_first:
                        self.clock.call_later(2, cancel)
                    self.clock.advance(3)
                    self.assertEqual(self.replies, [] if cancel_first else [(569, b"saved")])
                    self.assertEqual(flow.log, ["intercept", "resume"] + (["kill"] if cancel_first else []))
                    self.assert_settled()

    async def check_revoke_before_ack(self, revoke_first):
        self.addon.scoped_localhost = True
        self.addon.acknowledged_routing = self.addon.policy.routing_part()
        updates = []
        self.addon.redirector = lambda: SimpleNamespace(set_intercept=updates.append)
        loop = asyncio.get_running_loop()
        self.clock.create_task = loop.create_task
        ack = loop.create_future()

        async def provider_update(_revision, send):
            send()
            return await ack

        self.addon.provider_update = provider_update
        flow = self.admit()
        self.clock.advance(1.999 if revoke_first else 2)
        self.assertTrue(self.addon.set_policy(dict(v=1, id="revoke", type="setPolicy", **self.policy(2, revoked=True))))
        self.assertEqual(self.addon.policy.revision, 1)
        self.assertEqual(self.addon.mock_delays, {})
        self.assertEqual(updates, [])
        await asyncio.sleep(0)
        self.assertEqual(len(updates), 1)
        self.assertIn("mitten:rev=2,", updates[0])
        self.assertFalse(ack.done())
        late = self.admit(flow=self.flow("incoming-before-ack"))
        self.clock.advance(10)
        self.assertEqual(flow.log, ["intercept", "resume"] + (["kill"] if revoke_first else []))
        self.assertEqual(late.log, ["kill"])
        self.assertEqual(self.replies, [] if revoke_first else [(569, b"saved")])
        self.assertIsNone(late.response)
        self.assert_settled()
        installing = self.addon.install_task
        ack.set_result(True)
        await installing
        self.assertEqual(self.addon.policy.revision, 2)
        self.assertIsNone(self.addon.installing_policy)

    async def test_revoke_fences_pending_and_new_holds_before_provider_ack(self):
        for revoke_first in (True, False):
            with self.subTest(revoke_first=revoke_first):
                self.reset_bridge()
                await self.check_revoke_before_ack(revoke_first)

    def test_capacity_exhaustion_is_synthetic(self):
        rule = self.rule()
        self.addon.install_rules(1, (rule,))
        holds = [self.admit(flow=self.flow(str(number)), rule=rule) for number in range(bridge.MOCK_DELAY_LIMIT)]
        overflow = self.admit(flow=self.flow("overflow"), rule=rule)
        self.assertEqual(overflow.response.status, 503)
        self.assertTrue(bridge.flow_state(overflow).mocked)
        self.assertEqual(self.addon.rule_decision_fields(overflow)["ruleDecision"]["outcome"], "unavailable")
        self.assertEqual(overflow.log, [])
        self.assertIn(("diagnostic", {"category": "mockDelayCapacity"}), self.events)
        self.assertTrue(all(flow.response is None for flow in holds))
        self.addon.cancel_mock_delays()
        self.assertTrue(all(flow.log[-1] == "kill" for flow in holds))
        self.assert_settled()

    def test_file_reply_capacity_is_diagnosed(self):
        rule = self.rule(None, file=True)
        rule = bridge.replace(rule, mock=bridge.replace(rule.mock, body=b"saved"))
        self.addon.connection_handler = lambda _client: None
        http2 = ModuleType("mitmproxy.proxy.layers.http._http2")
        http2.Http2Server = type("Http2Server", (), {})
        with patch.dict(sys.modules, {http2.__name__: http2}):
            for full in (True, False):
                with self.subTest(full=full):
                    self.events.clear()
                    self.addon.mock_reply_bytes = bridge.MOCK_REPLY_LIMIT if full else 0
                    flow = self.admit(rule=rule)
                    self.assertEqual(flow.response.status, 503)
                    self.assertTrue(bridge.flow_state(flow).mocked)
                    self.assertEqual(self.addon.rule_decision_fields(flow)["ruleDecision"]["outcome"], "unavailable")
                    diagnosed = ("diagnostic", {"category": "mockReplyCapacity"}) in self.events
                    self.assertEqual(diagnosed, full)

    def remote_setup(self, scope="anyApp", scheme="https", basis="domain", pattern=False):
        self.reset_bridge()
        document = self.policy()
        document.update(httpsApps=[self.app], httpsDomains=["api.example.test"], localhostPorts={})
        entry = dict(app="path:/opt/parcel", executable="/opt/parcel", binding="unsigned")
        document["inspectionApps"] = [entry]
        document["httpsServices"] = [dict(domain="api.example.test", endpoint="127.0.0.1:8787",
                                          leafSHA256="a" * 64)]
        self.addon.policy = bridge.Policy.parse(document)
        self.remote_document = document
        flow = self.flow(scheme=scheme)
        self.addon.clients[flow.client_conn.id] = bridge.ClientState(verified_executable="/opt/parcel")
        binding = {"domain": None, "app": self.addon.policy.apps[self.app], "inspectionApp": entry,
                   "service": self.addon.policy.services["api.example.test"]}[basis]
        key = self.app if basis == "app" else entry["app"] if basis == "inspectionApp" else "api.example.test"
        self.addon.intercepted[flow.client_conn.id] = (basis, key, binding)
        rule = bridge.replace(self.rule(), app=self.app if scope == "development" else None,
                              localhost_port=None, executable_path="/opt/parcel" if scope == "appPath" else None)
        if pattern:
            rule = bridge.replace(rule, match=bridge.RuleMatch.parse(
                dict(kind="pattern", method="POST", scheme=scheme, host="*.example.test", path="/orders*")))
        self.addon.install_rules(1, (rule,))
        return flow, rule

    def start_remote(self, flow, rule):
        self.addon.apply_saved_mock(flow, rule, self.addon.policy.apps[self.app] if rule.app else None)

    def test_remote_scopes_matchers_and_original_tls_bases_expire_once(self):
        for scope in ("development", "anyApp", "appPath"):
            for scheme in ("http", "https"):
                for pattern in (False, True):
                    for basis in ("app", "domain", "inspectionApp", "service"):
                        with self.subTest(scope=scope, scheme=scheme, pattern=pattern, basis=basis):
                            flow, rule = self.remote_setup(scope, scheme, basis, pattern)
                            self.start_remote(flow, rule)
                            self.clock.advance(1.999)
                            self.assertIsNone(flow.response)
                            self.assertEqual(self.addon.rule_decision_fields(flow), {})
                            self.clock.advance(2)
                            self.assertEqual(self.replies, [(569, b"saved")])
                            self.assertEqual(flow.log, ["intercept", "resume"])
                            self.assertEqual(self.addon.rule_decision_fields(flow)["ruleDecision"]["scope"],
                                             "executable" if scope == "appPath" else scope)
                            self.assert_settled()

    def test_remote_revoke_never_switches_to_competing_tls_grant(self):
        for scope in ("development", "anyApp", "appPath"):
            for basis in ("app", "domain", "inspectionApp", "service"):
                with self.subTest(scope=scope, basis=basis):
                    flow, rule = self.remote_setup(scope, basis=basis)
                    self.start_remote(flow, rule)
                    document = self.policy(revision=2)
                    document.update(httpsApps=[] if basis == "app" else [self.app], localhostPorts={},
                                    httpsDomains=[] if basis == "domain" else ["api.example.test"])
                    # Other bases remain granted, but the original one is retired.
                    if basis != "inspectionApp":
                        document["inspectionApps"] = list(self.addon.policy.inspection_apps.values())
                    if basis != "service":
                        document["httpsServices"] = list(self.addon.policy.services.values())
                    self.addon.installing_policy = bridge.Policy.parse(document)
                    self.addon.cancel_revoked_mock_delays(self.addon.installing_policy)
                    self.clock.advance(10)
                    self.assertEqual(flow.log, ["intercept", "resume", "kill"])
                    self.assertIsNone(flow.response)
                    self.assertEqual(self.replies, [])
                    self.assertEqual(self.addon.rule_decision_fields(flow), {})
                    self.assert_settled()

    def test_remote_scope_or_executable_change_cancels_even_when_action_is_identical(self):
        for change in ("scope", "publishedExecutable", "clientExecutable", "basis", "identity"):
            with self.subTest(change=change):
                flow, rule = self.remote_setup("development" if change == "identity" else "appPath")
                self.start_remote(flow, rule)
                if change == "scope":
                    self.addon.install_rules(1, (bridge.replace(rule, executable_path=None),))
                elif change == "publishedExecutable":
                    self.addon.install_rules(1, (bridge.replace(rule, executable_path="/opt/other"),))
                elif change == "clientExecutable":
                    self.addon.clients[flow.client_conn.id].verified_executable = "/opt/other"
                elif change == "basis":
                    self.addon.intercepted[flow.client_conn.id] = ("app", self.app, self.addon.policy.apps[self.app])
                else:
                    self.addon.development_app = lambda client: None
                self.clock.advance(2)
                self.assertEqual(flow.log, ["intercept", "resume", "kill"])
                self.assertEqual(self.replies, [])
                self.assert_settled()

    def test_remote_expiry_failures_kill_without_success_or_forwarding(self):
        for failure in ("prepare", "resetCheck", "timer", "error"):
            with self.subTest(failure=failure):
                flow, rule = self.remote_setup()
                def fail(*args):
                    raise RuntimeError("synthetic failure")
                if failure == "timer":
                    self.clock.call_later = fail
                self.start_remote(flow, rule)
                if failure == "prepare":
                    def partial(*args):
                        flow.response = SimpleNamespace()
                        with_state(bridge, flow, mocked=True, rule_decision={"outcome": "prepared"})
                        raise RuntimeError("synthetic preparation failure")
                    self.addon.apply_rule_mock = partial
                elif failure == "resetCheck":
                    self.addon.stream_reset = fail
                elif failure == "error":
                    flow.error = "already failed"
                    self.addon.error = lambda flow: self.addon.finish_mock_delay(flow.id)
                    self.addon.error(flow)
                self.clock.advance(2)
                self.assertIsNone(flow.response)
                self.assertFalse(flow.intercepted)
                self.assertTrue(flow.error)
                self.assertEqual(self.addon.rule_decision_fields(flow), {})
                self.assertEqual(self.replies, [])
                self.assert_settled()

    def test_remote_delay_uses_existing_request_eligibility_and_executable_precedence(self):
        for streaming in (False, True):
            flow, rule = self.remote_setup("appPath", scheme="http", pattern=True)
            broad = bridge.replace(rule, id="broad", executable_path=None, mock=bridge.replace(rule.mock, delay_ms=0))
            self.addon.install_rules(1, (broad, rule))
            flow.request = SimpleNamespace(scheme="http", is_http2=False, stream=streaming, raw_content=b"saved",
                                           path="/orders", first_line_format="relative", trailers=None, headers={},
                                           method="POST", data=SimpleNamespace(method=b"POST"))
            target = (b"POST", b"http://api.example.test/orders", "http", "api.example.test", 80, b"/orders")
            self.addon.any_app_rule_target = lambda flow: target
            self.addon.refuse = lambda flow: False
            self.addon.request_body = lambda flow: {}
            self.addon.development_request = lambda flow, selected: (None, False)
            self.addon.store_body = lambda *args: None
            self.addon.request(flow)
            self.assertEqual(bool(self.addon.mock_delays), not streaming)
            self.clock.advance(2)
            self.assertEqual(self.replies, [] if streaming else [(569, b"saved")])
            self.assert_settled()

    async def test_remote_inspection_revoke_fences_holds_before_routing_ack(self):
        flow, rule = self.remote_setup(basis="inspectionApp")
        self.start_remote(flow, rule)
        self.addon.acknowledged_routing = self.addon.policy.routing_part()
        updates = []
        self.addon.redirector = lambda: SimpleNamespace(set_intercept=updates.append)
        loop = asyncio.get_running_loop()
        self.clock.create_task = loop.create_task
        ack = loop.create_future()

        async def provider_update(_revision, send):
            send()
            return await ack

        self.addon.provider_update = provider_update
        self.addon.close_client = lambda _client: None
        document = dict(self.remote_document, revision=2, inspectionApps=[])
        self.assertTrue(self.addon.set_policy(dict(v=1, id="revoke", type="setPolicy", **document)))
        self.assertEqual(flow.log, ["intercept", "resume", "kill"])
        self.assertEqual(self.addon.policy.revision, 1)
        late = self.flow("before-ack", scheme="https")
        self.addon.intercepted[late.client_conn.id] = ("inspectionApp", "path:/opt/parcel",
                                                     self.remote_document["inspectionApps"][0])
        self.start_remote(late, rule)
        self.assertEqual(late.log, ["kill"])
        await asyncio.sleep(0)
        self.assertEqual(len(updates), 1)
        self.assertFalse(ack.done())
        self.clock.advance(10)
        self.assertEqual(self.replies, [])
        installing = self.addon.install_task
        ack.set_result(True)
        await installing
        self.assertEqual(self.addon.policy.revision, 2)
        self.assert_settled()

    def test_remote_capacity_is_synthetic_and_file_budget_is_checked_after_delay(self):
        for scope in ("development", "anyApp", "appPath"):
            with self.subTest(scope=scope):
                _, rule = self.remote_setup(scope, scheme="http")
                holds = [self.flow(str(number)) for number in range(bridge.MOCK_DELAY_LIMIT)]
                for flow in holds:
                    self.start_remote(flow, rule)
                overflow = self.flow("overflow")
                self.start_remote(overflow, rule)
                self.assertEqual(overflow.response.status, 503)
                self.assertEqual(self.addon.rule_decision_fields(overflow)["ruleDecision"]["outcome"], "unavailable")
                self.addon.cancel_mock_delays()
                self.assertTrue(all(flow.log[-1] == "kill" for flow in holds))
                self.assert_settled()

                flow, rule = self.remote_setup(scope, scheme="http")
                mock = bridge.replace(self.rule(file=True).mock, body=b"saved")
                rule = bridge.replace(rule, mock=mock)
                self.addon.install_rules(1, (rule,))
                self.addon.mock_reply_bytes = bridge.MOCK_REPLY_LIMIT
                self.addon.connection_handler = lambda _client: None
                http2 = ModuleType("mitmproxy.proxy.layers.http._http2")
                http2.Http2Server = type("Http2Server", (), {})
                with patch.dict(sys.modules, {http2.__name__: http2}):
                    self.start_remote(flow, rule)
                    self.assertIsNone(flow.response)
                    self.clock.advance(2)
                self.assertEqual(flow.response.status, 503)
                self.assertEqual(self.addon.rule_decision_fields(flow)["ruleDecision"]["outcome"], "unavailable")
                self.assert_settled()

    async def test_routing_revoke_cancels_plaintext_and_independently_inspected_tls_before_ack(self):
        for scheme in ("http", "https"):
            for scope in ("anyApp", "appPath"):
                with self.subTest(scheme=scheme, scope=scope):
                    flow, rule = self.remote_setup(scope, scheme=scheme, basis="domain")
                    self.addon.clients[flow.client_conn.id].origin = dict(grant="path:/opt/parcel", team="unsigned", path="/opt/parcel")
                    self.start_remote(flow, rule)
                    self.addon.acknowledged_routing = self.addon.policy.routing_part()
                    self.addon.close_client = lambda _client: None
                    self.addon.redirector = lambda: SimpleNamespace(set_intercept=lambda actions: None)
                    loop = asyncio.get_running_loop()
                    self.clock.create_task = loop.create_task
                    ack = loop.create_future()
                    async def provider_update(_revision, send):
                        send()
                        return await ack
                    self.addon.provider_update = provider_update
                    document = dict(self.remote_document, revision=2, inspectionApps=[])
                    self.assertTrue(self.addon.set_policy(dict(v=1, id="revoke", type="setPolicy", **document)))
                    self.assertEqual(flow.log, ["intercept", "resume", "kill"])
                    self.assertEqual(self.addon.policy.revision, 1)
                    self.assertIn("api.example.test", self.addon.installing_policy.https_domains)
                    self.assertIn("api.example.test", self.addon.installing_policy.services)
                    sibling = self.flow("sibling", scheme=scheme)
                    sibling.client_conn.id = "b"
                    self.addon.clients["b"] = bridge.ClientState(verified_executable="/opt/parcel")
                    self.addon.intercepted["b"] = ("domain", "api.example.test", None)
                    self.start_remote(sibling, rule)
                    self.clock.advance(2)
                    self.assertIsNone(flow.response)
                    self.assertEqual(self.addon.rule_decision_fields(flow), {})
                    self.assertEqual(sibling.response.body, b"saved")
                    installing = self.addon.install_task
                    ack.set_result(True)
                    await installing
                    self.assert_settled()

    def test_routing_snapshot_is_rechecked_at_expiry_without_borrowing_rebound_or_legacy_grants(self):
        for legacy in (False, True):
            for scheme in ("http", "https"):
                for mutation in ("remove", "rebind"):
                    with self.subTest(legacy=legacy, scheme=scheme, mutation=mutation):
                        flow, rule = self.remote_setup("appPath", scheme=scheme, basis="service")
                        identity = "path:/opt/parcel"
                        entry = self.remote_document["inspectionApps"][0]
                        if legacy:
                            document = dict(revision=1, apps=[entry], httpsApps=[identity],
                                            httpsDomains=["api.example.test"], system=False, paused=False)
                            self.addon.policy = bridge.Policy.parse(document)
                            self.addon.intercepted[flow.client_conn.id] = ("domain", "api.example.test", None)
                        else:
                            document = self.remote_document
                        self.addon.clients[flow.client_conn.id].origin = dict(grant=identity, team="unsigned", path="/opt/parcel")
                        self.start_remote(flow, rule)
                        fields = "apps" if legacy else "inspectionApps"
                        changed = dict(document, revision=2)
                        changed[fields] = [] if mutation == "remove" else [dict(entry, binding="OTHER12345")]
                        if legacy and mutation == "remove":
                            changed["httpsApps"] = []
                        self.addon.policy = bridge.Policy.parse(changed)
                        self.clock.advance(2)
                        self.assertIsNone(flow.response)
                        self.assertEqual(flow.log, ["intercept", "resume", "kill"])
                        self.assertEqual(self.addon.rule_decision_fields(flow), {})
                        self.assert_settled()

    def test_routing_snapshot_does_not_borrow_rebound_provider_identity(self):
        for change in ("team", "path", "removed"):
            with self.subTest(change=change):
                flow, rule = self.remote_setup("appPath", scheme="http")
                origin = dict(grant="path:/opt/parcel", team="unsigned", path="/opt/parcel")
                if change == "removed":
                    self.addon.policy.inspection_apps = {}
                else:
                    origin[change] = "OTHER12345" if change == "team" else "/opt/other"
                self.addon.clients[flow.client_conn.id].origin = origin
                self.start_remote(flow, rule)
                self.clock.advance(2)
                self.assertEqual(flow.log, ["kill"])
                self.assertIsNone(flow.response)
                self.assertEqual(self.addon.rule_decision_fields(flow), {})
                self.assert_settled()



if __name__ == "__main__":
    unittest.main()

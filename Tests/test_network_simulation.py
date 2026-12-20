"""Network simulation publication, rule precedence, and bridge lifecycle."""
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

if __package__:
    from .bridge_test_support import Headers as BaseHeaders, patch_engine, record_sends
    from .control_test_support import bridge
else:
    from bridge_test_support import Headers as BaseHeaders, patch_engine, record_sends
    from control_test_support import bridge


class Headers(BaseHeaders):
    def get_all(self, name):
        return [value for key, value in self.items() if key.lower() == name.lower()]


class Transport:
    def __init__(self, config, is_valid, outcome, finished):
        self.config = config
        self.is_valid = is_valid
        self.outcome = outcome
        self.finished = finished
        self.cancelled = []

    def cancel(self, *, abort):
        self.cancelled.append(abort)
        self.outcome("cancelled")


class SimulationTests(unittest.TestCase):
    host = "parcel.example.test"
    path = "/orders"
    executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    shape = {"mode": "shape", "latencyMs": 1, "uploadBytesPerSecond": 1024, "downloadBytesPerSecond": 104857600}

    def setUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.policy = self.policy()
        self.addon.follow_body = lambda *_: None
        self.addon.store_body = lambda *_: None
        self.events = record_sends(self.addon)
        self.transports = {}
        self.aborted = []
        stub = patch.dict(sys.modules, {"mitten_simulation_transport": SimpleNamespace(
            SimulationTransport=Transport, supports_simulation=lambda flow: not flow.is_replay,
            attach_simulation=self.attach, abort_simulation=lambda flow, reason: self.aborted.append((flow.id, reason)))})
        stub.start()
        self.addCleanup(stub.stop)

    def policy(self, revision=1, *, paused=False, https=True):
        return bridge.Policy.parse(dict(revision=revision, apps=[], httpsApps=[],
                                        httpsDomains=[self.host] if https else [], system=False, paused=paused))

    def flow(self, *, scheme="http", method="GET", streamed=False, absolute=False, path=None, executable=None, **headers):
        ident = str(uuid.uuid4())
        tls = scheme == "https"
        if tls:
            self.addon.intercepted[ident] = ("domain", self.host, None)
        self.addon.clients[ident] = bridge.ClientState(verified_executable=executable)
        path = path or self.path
        request = SimpleNamespace(path=path, scheme=scheme, method=method, http_version="HTTP/1.1",
                                  first_line_format="absolute" if absolute else "relative", is_http2=False,
                                  host_header=self.host, headers=Headers(host=self.host,
                                                                         **{key.lower(): value for key, value in headers.items()}),
                                  data=SimpleNamespace(method=method.encode(), path=path.encode()),
                                  stream=streamed, raw_content=b"" if not streamed else None,
                                  trailers=None, timestamp_start=1)
        client = SimpleNamespace(id=ident, tls=tls, transport_protocol="tcp")
        server = SimpleNamespace(transport_protocol="tcp")
        return SimpleNamespace(id=ident, request=request, client_conn=client, server_conn=server,
                               response=None, metadata={}, live=True, is_replay=None, error=None)

    def rule(self, config=None, *, exact=False, path="/*", scheme="http", executable=None):
        match = (dict(kind="exact", method="GET", url=f"{scheme}://{self.host}{self.path}") if exact
                 else dict(kind="pattern", host=self.host, path=path))
        result = dict(id=str(uuid.uuid4()), enabled=True, match=match, scope="anyApp",
                      action={"simulation": self.shape if config is None else config})
        if executable is not None:
            result.update(scope="appPath", executablePath=executable)
        return result

    def attach(self, flow, transport):
        self.transports[flow.id] = transport
        return True

    def install(self, *rules):
        revision = self.addon.policy.revision
        self.addon.set_rules(dict(v=1, id="rules", type="setRules", policyRevision=revision, rules=list(rules)))

    def test_mode_specific_bounded_settings_and_atomic_replacement(self):
        for config in (self.shape, {"mode": "shape", "latencyMs": 30_000}, {"mode": "timeout", "timeoutMs": 1},
                       {"mode": "timeout", "timeoutMs": 30_000}, {"mode": "offline"}, {"mode": "drop"},
                       {"mode": "offline", "attemptLimit": 1}, {"mode": "drop", "attemptLimit": 1000},
                       {"mode": "timeout", "timeoutMs": 1, "attemptLimit": 2}):
            with self.subTest(valid=config):
                self.install(self.rule(config, executable=self.executable))
                self.assertEqual(self.addon.saved_rules[0].simulation.evidence(), config)
        before = self.addon.saved_rules
        for config in (None, [], {"mode": "shape"}, {"mode": "shape", "latencyMs": True},
                       {"mode": "shape", "uploadBytesPerSecond": 1023}, {"mode": "shape", "latencyMs": 30_001},
                       {"mode": "shape", "downloadBytesPerSecond": 104857601}, {"mode": "shape", "latencyMs": None},
                       {"mode": "timeout"}, {"mode": "timeout", "timeoutMs": 1.0}, {"mode": "timeout", "timeoutMs": 0},
                       {"mode": "offline", "timeoutMs": 1}, {"mode": "drop", "name": "private"},
                       dict(self.shape, attemptLimit=1), {"mode": "timeout", "attemptLimit": 1},
                       {"mode": "offline", "attemptLimit": None}, {"mode": "drop", "attemptLimit": True},
                       {"mode": "offline", "attemptLimit": 0}, {"mode": "drop", "attemptLimit": -1},
                       {"mode": "offline", "attemptLimit": 1001}, {"mode": "drop", "attemptLimit": 1.0},
                       {"mode": "timeout", "timeoutMs": 1, "attemptLimit": "1"}):
            with self.subTest(invalid=config), self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
                self.install(self.rule(), dict(self.rule(), action={"simulation": config}))
            self.assertIs(self.addon.saved_rules, before)
        for changes in (dict(id="simulation"), dict(scope="appPath"), dict(localhostPort=8443),
                        dict(action={"simulation": self.shape, "break": ["request"]})):
            with self.subTest(invalid=changes), self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
                self.install(dict(self.rule(), **changes))

    def test_original_stream_mode_and_map_form_control_precedence(self):
        simulation = self.rule()
        mock = dict(self.rule(exact=True), action={"mock": dict(status=503, headers=[], body="local")})
        mapping = dict(self.rule(exact=True), action={"mapRemote": "http://destination.test"})
        rewrite = dict(self.rule(exact=True), action={"rewrite": dict(phase="request", kind="header",
                                                                  name="X-Parcel-Rule", value="rewritten", remove=False)})
        made_maps = []
        self.addon.map_remote = lambda flow, rule: made_maps.append((flow.id, rule.id))
        for competing, flow, expected in ((mock, self.flow(), False), (mock, self.flow(streamed=True), True),
                                          (rewrite, self.flow(), False), (rewrite, self.flow(streamed=True), True),
                                          (mapping, self.flow(streamed=True), False),
                                          (mapping, self.flow(absolute=True), True)):
            with self.subTest(action=competing["action"], streamed=flow.request.stream, form=flow.request.first_line_format):
                self.install(simulation, competing)
                self.addon.requestheaders(flow)
                self.assertIs(flow.metadata.get("mitten_simulation_winner", False), expected)
        self.assertEqual([rule for _, rule in made_maps], [mapping["id"]])

    def test_executable_priority_and_positive_eligibility_for_an_unmatched_exchange(self):
        exact = self.rule({"mode": "drop"}, exact=True)
        app = self.rule(executable=self.executable)
        self.install(exact, app)
        for executable, winner in ((self.executable, app), (None, exact)):
            flow = self.flow(executable=executable)
            self.addon.requestheaders(flow)
            self.assertEqual(self.addon.simulations[flow.id].rule.id, winner["id"])
        for flow, eligible in ((self.flow(path="/unmatched"), True), (self.flow(method="CONNECT"), False),
                               (self.flow(Upgrade="websocket"), False), (self.flow(), True)):
            self.addon.requestheaders(flow)
            self.assertIs(self.events[-1][1].get("anyAppSimulationEligible", False), eligible)

    def test_replacement_reconciles_original_winner_without_falling_back(self):
        rule = self.rule()
        self.install(rule)
        flow = self.flow(streamed=True)
        self.addon.requestheaders(flow)
        transport = self.transports[flow.id]
        self.assertTrue(transport.is_valid())
        transport.outcome("simulated")
        kind, fields = self.events[-1]
        self.assertEqual(kind, "request")
        self.assertEqual(fields["simulationEvidence"], self.shape)
        self.assertNotIn("simulationAttempt", fields)
        self.assertEqual(fields["ruleDecision"], dict(id=rule["id"], scope="anyApp", match="hostPrefix",
                                                       action="simulation", phase="request", outcome="simulated"))
        self.install(rule)
        self.assertEqual(transport.cancelled, [])
        response_stop = dict(self.rule(exact=True), action={"break": ["response"]})
        request_stop = dict(self.rule(exact=True), action={"break": ["request"]})
        self.install(rule, request_stop)
        self.assertEqual(transport.cancelled, [])
        self.install(rule, response_stop)
        self.assertEqual(transport.cancelled, [False])
        self.assertEqual(self.events[-1][1]["ruleDecision"]["outcome"], "cancelled")
        self.assertIn(flow.id, self.addon.simulations)
        transport.finished()
        self.assertFalse(transport.is_valid())
        emitted = len(self.events)
        transport.outcome("simulated")
        self.assertEqual(len(self.events), emitted)
        self.assertNotIn("mitten_early_response_rule", flow.metadata)
        flow.request.stream, flow.request.raw_content = False, b""
        self.addon.request_body = lambda flow: {"body": None}
        self.addon.request(flow)
        self.assertNotIn("mitten_breakpoint", flow.metadata)

    def test_pausing_or_disabling_aborts_a_pending_failure_and_cap_stays_charged(self):
        timeout = self.rule({"mode": "timeout", "timeoutMs": 30_000})
        self.install(timeout)
        first, overflow = self.flow(), self.flow()
        with patch_engine(bridge, "SIMULATION_LIMIT", 1):
            self.addon.requestheaders(first)
            self.addon.commit_policy(self.policy(2, paused=True))
            transport = self.transports[first.id]
            self.assertEqual(transport.cancelled, [True])
            self.addon.commit_policy(self.policy(3))
            self.addon.requestheaders(overflow)
        self.assertEqual(self.aborted[0][0], overflow.id)
        self.assertEqual(self.events[-1][1]["ruleDecision"]["outcome"], "unavailable")
        transport.finished()
        pending = self.flow()
        self.addon.requestheaders(pending)
        self.install()
        self.assertEqual(self.transports[pending.id].cancelled, [True])

    def assert_attempt(self, flow, config, attempt, outcome):
        fields = self.addon.rule_decision_fields(flow)
        self.assertEqual(fields["simulationEvidence"], config)
        self.assertEqual(fields["simulationAttempt"], attempt)
        self.assertEqual(fields["ruleDecision"]["outcome"], outcome)
        return fields

    def test_failure_attempts_assigned_at_headers_across_sockets_and_saturated(self):
        modes = (("offline", "offline"), ("drop", "dropped"), ("timeout", "timedOut"))
        for mode, outcome in modes:
            with self.subTest(mode=mode):
                config = dict(mode=mode, attemptLimit=2)
                if mode == "timeout":
                    config["timeoutMs"] = 500
                rule = self.rule(config)
                self.install(rule)
                first, second, recovered = self.flow(), self.flow(), self.flow()
                for flow in (first, second, recovered):
                    self.addon.requestheaders(flow)
                # Finish the second before the first. Outcomes cannot determine attempt order.
                self.assertNotIn(recovered.id, self.transports)
                self.assert_attempt(recovered, config, 3, "passedThrough")
                for flow, index in ((second, 2), (first, 1)):
                    transport = self.transports[flow.id]
                    transport.outcome(outcome)
                    self.assert_attempt(flow, config, index, outcome)
                    transport.finished()
                # Recovery includes new streams on the same socket and entirely new sockets.
                same_socket = self.flow()
                same_socket.client_conn = first.client_conn
                for flow in (same_socket, self.flow(), self.flow()):
                    self.addon.requestheaders(flow)
                    self.assert_attempt(flow, config, 3, "passedThrough")
                    self.assertNotIn(flow.id, self.transports)
                self.assertEqual(self.addon.simulation_attempts, {rule["id"]: 3})

    def test_only_eligible_winners_consume_attempts_and_executable_scope_isolated(self):
        config = {"mode": "drop", "attemptLimit": 1}
        app = self.rule(config, executable=self.executable, exact=True)
        any_app = self.rule(config, exact=True)
        earlier_rule = dict(self.rule(exact=True, executable=self.executable),
                            action={"break": ["request"]})
        self.install(earlier_rule, app, any_app)
        self.addon.requestheaders(self.flow(executable=self.executable))
        miss = self.flow(path="/elsewhere")
        replay = self.flow()
        replay.is_replay = "request"
        for flow in (miss, replay, self.flow(method="CONNECT"), self.flow(Upgrade="websocket")):
            self.addon.requestheaders(flow)
            self.assertNotIn(flow.id, self.transports)
        self.assertEqual(self.addon.simulation_attempts, {app["id"]: 0, any_app["id"]: 0})
        self.install(app, any_app)
        for executable, rule in ((self.executable, app), (None, any_app)):
            first, recovered = self.flow(executable=executable), self.flow(executable=executable)
            self.addon.requestheaders(first)
            self.addon.requestheaders(recovered)
            self.transports[first.id].outcome("dropped")
            self.assert_attempt(first, config, 1, "dropped")
            fields = self.assert_attempt(recovered, config, 2, "passedThrough")
            self.assertEqual(fields["ruleDecision"]["id"], rule["id"])

    def test_recovery_keeps_later_actions_fenced_and_records_terminal_events(self):
        config = {"mode": "offline", "attemptLimit": 1}
        actions = ({"mock": dict(status=503, headers=[], body="local")}, {"break": ["request"]},
                   {"break": ["response"]}, {"mapRemote": "http://destination.test"},
                   {"rewrite": dict(phase="request", kind="header", name="X-Parcel-Rule",
                                    value="rewritten", remove=False)},
                   {"rewrite": dict(phase="response", kind="header", name="X-Parcel-Rule",
                                    value="rewritten", remove=False)})
        with patch.object(self.addon, "apply_saved_mock") as mock, patch.object(self.addon, "map_remote") as mapping:
            for action in actions:
                for streamed in (False, True):
                    with self.subTest(action=action, streamed=streamed):
                        rule = self.rule(config, exact=True)
                        self.install(rule, dict(self.rule(), action=action))
                        first, recovered = self.flow(), self.flow(streamed=streamed)
                        self.addon.requestheaders(first)
                        self.transports[first.id].finished()
                        self.addon.requestheaders(recovered)
                        self.assert_attempt(recovered, config, 2, "passedThrough")
                        self.assertEqual(self.events[-1][1]["simulationAttempt"], 2)
                        self.addon.request(recovered)
                        self.assertNotIn("mitten_breakpoint", recovered.metadata)
                        self.assertNotIn("mitten_early_response_rule", recovered.metadata)
                        self.assertNotIn("mitten_response_rewrite", recovered.metadata)
                        self.assertIsNone(recovered.response)
                        self.assertFalse(recovered.request.headers.get("x-parcel-rule"))
                        recovered.response = SimpleNamespace(status_code=200, reason="OK", stream=False, trailers=None,
                                                             timestamp_start=2, timestamp_end=3, raw_content=b"origin",
                                                             headers=Headers())
                        self.addon.responseheaders(recovered)
                        self.addon.response(recovered)
                        kind, fields = self.events[-1]
                        self.assertEqual(kind, "response")
                        self.assertEqual(fields["simulationAttempt"], 2)
                        self.assertEqual(fields["ruleDecision"]["outcome"], "passedThrough")
                        self.assertEqual(fields["simulationEvidence"], config)
                        self.assertNotIn("x-parcel-rule", recovered.response.headers)
                        self.assertNotIn("mitten_breakpoint", recovered.metadata)
                        self.addon.send_error(recovered, 4, "Origin failed")
                        kind, fields = self.events[-1]
                        self.assertEqual(kind, "error")
                        self.assertEqual(fields["simulationAttempt"], 2)
                        self.assertEqual(fields["ruleDecision"]["outcome"], "passedThrough")
            mock.assert_not_called()
            mapping.assert_not_called()

    def test_attempts_preserved_through_identical_publication_pause_and_invalid_transaction(self):
        config = {"mode": "timeout", "timeoutMs": 500, "attemptLimit": 2}
        rule = self.rule(config)
        self.install(rule)
        first = self.flow()
        self.addon.requestheaders(first)
        unrelated = self.rule(path="/different")
        self.install(unrelated, rule)
        self.install(rule, unrelated)
        transport = self.transports[first.id]
        self.assertTrue(transport.is_valid())
        self.assertEqual(transport.cancelled, [])
        # A repeated header selection for this flow is still the same admission.
        self.addon.apply_web_header_rule(first, self.addon.any_app_rule_target(first), simulation_eligible=True)
        self.assertIs(self.transports[first.id], transport)
        with self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
            self.install(dict(rule, enabled=False), self.rule({"mode": "drop", "attemptLimit": 0}))
        with self.assertRaisesRegex(bridge.CommandError, "policyNotInstalled"):
            self.addon.set_rules(dict(v=1, id="rules", type="setRules", policyRevision=2, rules=[]))
        self.addon.commit_policy(self.policy(2, paused=True))
        self.assert_attempt(first, config, 1, "cancelled")
        self.assertEqual(transport.cancelled, [True])
        paused = self.flow()
        self.addon.requestheaders(paused)
        self.assertNotIn(paused.id, self.transports)
        self.assertEqual(self.addon.simulation_attempts, {rule["id"]: 1})
        self.install(rule, unrelated)
        self.addon.commit_policy(self.policy(3))
        transport.finished()
        second, recovered = self.flow(), self.flow()
        self.addon.requestheaders(second)
        self.addon.requestheaders(recovered)
        self.transports[second.id].outcome("timedOut")
        self.assert_attempt(second, config, 2, "timedOut")
        self.assert_attempt(recovered, config, 3, "passedThrough")

    def test_attempt_series_distinguishes_coalesced_edits_and_preserves_identical_publication(self):
        config = {"mode": "timeout", "timeoutMs": 500, "attemptLimit": 2}
        series = str(uuid.uuid4())
        rule = dict(self.rule(config), attemptSeries=series.upper())
        self.install(rule)
        first = self.flow()
        self.addon.requestheaders(first)
        transport = self.transports[first.id]
        # UUID spelling can vary without changing the activation.
        self.install(dict(rule, attemptSeries=series))
        self.assertEqual(self.addon.simulation_attempts, {rule["id"]: 1})
        self.assertEqual(transport.cancelled, [])
        second = self.flow()
        self.addon.requestheaders(second)
        self.transports[second.id].outcome("timedOut")
        self.transports[second.id].finished()
        # A coalesced edit may republish identical settings with a different series.
        self.install(dict(rule, attemptSeries=str(uuid.uuid4())))
        self.assertEqual(self.addon.simulation_attempts, {rule["id"]: 0})
        self.assertEqual(transport.cancelled, [True])
        fields = self.assert_attempt(first, config, 1, "cancelled")
        self.assertNotIn("attemptSeries", fields)
        transport.finished()
        fresh = self.flow()
        self.addon.requestheaders(fresh)
        self.transports[fresh.id].outcome("timedOut")
        self.assert_attempt(fresh, config, 1, "timedOut")

    def test_invalid_attempt_series_does_not_mutate_existing_activation(self):
        config = {"mode": "drop", "attemptLimit": 1}
        series = str(uuid.uuid4())
        rule = dict(self.rule(config), attemptSeries=series)
        self.install(rule)
        first = self.flow()
        self.addon.requestheaders(first)
        self.transports[first.id].outcome("dropped")
        self.transports[first.id].finished()
        before = self.addon.saved_rules
        for value in (None, True, 1, [], {}, "", series.replace("-", ""), series + " ", "x" * 36):
            with self.subTest(series=value), self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
                self.install(dict(rule, attemptSeries=value))
            self.assertIs(self.addon.saved_rules, before)
        actions = ({"simulation": self.shape}, {"simulation": {"mode": "offline"}},
                   {"simulation": {"mode": "timeout", "timeoutMs": 500}}, {"simulation": {"mode": "drop"}},
                   {"mock": dict(status=503, headers=[], body="local")}, {"break": ["request"]},
                   {"mapRemote": "http://destination.test"},
                   {"rewrite": dict(phase="request", kind="header", name="X-Parcel-Rule",
                                    value="rewritten", remove=False)})
        for action in actions:
            with self.subTest(action=action), self.assertRaisesRegex(bridge.CommandError, "invalidRules"):
                self.install(dict(rule, action=action))
            self.assertIs(self.addon.saved_rules, before)
        recovered = self.flow()
        self.addon.requestheaders(recovered)
        self.assert_attempt(recovered, config, 2, "passedThrough")

    def test_disable_remove_match_settings_and_scope_changes_reset_budget(self):
        config = {"mode": "drop", "attemptLimit": 1}
        for change in ("disable", "remove", "match", "mode", "limit", "scope", "dropRules"):
            with self.subTest(change=change):
                rule = self.rule(config)
                self.install(rule)
                first, exhausted = self.flow(executable=self.executable), self.flow(executable=self.executable)
                self.addon.requestheaders(first)
                transport = self.transports[first.id]
                self.addon.requestheaders(exhausted)
                self.assert_attempt(exhausted, config, 2, "passedThrough")
                if change == "disable":
                    self.install(dict(rule, enabled=False))
                    self.assertEqual(self.addon.simulation_attempts, {})
                    self.addon.requestheaders(self.flow(executable=self.executable))
                elif change == "remove":
                    self.install()
                    self.assertEqual(self.addon.simulation_attempts, {})
                elif change == "match":
                    rule = dict(rule, match=dict(rule["match"], path="/orders*"))
                elif change == "mode":
                    rule = dict(rule, action={"simulation": {"mode": "offline", "attemptLimit": 1}})
                elif change == "limit":
                    rule = dict(rule, action={"simulation": {"mode": "drop", "attemptLimit": 2}})
                elif change == "scope":
                    rule = dict(rule, scope="appPath", executablePath=self.executable)
                else:
                    self.addon.drop_rules()
                    self.assertEqual(self.addon.simulation_attempts, {})
                self.install(rule)
                # Old cancelled outcomes retain their original settings and assignment.
                self.assert_attempt(first, config, 1, "cancelled")
                transport.finished()
                self.assertEqual(self.addon.simulation_attempts, {rule["id"]: 0})
                fresh = self.flow(executable=self.executable)
                self.addon.requestheaders(fresh)
                outcome = "offline" if change == "mode" else "dropped"
                self.transports[fresh.id].outcome(outcome)
                self.assert_attempt(fresh, rule["action"]["simulation"], 1, outcome)
                self.transports[fresh.id].finished()

    def test_unlimited_failure_modes_and_new_capture(self):
        config = {"mode": "timeout", "timeoutMs": 500, "attemptLimit": 1}
        rule = self.rule(config)
        self.install(rule)
        first = self.flow()
        self.addon.requestheaders(first)
        self.transports[first.id].outcome("timedOut")
        self.transports[first.id].finished()
        next_capture = bridge.AllAppsBridge()
        next_capture.policy = self.policy()
        next_capture.set_rules(dict(v=1, id="rules", type="setRules", policyRevision=1, rules=[rule]))
        self.assertEqual(next_capture.simulation_attempts, {rule["id"]: 0})
        for config, outcome in (({"mode": "offline"}, "offline"), ({"mode": "drop"}, "dropped"),
                                ({"mode": "timeout", "timeoutMs": 500}, "timedOut")):
            self.install(dict(rule, action={"simulation": config}))
            self.assertEqual(self.addon.simulation_attempts, {})
            for _ in range(2):
                flow = self.flow()
                self.addon.requestheaders(flow)
                transport = self.transports[flow.id]
                transport.outcome(outcome)
                fields = self.addon.rule_decision_fields(flow)
                self.assertEqual(fields["ruleDecision"]["outcome"], outcome)
                self.assertEqual(fields["simulationEvidence"], config)
                self.assertNotIn("simulationAttempt", fields)
                transport.finished()

    def test_capacity_rejection_consumes_slot_without_blocking_recovery(self):
        config = {"mode": "drop", "attemptLimit": 2}
        self.install(self.rule(config))
        first, overflow, recovered = self.flow(), self.flow(), self.flow()
        with patch_engine(bridge, "SIMULATION_LIMIT", 1):
            self.addon.requestheaders(first)
            self.addon.requestheaders(overflow)
            self.addon.requestheaders(recovered)
        self.assert_attempt(overflow, config, 2, "unavailable")
        self.assertEqual(self.aborted[0][0], overflow.id)
        self.assert_attempt(recovered, config, 3, "passedThrough")
        self.assertNotIn(recovered.id, self.transports)
        self.assertEqual(len(self.addon.simulations), 1)

    def test_attachment_rejection_consumes_attempt(self):
        config = {"mode": "offline", "attemptLimit": 1}
        self.install(self.rule(config))
        first, recovered = self.flow(), self.flow()
        with patch.object(sys.modules["mitten_simulation_transport"], "attach_simulation", return_value=False):
            self.addon.requestheaders(first)
            self.addon.requestheaders(recovered)
        self.assert_attempt(first, config, 1, "unavailable")
        self.assert_attempt(recovered, config, 2, "passedThrough")
        self.assertEqual(len(self.addon.simulations), 0)
        self.assertEqual(self.aborted[0][0], first.id)

    def test_policy_revocation_aborts_attempt_but_preserves_activation(self):
        config = {"mode": "timeout", "timeoutMs": 500, "attemptLimit": 1}
        rule = self.rule(config, exact=True, scheme="https")
        self.install(rule)
        flow = self.flow(scheme="https")
        self.addon.requestheaders(flow)
        with patch_engine(bridge, "proxy_handler", lambda _: None):
            self.addon.commit_policy(self.policy(2, https=False))
        self.assert_attempt(flow, config, 1, "cancelled")
        revoked = self.flow(scheme="https")
        self.addon.requestheaders(revoked)
        self.assertNotIn(revoked.id, self.transports)
        self.assertEqual(self.addon.simulation_attempts, {rule["id"]: 1})
        self.addon.commit_policy(self.policy(3))
        recovered = self.flow(scheme="https")
        self.addon.requestheaders(recovered)
        self.assert_attempt(recovered, config, 2, "passedThrough")

    def test_revoked_https_approval_aborts_active_shape_and_disallows_new_admission(self):
        self.install(self.rule(exact=True, scheme="https"))
        flow = self.flow(scheme="https")
        self.addon.requestheaders(flow)
        with patch_engine(bridge, "proxy_handler", lambda _: None):
            self.addon.commit_policy(self.policy(2, https=False))
        self.assertEqual(self.transports[flow.id].cancelled[0], True)
        follow = self.flow(scheme="https")
        self.addon.requestheaders(follow)
        self.assertNotIn(follow.id, self.transports)
        self.assertNotIn("anyAppSimulationEligible", self.events[-1][1])


if __name__ == "__main__":
    unittest.main()

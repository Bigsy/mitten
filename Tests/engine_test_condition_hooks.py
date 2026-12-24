"""Saved request conditions, phase precedence, and buffered simulation admission."""
from pathlib import Path
import sys
import unittest
from uuid import uuid4
from unittest.mock import Mock

from mitmproxy import http
from mitmproxy.proxy import events
from mitmproxy.proxy.layers.http import GetHttpConnection, GetHttpConnectionCompleted, HTTPMode, HttpLayer, HttpStream, SendHttp
from mitmproxy.proxy.layers.http._events import RequestData, RequestEndOfMessage, RequestHeaders, ResponseHeaders
from mitmproxy.proxy.layers.http._hooks import HttpErrorHook, HttpRequestHeadersHook, HttpRequestHook, HttpResponseHeadersHook

from engine_test_simulation_transport import context

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Engine"))
try:
    from mitten_all_apps import AllAppsBridge
    from mitten_bridge import ClientState
    from mitten_common import CommandError
    from mitten_flow_state import flow_state
    from mitten_policy import Policy
    from mitten_rule_hooks import WebRulePhase
    from mitten_simulation_transport import AdmissionHook, install_simulation_transport
finally:
    sys.path.pop(0)


HOST = "example.test"
URL = f"http://{HOST}/graphql"
BODY = b'{"operationName":"ShipOrder"}'
JSON_CONDITION = dict(source="json", name="$.operationName", comparison="equals", value="ShipOrder")
HEADER_CONDITION = dict(source="header", name="x-order", comparison="equals", value="ship")


def conditions(*items, mode="all"):
    return dict(mode=mode, items=list(items))


def rule(action, *, condition_set=None, exact=True):
    match = dict(kind="exact", method="POST", url=URL) if exact else dict(kind="pattern", host=HOST, path="/*")
    result = dict(id=str(uuid4()), enabled=True, scope="anyApp", action=action, match=match)
    if condition_set is not None:
        result["conditions"] = condition_set
    return result


def mock(status, **kwargs):
    return rule({"mock": dict(status=status, body="local", headers=[])}, **kwargs)


def configure_request(flow, raw=BODY):
    flow.request = http.Request.make("POST", URL, raw, [(b"Content-Type", b"application/json"),
                                                       (b"X-Order", b"ship")])
    flow.request.host_header = HOST
    return flow


class ConditionHooksTests(unittest.TestCase):
    def setUp(self):
        self.addon = AllAppsBridge()
        self.addon.policy = Policy.parse(dict(revision=1, apps=[], httpsApps=[], httpsDomains=[], system=False, paused=False))
        self.addon.follow_body = lambda *_: None
        self.addon.store_body = lambda *_: None
        self.addon.pause = lambda *_: False
        self.addon.request_fields = lambda flow: dict(flowID=flow.id, **self.addon.rule_decision_fields(flow))
        self.sent = []
        self.addon.send = lambda kind, **fields: self.sent.append((kind, fields))
        self.addon.send_response = lambda *_args, **_fields: None

    def publish(self, *rules):
        self.addon.set_rules(dict(v=1, id="publish", type="setRules", policyRevision=1, rules=list(rules)))

    def flow(self, raw=BODY):
        ctx = context()
        flow = configure_request(http.HTTPFlow(ctx.client, ctx.server, live=True), raw)
        self.addon.clients[flow.client_conn.id] = ClientState()
        return flow

    def admit(self, flow):
        raw = flow.request.raw_content
        flow.request.raw_content = None
        self.addon.requestheaders(flow)
        flow.request.raw_content = raw
        self.addon.request(flow)

    def test_body_candidate_preserves_priority_and_fallback(self):
        fallback = mock(404, exact=False)
        chosen = mock(201, condition_set=conditions(JSON_CONDITION))
        self.publish(fallback, chosen)
        for raw, status in ((BODY, 201), (b'{"operationName":"CancelOrder"}', 404),
                            (b'{"operationName":"ShipOrder","operationName":"CancelOrder"}', 404)):
            with self.subTest(raw=raw):
                flow = self.flow(raw)
                self.admit(flow)
                self.assertEqual(flow.response.status_code, status)

    def test_header_evidence_is_immutable_and_any_preserves_known_true(self):
        chosen = mock(201, condition_set=conditions(HEADER_CONDITION, JSON_CONDITION, mode="any"))
        self.publish(chosen, mock(404, exact=False))
        flow = self.flow(b"malformed")
        raw = flow.request.raw_content
        flow.request.raw_content = None
        self.addon.requestheaders(flow)
        flow.request.headers["x-order"] = "cancel"
        flow.request.raw_content = raw
        self.addon.request(flow)
        self.assertEqual(flow.response.status_code, 201)
        self.assertIsNone(flow_state(flow).condition_evidence)

    def test_response_only_breakpoint_uses_complete_original_request(self):
        chosen = rule({"break": ["response"]}, condition_set=conditions(JSON_CONDITION))
        self.publish(chosen)
        flow = self.flow()
        self.admit(flow)
        self.assertEqual(flow_state(flow).breakpoint[0].id, chosen["id"])
        flow.request.raw_content = b'{"operationName":"Changed"}'
        flow.response = http.Response.make(200, b"fixture")
        self.assertEqual(self.addon.hold_phases(flow), {"response"})
        # A changed condition invalidates the already selected response action.
        self.publish(dict(chosen, conditions=conditions(dict(JSON_CONDITION, value="Changed"))))
        self.assertEqual(self.addon.hold_phases(flow), ())

    def test_streamed_early_response_uses_only_available_evidence(self):
        negative = {"source": "json", "name": "$.missing", "comparison": "missing"}
        flow = self.flow()
        flow.request.stream = True
        flow.request.raw_content = None
        self.publish(rule({"break": ["response"]}, condition_set=conditions(negative)))
        self.addon.requestheaders(flow)
        self.assertIsNone(flow_state(flow).early_response_rule)
        flow.response = http.Response.make(200, b"fixture")
        self.addon.response(flow)
        self.assertIsNone(flow_state(flow).breakpoint)
        chosen = rule({"break": ["response"]}, condition_set=conditions(negative, HEADER_CONDITION, mode="any"))
        self.publish(chosen)
        flow = self.flow()
        flow.request.stream = True
        flow.request.raw_content = None
        self.addon.requestheaders(flow)
        flow.response = http.Response.make(200, b"fixture")
        self.addon.response(flow)
        self.assertEqual(flow_state(flow).breakpoint[0].id, chosen["id"])

    def test_retired_deferred_selection_never_switches_to_new_fallback(self):
        chosen = mock(201, condition_set=conditions(JSON_CONDITION))
        fallback = mock(404, exact=False)
        self.publish(chosen, fallback)
        flow = self.flow()
        flow.request.raw_content = None
        self.addon.requestheaders(flow)
        self.assertIsNotNone(flow_state(flow).deferred_generation)
        self.publish(dict(chosen, conditions=conditions(dict(JSON_CONDITION, value="Changed"))), fallback)
        flow.request.raw_content = BODY
        self.addon.request(flow)
        self.assertIsNone(flow.response)

    def test_invalid_condition_publications_keep_prior_rules(self):
        chosen = mock(201, condition_set=conditions(JSON_CONDITION))
        self.publish(chosen)
        original = self.addon.saved_rules
        for bad in (dict(chosen, conditions=None),
                    rule({"mapRemote": "http://origin.test"}, condition_set=conditions(HEADER_CONDITION)),
                    rule({"simulation": {"mode": "shape", "uploadBytesPerSecond": 1024}},
                         condition_set=conditions(JSON_CONDITION, HEADER_CONDITION, mode="any"))):
            with self.subTest(action=bad["action"]), self.assertRaisesRegex(CommandError, "invalidRules"):
                self.publish(bad)
            self.assertIs(self.addon.saved_rules, original)

    def test_simulation_attempts_count_only_matching_admissions_and_reset_on_edit(self):
        chosen = rule({"simulation": {"mode": "offline", "attemptLimit": 1}}, condition_set=conditions(JSON_CONDITION))
        self.publish(chosen)
        miss = self.flow(b'{"operationName":"Other"}')
        self.admit(miss)
        self.assertEqual(self.addon.simulation_attempts[chosen["id"]], 0)
        first = self.flow()
        first.request.raw_content = None
        self.addon.requestheaders(first)
        self.assertEqual(self.addon.simulation_attempts[chosen["id"]], 0)
        first.request.raw_content = BODY
        self.addon.request(first)
        self.assertEqual(self.addon.simulation_attempts[chosen["id"]], 1)
        active = self.addon.simulations[first.id]
        self.assertIsNone(flow_state(first).condition_evidence)
        self.assertEqual(list(active.condition_results.values()), [True])
        self.publish(chosen)
        self.assertFalse(active.transport.cancelled)
        second = self.flow()
        self.admit(second)
        self.assertNotIn(second.id, self.addon.simulations)
        self.assertEqual(flow_state(second).rule_decision["outcome"], "passedThrough")
        self.publish(dict(chosen, conditions=conditions(dict(JSON_CONDITION, value="Changed"))))
        self.assertTrue(active.transport.cancelled)
        self.assertEqual(self.addon.simulation_attempts[chosen["id"]], 0)

    def test_header_phase_map_and_upload_winners_keep_their_admission(self):
        pending = mock(201, condition_set=conditions(JSON_CONDITION))
        mapping = rule({"mapRemote": "http://destination.test"}, exact=False)
        self.publish(pending, mapping)
        flow = self.flow()
        self.addon.map_remote = Mock()
        self.addon.requestheaders(flow)
        self.addon.map_remote.assert_called_once_with(flow, self.addon.saved_rules[1])
        shaping = rule({"simulation": {"mode": "shape", "uploadBytesPerSecond": 1024}}, exact=False)
        self.publish(pending, shaping)
        flow = self.flow()
        self.addon.requestheaders(flow)
        self.assertIn(flow.id, self.addon.simulations)
        self.assertIs(self.addon.simulations[flow.id].phase, WebRulePhase.BUFFERED_HEADERS)
        self.assertIsNone(flow_state(flow).deferred_generation)

    def test_mixed_body_and_header_candidates_keep_compatible_simulation_fallback(self):
        pending = mock(201, condition_set=conditions(JSON_CONDITION))
        fallback = rule({"simulation": {"mode": "offline", "attemptLimit": 1}}, exact=False,
                        condition_set=conditions(HEADER_CONDITION))
        response = rule({"break": ["response"]}, exact=False)
        self.publish(fallback, pending, response)
        flow = self.flow(b'{"operationName":"Other"}')
        self.admit(flow)
        active = self.addon.simulations[flow.id]
        self.assertIs(active.phase, WebRulePhase.DEFERRED_REQUEST)
        self.assertEqual(active.rule.id, fallback["id"])
        self.assertEqual(self.addon.simulation_attempts[fallback["id"]], 1)
        self.assertEqual(set(active.condition_results.values()), {True, False})
        self.assertIsNone(flow_state(flow).early_response_rule)
        self.publish(fallback, pending, response)
        self.assertFalse(active.transport.cancelled)

    def test_hidden_absolute_request_defers_stale_conditional_mock(self):
        self.addon.policy = Policy.parse(dict(revision=1, apps=[], httpsApps=[], httpsDomains=[], system=False, paused=True))
        chosen = mock(201, condition_set=conditions(JSON_CONDITION))
        self.publish(chosen)
        flow = self.flow()
        # The absolute-form path is eligible for mocks, but not header-time Map Remote.
        flow.request.data.authority = HOST.encode()
        self.assertEqual(flow.request.first_line_format, "absolute")
        flow.request.raw_content = None
        self.addon.requestheaders(flow)
        self.assertTrue(flow_state(flow).hidden)
        self.assertIsNotNone(flow_state(flow).deferred_generation)
        self.publish(mock(404))
        flow.request.raw_content = BODY
        self.addon.request(flow)
        self.assertIsNone(flow.response)
        self.assertEqual(self.sent, [])
        self.publish(chosen)
        flow = self.flow()
        flow.request.data.authority = HOST.encode()
        self.admit(flow)
        self.assertEqual(flow.response.status_code, 201)
        self.assertEqual(self.sent, [])

    def development(self, *, localhost):
        app = "bundle:parcel.fixture"
        port = 8787
        self.addon.policy = Policy.parse(dict(revision=1, development=True, localhostHTTPS=False,
                                              localhostPorts={app: port} if localhost else {},
                                              httpsApps=[] if localhost else [app], httpsDomains=[], paused=False, system=False,
                                              apps=[dict(app=app, binding="PARCEL1234", roots=["/Applications/Parcel.app"],
                                                         developmentCode=dict(path="/Applications/Parcel.app/Contents/MacOS/Parcel",
                                                                              cdHash="a" * 40))]))
        self.addon.development_app = lambda _: app
        fields = {"app": app, "localhostPort": port} if localhost else {"app": app}
        url = f"http://localhost:{port}/graphql" if localhost else URL
        return fields, url

    def scoped_rule(self, fields, url, *, condition_set):
        chosen = mock(201, condition_set=condition_set)
        del chosen["scope"]
        chosen.update(fields, match=dict(kind="exact", method="POST", url=url))
        return chosen

    def scoped_flow(self, url, *, localhost, opted_in):
        flow = self.flow()
        flow.request.url = url
        flow.request.host_header = "localhost:8787" if localhost else HOST
        if localhost:
            self.addon.clients[flow.client_conn.id].localhost_port = 8787
        if opted_in:
            flow.request.headers["x-mitten-allow-mock"] = "1"
        return flow

    def test_localhost_json_conditions_keep_opt_in_and_header_latch(self):
        fields, url = self.development(localhost=True)
        chosen = self.scoped_rule(fields, url, condition_set=conditions(JSON_CONDITION))
        self.publish(chosen)
        for opted_in in (False, True):
            with self.subTest(opted_in=opted_in):
                flow = self.scoped_flow(url, localhost=True, opted_in=opted_in)
                self.admit(flow)
                self.assertEqual(flow.response.status_code if flow.response else None, 201 if opted_in else None)
        flow = self.scoped_flow(url, localhost=True, opted_in=True)
        flow.request.raw_content = None
        self.addon.requestheaders(flow)
        self.publish(dict(chosen, conditions=conditions(dict(JSON_CONDITION, value="Changed"))))
        flow.request.raw_content = BODY
        self.addon.request(flow)
        self.assertIsNone(flow.response)
        # Even a header-only selected localhost rule is invalidated when its predicates change.
        chosen = self.scoped_rule(fields, url, condition_set=conditions(HEADER_CONDITION))
        self.publish(chosen)
        flow = self.scoped_flow(url, localhost=True, opted_in=True)
        self.addon.requestheaders(flow)
        self.publish(dict(chosen, conditions=conditions(dict(HEADER_CONDITION, value="Changed"))))
        self.addon.request(flow)
        self.assertIsNone(flow.response)

    def test_development_json_candidate_reserves_body_over_compatible_simulation(self):
        fields, url = self.development(localhost=False)
        chosen = self.scoped_rule(fields, url, condition_set=conditions(JSON_CONDITION))
        fallback = rule({"simulation": {"mode": "offline", "attemptLimit": 1}})
        self.publish(chosen, fallback)
        flow = self.scoped_flow(url, localhost=False, opted_in=True)
        self.admit(flow)
        self.assertEqual(flow.response.status_code, 201)
        self.assertEqual(self.addon.simulation_attempts[fallback["id"]], 0)
        flow = self.scoped_flow(url, localhost=False, opted_in=True)
        flow.request.content = b'{"operationName":"Other"}'
        self.admit(flow)
        self.assertIn(flow.id, self.addon.simulations)
        self.assertEqual(self.addon.simulation_attempts[fallback["id"]], 1)

    def stream(self, version):
        ctx = context()
        HttpLayer(ctx, HTTPMode.regular)
        stream = HttpStream(ctx.fork(), 1)
        list(stream.handle_event(events.Start()))
        request = configure_request(http.HTTPFlow(ctx.client, ctx.server, live=True)).request
        request.http_version = version
        request.host_header = HOST
        self.addon.clients[ctx.client.id] = ClientState()
        hook, = stream.handle_event(RequestHeaders(1, request, False))
        self.assertIsInstance(hook, HttpRequestHeadersHook)
        self.addon.requestheaders(hook.flow)
        self.assertEqual(list(stream.handle_event(events.HookCompleted(hook))), [])
        self.assertEqual(list(stream.handle_event(RequestData(1, BODY))), [])
        done, = stream.handle_event(RequestEndOfMessage(1))
        self.assertIsInstance(done, HttpRequestHook)
        self.addon.request(done.flow)
        admission, = stream.handle_event(events.HookCompleted(done))
        self.assertIsInstance(admission, AdmissionHook)
        return stream, admission

    def test_buffered_transport_faults_admit_before_origin_in_http1_and_http2(self):
        self.addCleanup(install_simulation_transport())
        for mode in ("offline", "drop", "timeout"):
            for version in ("HTTP/1.1", "HTTP/2.0"):
                with self.subTest(mode=mode, version=version):
                    config = dict(mode=mode, **({"timeoutMs": 1} if mode == "timeout" else {}))
                    self.publish(rule({"simulation": config}, condition_set=conditions(JSON_CONDITION)))
                    stream, admission = self.stream(version)
                    hook, = stream.handle_event(events.HookCompleted(admission))
                    self.assertIsInstance(hook, HttpResponseHeadersHook if mode == "offline" else HttpErrorHook)
                    self.assertEqual(stream.flow.request.raw_content, BODY)
                    if mode == "offline":
                        self.assertEqual(stream.flow.response.status_code, 503)
                    commands = list(stream.handle_event(events.HookCompleted(hook)))
                    self.assertFalse(any(isinstance(command, GetHttpConnection) or isinstance(command, SendHttp)
                                         and isinstance(command.event, RequestHeaders) for command in commands))

    def test_buffered_shape_reaches_origin_only_after_admission(self):
        self.addCleanup(install_simulation_transport())
        self.publish(rule({"simulation": {"mode": "shape", "downloadBytesPerSecond": 1024}},
                          condition_set=conditions(JSON_CONDITION)))
        stream, admission = self.stream("HTTP/2.0")
        commands = list(stream.handle_event(events.HookCompleted(admission)))
        pending, = [command for command in commands if isinstance(command, GetHttpConnection)]
        self.assertFalse(stream.flow.request.stream)
        self.assertEqual(stream.flow.request.raw_content, BODY)
        forwarded = list(stream.handle_event(GetHttpConnectionCompleted(pending, (stream.context.server, None))))
        self.assertTrue(any(isinstance(command, SendHttp) and isinstance(command.event, RequestHeaders)
                            for command in forwarded))
        response = http.Response.make(200, b"reply")
        response.http_version = "HTTP/2.0"
        response_head, = stream.handle_event(ResponseHeaders(1, response, end_stream=False))
        self.assertIsInstance(response_head, HttpResponseHeadersHook)
        list(stream.handle_event(events.HookCompleted(response_head)))
        active = self.addon.simulations[stream.flow.id]
        self.assertTrue(stream.flow.response.stream)
        self.assertIn(False, active.transport.lanes)
        self.addon.cancel_simulation(stream.flow.id, abort=True)
        self.assertTrue(active.transport.aborted)

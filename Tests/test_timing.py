"""The optional capture timing fields, including unavailable and ambiguous phases."""
import json
from types import SimpleNamespace
import unittest

from bridge_test_support import Headers, load_bridge, record_sends, with_state

bridge, _ = load_bridge("timing_tests")


class TimingTests(unittest.TestCase):
    def setUp(self):
        self.addon = bridge.Bridge()
        self.events = record_sends(self.addon)
        self.server = SimpleNamespace(transport_protocol="tcp", timestamp_start=12,
                                      timestamp_tcp_setup=13, timestamp_tls_setup=14,
                                      tls=True, via=None, address=("127.0.0.1", 443))

    def flow(self, ident="first", *, start=10, request_end=11, response_start=15, end=16,
             state=None, version="HTTP/1.1"):
        request = SimpleNamespace(timestamp_start=start, timestamp_end=request_end, http_version=version,
                                  first_line_format="relative", host_header="127.0.0.1", scheme="https",
                                  path="/v1/orders", data=SimpleNamespace(method=b"POST"))
        response = SimpleNamespace(timestamp_start=response_start, timestamp_end=end, http_version=version,
                                   status_code=201, reason="Created", headers=Headers(), trailers=None,
                                   raw_content=b'{}', stream=False)
        flow = SimpleNamespace(id=ident, server_conn=self.server, client_conn=SimpleNamespace(id="client"),
                               request=request, response=response)
        return with_state(bridge, flow, **(state or {}))

    def capture(self, flow):
        self.addon.responseheaders(flow)
        self.addon.response(flow)
        kind, event = self.events[-1]
        self.assertEqual(kind, "response")
        return event

    def test_new_tls_and_reuse_have_disjoint_setup(self):
        first = self.capture(self.flow())
        self.assertEqual(first["timing"], dict(requestEnd=11, responseStart=15, responseEnd=16,
                                               connectStart=12, tcpEstablished=13, tlsEstablished=14,
                                               connection="new", upstreamTLS=True))
        self.assertEqual((first["started"], first["ended"]), (10, 16))
        reused = self.capture(self.flow("second", start=20, request_end=21, response_start=22, end=23))
        self.assertEqual(reused["timing"], dict(requestEnd=21, responseStart=22, responseEnd=23,
                                                connection="reused", upstreamTLS=True))

    def test_plain_upstream_is_known_even_if_the_client_url_is_https(self):
        self.server.tls = False
        first = self.capture(self.flow())
        self.assertEqual(first["timing"], dict(requestEnd=11, responseStart=15, responseEnd=16,
                                               connectStart=12, tcpEstablished=13, connection="new", upstreamTLS=False))
        reused = self.capture(self.flow("second", start=20, request_end=21, response_start=22, end=23))
        self.assertEqual(reused["timing"], dict(requestEnd=21, responseStart=22, responseEnd=23,
                                                connection="reused", upstreamTLS=False))

    def test_first_eager_request_does_not_claim_setup(self):
        first = self.capture(self.flow(start=14.5, request_end=14.8))
        self.assertEqual(first["timing"], dict(requestEnd=14.8, responseStart=15, responseEnd=16))
        reused = self.capture(self.flow("second", start=20, request_end=21, response_start=22, end=23))
        self.assertEqual(reused["timing"]["connection"], "reused")

    def test_shared_connection_requires_prior_http_evidence(self):
        first = self.capture(self.flow(version="HTTP/2.0"))
        self.assertNotIn("connection", first["timing"])
        concurrent = self.capture(self.flow("concurrent", start=11, request_end=14, response_start=16,
                                            end=17, version="HTTP/2.0"))
        self.assertNotIn("connection", concurrent["timing"])
        reused = self.capture(self.flow("after", start=20, request_end=21, response_start=22,
                                        end=23, version="HTTP/2.0"))
        self.assertEqual(reused["timing"]["connection"], "reused")

    def test_redial_on_same_server_does_not_inherit_reuse(self):
        self.capture(self.flow())
        self.server.timestamp_start, self.server.timestamp_tcp_setup, self.server.timestamp_tls_setup = 22, 23, 24
        fresh = self.capture(self.flow("redial", start=20, request_end=21, response_start=25, end=26))
        self.assertEqual(fresh["timing"]["connection"], "new")
        self.assertEqual(fresh["timing"]["connectStart"], 22)

    def test_hidden_responses_can_prove_later_reuse_without_capture(self):
        hidden = self.flow(state={"hidden": True})
        self.addon.responseheaders(hidden)
        self.addon.response(hidden)
        self.assertEqual(self.events, [])
        reused = self.capture(self.flow("after", start=20, request_end=21, response_start=22, end=23))
        self.assertEqual(reused["timing"]["connection"], "reused")

    def test_mock_and_offline_do_not_report_or_seed_upstream_timing(self):
        for state in ({"mocked": True}, {"simulation_evidence": {"mode": "offline"}}):
            with self.subTest(state=state):
                mocked = self.capture(self.flow(state=state))
                self.assertNotIn("timing", mocked)
                self.assertFalse(hasattr(self.server, "_mitten_first_http_response"))

    def test_early_upload_end_is_optional_and_can_overlap_response(self):
        for request_end in (None, 18, float("nan"), float("inf"), 9, "11", True, 10 ** 500):
            with self.subTest(request_end=request_end):
                early = self.capture(self.flow(request_end=request_end))
                self.assertNotIn("requestEnd", early["timing"])
        early = self.capture(self.flow(request_end=15.5))
        self.assertEqual(early["timing"]["requestEnd"], 15.5)

    def test_missing_or_reversed_setup_is_unknown_and_invalid_response_is_omitted(self):
        self.server.timestamp_tcp_setup = 11
        reversed_setup = self.capture(self.flow())
        self.assertEqual(reversed_setup["timing"], dict(requestEnd=11, responseStart=15, responseEnd=16))
        self.server.timestamp_tcp_setup = 13
        invalid_headers = self.capture(self.flow(response_start=17))
        self.assertEqual(invalid_headers["timing"], dict(requestEnd=11, responseEnd=16))
        self.assertNotIn("timing", self.capture(self.flow(end=None)))

    def test_optional_timing_yields_to_complete_snapshot(self):
        event = dict(type="response", url="http://127.0.0.1/", response={"headers": [["X-Parcel", "x" * 20]]})
        room = bridge.FRAME_LIMIT - len(json.dumps(event, separators=(",", ":")).encode())
        event["response"]["headers"][0][1] += "x" * room
        framed = bridge.encode_frame(dict(event, timing={"responseEnd": 16}))
        self.assertEqual(len(framed), bridge.FRAME_LIMIT)
        self.assertEqual(json.loads(framed), event)


if __name__ == "__main__":
    unittest.main()

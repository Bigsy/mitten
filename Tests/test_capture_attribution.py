import unittest

from bridge_test_support import load_script

verify = load_script("capture_attribution", "Fixtures/capture-everything/capture_attribution.py").verify
expected_result = load_script("capture_drive", "Fixtures/capture-everything/capture_drive.py").expected_result


class CaptureAttributionTests(unittest.TestCase):
    def test_tunnel_requires_three_way_join(self):
        client = {"marker": "run-0", "status": 200, "localPort": 43210, "ms": 20, "reusedConnection": False}
        origin = [{"event": "open", "conn": 1, "sourcePort": 43211},
                  {"event": "request", "conn": 1, "marker": "run-0"}]
        trace = [{"upstreamLocal": "192.0.2.1:43211", "providerFlowID": "flow", "sessionID": "lease",
                  "type": "tunnel", "state": "closed", "sent": 4, "received": 10}]
        options = dict(prefix="run-", count=1, routing="tunnel", limit_ms=5000, fresh=True)
        self.assertEqual(verify([client], origin, trace, {"flow": (4, 10)}, **options)["lease"], "lease")
        with self.assertRaisesRegex(ValueError, "counters differ"):
            verify([client], origin, trace, {}, **options)
        client["localPort"] = 43211
        with self.assertRaisesRegex(ValueError, "separate app and engine"):
            verify([client], origin, [], {}, **options)
        options["routing"] = "direct"
        self.assertIsNone(verify([client], origin, [], {}, **options)["lease"])

    def test_reset_workload_uses_four_tokens(self):
        self.assertEqual(expected_result(["reset", "marker", "10", "128"]), ("marker", "reset", 10))
        self.assertEqual(expected_result(["reset-delimited", "marker", "2", "8"]),
                         ("marker", "reset-delimited", 2))

import hashlib
import http.server
import io
import json
import threading
import unittest
from contextlib import redirect_stdout

from Fixtures.parcel_network import TransferOrigin, probe


class ParcelTransferTests(unittest.TestCase):
    def test_admission_receipt_and_measured_payloads(self):
        with http.server.ThreadingHTTPServer(("127.0.0.1", 0), TransferOrigin) as server:
            with redirect_stdout(io.StringIO()) as log:
                worker = threading.Thread(target=server.serve_forever, args=(0.01,))
                worker.start()
                try:
                    for control, size in ((False, 524288), (True, 0)):
                        marker = f"r7-{size}"
                        result = probe(server.server_port, marker, size, size + 1, control=control)
                        self.assertEqual(result["status"], 201)
                        self.assertTrue(result["valid"])
                        self.assertEqual(result["bytes"], size + 1)
                        self.assertEqual(len(result["progress"]), size // 262144 + 1)
                    self.assertEqual(probe(server.server_port, "bad marker", 0, 1)["status"], 400)
                finally:
                    server.shutdown()
                    worker.join()
                entries = [json.loads(line) for line in log.getvalue().splitlines()]
        self.assertEqual([e["marker"] for e in entries], ["r7-524288"] * 2 + ["r7-0"] * 2)
        self.assertEqual(entries[0]["path"], "/v1/orders")
        self.assertEqual(entries[1]["sha256"], hashlib.sha256(b"U" * 524288).hexdigest())
        self.assertEqual(len(entries[1]["progress"]), 2)
        self.assertEqual(entries[2]["path"], "/v1/control")
        self.assertEqual(entries[3]["upload"], 0)

import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, redirect_stdout
from email.message import Message
import http.client
import http.server
import io
import json
import os
from pathlib import Path
import subprocess
import ssl
import sys
from tempfile import TemporaryDirectory
import threading
import unittest
from unittest.mock import patch
from uuid import uuid4

from Fixtures import traffic


FIXTURES = Path(traffic.__file__).resolve().parent
sys.path.insert(0, str(FIXTURES))
import parcel_run


class ParcelOriginParsingTests(unittest.TestCase):
    def origin(self, headers, body, path="/v1/orders"):
        origin = object.__new__(traffic.Origin)
        origin.path = path
        origin.headers = Message()
        for name, value in headers:
            origin.headers[name] = value
        origin.rfile = io.BytesIO(body)
        return origin

    def test_bad_framing_and_json_have_responses_without_order_receipts(self):
        valid = b'{"quantity":1}'
        length = ("Content-Length", str(len(valid)))
        # Python 3.14 and later parse more than 100,000 levels, so go well past any version's limit.
        nested = b"[" * 1_000_000 + b"]" * 1_000_000
        cases = [
            ([], valid, 400),
            ([("Content-Length", "-1")], valid, 400),
            ([length, length], valid, 400),
            ([length, ("Transfer-Encoding", "chunked")], valid, 400),
            ([("Content-Length", str(traffic.MAX_ORDER_BYTES + 1))], b"", 413),
            ([("Content-Length", str(len(valid) + 1))], valid, 400),
            ([("Content-Length", "1")], b"{", 400),
            ([("Content-Length", "1")], b"\xff", 400),
            ([("Content-Length", str(len(nested)))], nested, 400),
        ]
        for headers, body, status in cases:
            with self.subTest(headers=headers, body_size=len(body)):
                origin = self.origin(headers, body)
                with patch.object(origin, "reply") as reply, patch.object(origin, "record_order") as record:
                    origin.do_POST()
                    reply.assert_called_once()
                    self.assertEqual(reply.call_args.args[0], status)
                    record.assert_not_called()

    def test_non_finite_numbers_do_not_produce_order_receipts(self):
        for number in (b"Infinity", b"-Infinity", b"NaN", b"1e999"):
            body = b'{"quantity":' + number + b'}'
            origin = self.origin([("Content-Length", str(len(body)))], body)
            with self.subTest(number=number), patch.object(origin, "reply") as reply, patch.object(origin, "record_order") as record:
                origin.do_POST()
                reply.assert_called_once_with(400, {"error": "invalid JSON body"})
                record.assert_not_called()

    def test_early_rejection_does_not_read_past_a_short_upload(self):
        origin = self.origin([("Content-Length", "3")], b"abcnext", path="/v1/orders/early-headers")
        with patch.object(origin, "reply") as reply, redirect_stdout(io.StringIO()):
            origin.do_POST()
        reply.assert_called_once_with(413, {"error": "upload rejected"}, finish_upload=0)
        self.assertEqual(origin.rfile.read(), b"next")


class ParcelRunTests(unittest.TestCase):
    def test_concurrent_origin_requests_write_complete_json_lines(self):
        probe = str(uuid4())
        requests = (
            ("http", "POST", "/v1/orders", b'{"quantity": 1}', {traffic.HEADER: "http-order"}),
            ("https", "POST", "/v1/orders", b'{"quantity": 0}', {traffic.HEADER: "https-order"}),
            ("http", "POST", "/v1/orders/early-headers", b"upload", {traffic.HEADER: "early"}),
            ("https", "GET", "/", None, {"X-Mitten-Probe": probe}),
        )
        writes = []
        flushes = []

        class CapturedOutput(io.StringIO):
            def write(self, line):
                writes.append((line, traffic.STDOUT_LOCK.locked()))
                return super().write(line)

            def flush(self):
                flushes.append(traffic.STDOUT_LOCK.locked())
                super().flush()

        with ExitStack() as resources:
            directory = Path(resources.enter_context(TemporaryDirectory()))
            output = resources.enter_context(redirect_stdout(CapturedOutput()))
            certificate, ports = traffic.origins(resources, directory, traffic.MarkedRunOrigin)
            tls = ssl.create_default_context(cafile=str(certificate))

            def request(entry):
                scheme, method, path, body, headers = entry
                client = (http.client.HTTPSConnection("127.0.0.1", ports[scheme], timeout=5, context=tls)
                          if scheme == "https" else http.client.HTTPConnection("127.0.0.1", ports[scheme], timeout=5))
                with closing(client):
                    client.request(method, path, body=body, headers=headers)
                    with client.getresponse() as response:
                        response.read()
                        return response.status

            with ThreadPoolExecutor(max_workers=len(requests)) as workers:
                self.assertEqual(list(workers.map(request, requests)), [201, 422, 413, 200])

        lines = output.getvalue().splitlines(keepends=True)
        # Unbuffered stdout may block, so hold the lock through each full write and flush.
        self.assertEqual(writes, [(line, True) for line in lines])
        self.assertEqual(flushes, [True] * len(lines))
        self.assertTrue(all(line.endswith("\n") for line in lines))
        receipts = [json.loads(line) for line in lines]
        self.assertCountEqual([row.get("marker", row.get("probe")) for row in receipts],
                              ["http-order", "https-order", "early", probe])

    def test_dual_stack_startup_needs_no_reverse_dns(self):
        with ExitStack() as resources:
            directory = Path(resources.enter_context(TemporaryDirectory()))
            with patch("socket.getfqdn", side_effect=AssertionError("Loopback start waited on DNS")):
                certificate, ports = traffic.origins(resources, directory)
            context = ssl.create_default_context(cafile=str(certificate))
            for host in ("127.0.0.1", "::1"):
                for scheme in ("http", "https"):
                    with self.subTest(host=host, scheme=scheme):
                        client = (http.client.HTTPSConnection(host, ports[scheme], timeout=4, context=context)
                                  if scheme == "https" else http.client.HTTPConnection(host, ports[scheme], timeout=4))
                        try:
                            client.request("GET", "/empty")
                            self.assertEqual(client.getresponse().status, 204)
                        finally:
                            client.close()

    def test_loopback_credential_is_only_in_curl_config_on_stdin(self):
        with TemporaryDirectory() as scratch:
            config = Path(scratch) / "client.json"
            certificate = config.with_name('public "capture" CA.pem')
            certificate.touch()
            origin = "https://127.0.0.1:31016"
            secret = "b" * 64
            config.touch(mode=0o600)
            config.write_text(json.dumps({"version": 1, "proxyHost": "127.0.0.1", "proxyPort": 31017,
                                          "username": "mitten", "password": secret, "origins": [origin],
                                          "captureCA": str(certificate)}))
            argv = ["parcel_run.py", "--client-config", str(config), "--quantity", "1", origin, "unmarked"]
            output = io.StringIO()
            with patch.object(sys, "argv", argv), redirect_stdout(output), patch.object(parcel_run.subprocess, "run") as run:
                run.return_value = subprocess.CompletedProcess([], 0, "201")
                self.assertEqual(parcel_run.main(), 0)
            self.assertEqual(run.call_args.args[0], ["/usr/bin/curl", "--disable", "--config", "-"])
            self.assertEqual(run.call_args.kwargs["env"], {"LC_ALL": "C"})
            self.assertEqual(run.call_args.kwargs["stderr"], subprocess.DEVNULL)
            curl_config = run.call_args.kwargs["input"]
            self.assertIn('proxy = "http://127.0.0.1:31017"\n', curl_config)
            self.assertIn('noproxy = ""\n', curl_config)
            self.assertIn(f'proxy-user = "mitten:{secret}"\n', curl_config)
            self.assertNotIn(traffic.RUN_HEADER, curl_config)
            self.assertNotIn(secret, output.getvalue())

            for wrong_origin, mode in ((origin, 0o644), ("https://127.0.0.1:31018", 0o600)):
                with self.subTest(origin=wrong_origin, mode=mode):
                    config.chmod(mode)
                    with self.assertRaises(ValueError):
                        parcel_run.loopback_settings(config, wrong_origin)

    def test_root_probe_receipt_is_separate_from_orders_and_omits_sensitive_values(self):
        with ExitStack() as resources:
            directory = Path(resources.enter_context(TemporaryDirectory()))
            output = resources.enter_context(redirect_stdout(io.StringIO()))
            cert, ports = traffic.origins(resources, directory, traffic.MarkedRunOrigin)
            marker = str(uuid4()).upper()
            for path, probes in [("/", []), ("/", ["private"]), ("/other", [marker]),
                                 ("/", [marker, marker]), ("/", [marker])]:
                client = http.client.HTTPSConnection("127.0.0.1", ports["https"], timeout=5,
                                                     context=ssl.create_default_context(cafile=str(cert)))
                with closing(client):
                    client.putrequest("GET", path)
                    for probe in probes:
                        client.putheader("X-Mitten-Probe", probe)
                    client.putheader("X-Mitten-Client-Run", "private")
                    client.putheader("Proxy-Authorization", "private")
                    client.endheaders()
                    with client.getresponse() as response:
                        self.assertEqual(response.status, 200)
                        response.read()
            self.assertEqual(json.loads(output.getvalue()), dict(method="GET", path="/", probe=marker, status=200,
                                                                authorization=False, proxyAuthorization=True,
                                                                relayMarker=True))

    def test_direct_curl_uses_origin_ca_with_parcel_receipts(self):
        with ExitStack() as resources:
            directory = Path(resources.enter_context(TemporaryDirectory(prefix='parcel "proof" ')))
            output = resources.enter_context(redirect_stdout(io.StringIO()))
            cert, ports = traffic.origins(resources, directory, traffic.MarkedRunOrigin)
            origin = f"https://127.0.0.1:{ports['https']}"
            run_marker = str(uuid4()).upper()
            for quantity, expected in ((0, 422), (1, 201)):
                proof_id = f"direct-{quantity}"
                result = subprocess.run([
                    sys.executable, "-B", FIXTURES / "parcel_run.py", "--origin-ca", cert,
                    "--run-marker", run_marker, "--quantity", str(quantity), origin, proof_id,
                ], capture_output=True, text=True, check=True, timeout=20,
                    env={**os.environ, "https_proxy": "http://127.0.0.1:1", "CURL_CA_BUNDLE": "/missing"})
                self.assertEqual(json.loads(result.stdout), {"proofID": proof_id, "status": expected, "curlExit": 0})

            receipts = [json.loads(line) for line in output.getvalue().splitlines()]
            self.assertEqual([row["marker"] for row in receipts], ["direct-0", "direct-1"])
            self.assertEqual([row["payload"] for row in receipts], [{"quantity": 0}, {"quantity": 1}])
            self.assertEqual([row["runMarkers"] for row in receipts], [[run_marker], [run_marker]])
            self.assertEqual([row["status"] for row in receipts], [422, 201])
            self.assertFalse(any(row["authorization"] or row["proxyAuthorization"] for row in receipts))

    def test_real_connect_keeps_auth_out_of_the_order_and_preserves_an_ambiguous_exit(self):
        with ExitStack() as resources:
            directory = Path(resources.enter_context(TemporaryDirectory()))
            output = resources.enter_context(redirect_stdout(io.StringIO()))
            certificate, ports = traffic.origins(resources, directory)
            authority = f"127.0.0.1:{ports['https']}"
            origin = f"https://{authority}"
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(certificate, directory / "origin-key.pem")
            token = "a" * 64
            auth = "Basic " + base64.b64encode(f"mitten:{token}".encode()).decode()
            connects = []

            class Parcel(traffic.MarkedRunOrigin):
                def reply(self, status, payload):
                    if self.headers.get(traffic.HEADER) == "dropped":
                        # Parcel took the order, but the client never saw its reply.
                        self.close_connection = True
                    else:
                        super().reply(status, payload)

            class ConnectProxy(http.server.BaseHTTPRequestHandler):
                def log_message(self, *_):
                    pass

                def do_CONNECT(self):
                    self.close_connection = True
                    valid = self.path == authority and self.headers.get("Proxy-Authorization") == auth
                    connects.append(valid)
                    self.send_response_only(200 if valid else 407)
                    self.end_headers()
                    if valid:
                        with tls.wrap_socket(self.connection, server_side=True) as tunnel:
                            Parcel(tunnel, self.client_address, self.server)

            proxy = resources.enter_context(http.server.ThreadingHTTPServer(("127.0.0.1", 0), ConnectProxy))
            threading.Thread(target=proxy.serve_forever, daemon=True).start()
            resources.callback(proxy.shutdown)
            config = directory / "client.json"
            config.touch(mode=0o600)
            config.write_text(json.dumps({"version": 1, "proxyHost": "127.0.0.1", "proxyPort": proxy.server_port,
                                          "username": "mitten", "password": token, "origins": [origin],
                                          "captureCA": str(certificate)}))
            marker = str(uuid4())
            for proof, quantity, status in (("marked", 0, 422), ("dropped", 1, None)):
                result = subprocess.run([
                    sys.executable, "-B", FIXTURES / "parcel_run.py", "--client-config", config,
                    "--run-marker", marker, "--quantity", str(quantity), origin, proof,
                ], capture_output=True, text=True, timeout=20)
                self.assertEqual(json.loads(result.stdout), {"proofID": proof, "status": status, "curlExit": result.returncode})
                self.assertEqual(result.returncode, 0 if status else 52)
                self.assertNotIn(token, result.stdout + result.stderr)

            self.assertEqual(connects, [True, True])
            receipts = [json.loads(line) for line in output.getvalue().splitlines()]
            self.assertEqual([(row["marker"], row["status"]) for row in receipts], [("marked", 422), ("dropped", 201)])
            self.assertEqual([row["runMarkers"] for row in receipts], [[marker], [marker]])
            self.assertFalse(any(row["authorization"] or row["proxyAuthorization"] for row in receipts))

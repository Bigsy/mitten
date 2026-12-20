"""Disposable download connections close cleanly; other origin failures remain fatal and visible."""
from contextlib import ExitStack, redirect_stderr
import errno
import http.client
import io
from pathlib import Path
import ssl
import tempfile
import threading
import types
import unittest
from unittest import mock

import body_origin
from origin_helpers import connect, self_signed, serve, server_context


class BodyOriginTests(unittest.TestCase):
    def bodies(self):
        # Below the pause threshold: these focused checks need neither delays nor large bodies.
        return types.SimpleNamespace(random={3 * body_origin.MiB: b"synthetic download"})

    def test_drip_closes_after_one_complete_response_over_http_and_https(self):
        with tempfile.TemporaryDirectory() as directory:
            cert, key = self_signed(Path(directory), "origin", "IP:127.0.0.1")
            for tls in (False, True):
                with self.subTest(tls=tls), ExitStack() as resources:
                    bodies = self.bodies()
                    server = body_origin.OriginServer(("127.0.0.1", 0), body_origin.origin_handler(bodies, {}))
                    if tls:
                        server.socket = server_context(cert, key).wrap_socket(server.socket, server_side=True)
                    serve(resources, server)
                    peer = resources.enter_context(connect(server.server_port, cert if tls else None))
                    peer.sendall(b"GET /drip HTTP/1.1\r\nHost: localhost\r\n\r\n")
                    response = resources.enter_context(http.client.HTTPResponse(peer))
                    response.begin()
                    self.assertEqual(response.status, 200)
                    self.assertEqual(response.getheader("Connection"), "close")
                    self.assertEqual(response.getheader("Transfer-Encoding"), "chunked")
                    self.assertEqual(response.read(), bodies.random[3 * body_origin.MiB])
                    self.assertEqual(peer.recv(1), b"")

    def test_abandoned_drip_never_reads_a_second_request(self):
        for error in (BrokenPipeError("abandoned"), ConnectionResetError("abandoned"), ssl.SSLEOFError("abandoned")):
            with self.subTest(error=type(error).__name__):
                handler = body_origin.origin_handler(self.bodies(), {})
                # A second request would expose accidental reuse after chunked() fails.
                request = mock.Mock()
                request.makefile.return_value = io.BytesIO(
                    b"GET /drip HTTP/1.1\r\nHost: localhost\r\n\r\n"
                    b"GET /small HTTP/1.1\r\nHost: localhost\r\n\r\n")
                with mock.patch.object(handler, "chunked", side_effect=error) as chunked:
                    handler(request, ("127.0.0.1", 12345), mock.Mock())
                chunked.assert_called_once()
                self.assertEqual(request.sendall.call_count, 0, "a second response was sent after the abort")

    def test_unexpected_handler_errors_still_print_and_fail_teardown(self):
        cases = (
            ("/drip", OSError(errno.EIO, "synthetic fixture write failure")),
            ("/small", BrokenPipeError("unexpected normal response disconnect")),
            ("/small", ConnectionResetError("unexpected normal response reset")),
            ("/small", ssl.SSLEOFError("unexpected normal response EOF")),
        )
        for path, error in cases:
            with self.subTest(path=path, error=type(error).__name__), ExitStack() as resources:
                handler = body_origin.origin_handler(self.bodies(), {})
                method = "chunked" if path == "/drip" else "fixed"
                resources.enter_context(mock.patch.object(handler, method, side_effect=error))
                server = body_origin.OriginServer(("127.0.0.1", 0), handler)
                diagnosed = threading.Event()
                original = server.handle_error

                def handle_error(*args):
                    try:
                        original(*args)
                    finally:
                        diagnosed.set()

                server.handle_error = handle_error
                output = io.StringIO()
                with redirect_stderr(output):
                    # Keep the expected server_close assertion inside assertRaises, after joins.
                    with self.assertRaisesRegex(AssertionError, "Origin handler failures"):
                        with ExitStack() as serving:
                            serve(serving, server)
                            peer = serving.enter_context(connect(server.server_port))
                            peer.sendall(f"GET {path} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode())
                            self.assertTrue(diagnosed.wait(5), "origin did not report the injected failure")
                self.assertIn("Traceback (most recent call last)", output.getvalue())
                self.assertIn(f"{type(error).__name__}: {error}", output.getvalue())
                self.assertEqual(server.errors, [f"{type(error).__name__}: {error}"])


if __name__ == "__main__":
    unittest.main()

from contextlib import redirect_stderr
import io
import socket
import sys
import unittest
from unittest.mock import Mock, patch

from bridge_test_support import load_script

FIXTURES = "Fixtures/capture-everything/"
with patch.dict(sys.modules, {"h2": None, "aioquic": None}):
    capture = load_script("capture_origin", FIXTURES + "capture_origin.py")
    h2 = load_script("h2_origin", FIXTURES + "h2_origin.py")
    h3 = load_script("h3_origin", FIXTURES + "h3_origin.py")

ADDRESS_CASES = (
    (None, "127.0.0.1"),
    ("127.0.0.2", "127.0.0.2"),
    ("192.0.2.42", "192.0.2.42"),
    ("::1", "::1"),
    ("2001:0db8:0:0:0:0:0:42", "2001:db8::42"),
)


class CaptureOriginAddressTests(unittest.TestCase):
    def test_unsafe_addresses_fail_before_starting_a_fixture(self):
        commands = (
            (capture, ["serve"], "--bind", "serve"),
            (capture, ["certs"], "--address", "certs"),
            (h2, [], "--bind", "main"),
            (h3, [], "--bind", "main"),
        )
        invalid = (
            "", " \t", "*", "localhost", "127.1", "127.0.0.1:8443", "127.0.0.1/8",
            "[::1]", "999.0.0.1", "0.0.0.0", "0", "0x0", "0.0.0", "00.0.0.0",
            "::", "0:0:0:0:0:0:0:0", "::0.0.0.0", "::ffff:0.0.0.0", "::FFFF:0:0", "::%en0",
            "fe80::1%en0", "255.255.255.255", "::ffff:255.255.255.255", "224.0.0.1", "ff02::1",
        )
        for module, subcommand, option, target in commands:
            for address in invalid:
                with self.subTest(module=module.__name__, option=option, address=address):
                    stderr = io.StringIO()
                    with patch.object(module, target, new_callable=Mock) as operation, redirect_stderr(stderr):
                        with self.assertRaises(SystemExit) as failure:
                            module.cli([*subcommand, "--dir", "unused", option, address])
                    self.assertEqual(failure.exception.code, 2)
                    self.assertIn(f"argument {option}: expected a concrete", stderr.getvalue())
                    operation.assert_not_called()

    def test_tls_origin_and_certs_receive_concrete_addresses(self):
        for address, expected in ADDRESS_CASES:
            with self.subTest(address=address):
                with patch.object(capture, "serve") as serve, patch.object(capture, "certs") as certs:
                    bind = ["--bind", address] if address is not None else []
                    capture.cli(["serve", "--dir", "unused", *bind])
                    san = ["--address", address] if address is not None else []
                    capture.cli(["certs", "--dir", "unused", *san])
                self.assertEqual(serve.call_args.args[1], expected)
                certs.assert_called_once_with("unused", expected)

    def test_http2_and_http3_receive_concrete_addresses_without_optional_imports(self):
        for origin in (h2, h3):
            for address, expected in ADDRESS_CASES:
                with self.subTest(origin=origin.__name__, address=address):
                    with patch.object(origin, "main", new_callable=Mock) as main, patch.object(origin.asyncio, "run"):
                        bind = ["--bind", address] if address is not None else []
                        origin.cli(["--dir", "unused", *bind])
                    self.assertEqual(main.call_args.args[0].bind, expected)

    def test_tls_server_chooses_the_address_family_before_creating_a_socket(self):
        for address, family in (("127.0.0.1", socket.AF_INET), ("::1", socket.AF_INET6)):
            with self.subTest(address=address):
                with patch.object(capture.http.server.ThreadingHTTPServer, "__init__", return_value=None):
                    server = capture.Server((address, 8443), None, None, "notify")
                self.assertEqual(server.address_family, family)

"""Synthetic early-final responses keep TCP reset and bounded cleanup distinct."""

from contextlib import contextmanager
import hashlib
import io
from pathlib import Path
import socket
import sys
import threading
import time
import unittest
from unittest.mock import Mock, patch

if __package__:
    from .bridge_test_support import load_script
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import load_script

wire = load_script("upload_size_wire", "Fixtures/local-project-upload-size/wire.py")


@contextmanager
def origin():
    with wire.Origin(restrict_receive=True) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.release.set()
            server.shutdown()
            thread.join(2)


def wait_receipt(server, marker):
    deadline = time.monotonic() + 2
    while marker not in server.receipts and time.monotonic() < deadline:
        time.sleep(0.005)
    return server.receipts[marker]


class EarlyResponseTests(unittest.TestCase):
    def send_prefix(self, client, marker):
        client.sendall((f"POST {marker} HTTP/1.1\r\nHost: localhost\r\n"
                        f"Content-Length: {wire.MIB}\r\nContent-Type: application/octet-stream\r\n\r\n").encode())
        client.sendall(wire.CHUNK[:1024])

    def test_final_response_precedes_cleanup_and_hashes_all_partial_bytes(self):
        with origin() as server, socket.create_connection(server.server_address, timeout=2) as client:
            self.send_prefix(client, "/early-413")
            self.assertEqual(wire.Trial.read(client, "POST", 413), (0, hashlib.sha256(b"").hexdigest()))
            self.assertEqual(client.recv(1), b"")  # Origin's write half is closed.
            self.assertNotIn("/early-413", server.receipts)  # Still holding the read half.
            client.sendall(wire.CHUNK[1024:8192])
            client.shutdown(socket.SHUT_WR)
            server.release.set()
            remaining, checksum = wait_receipt(server, "/early-413")
            self.assertEqual((remaining, checksum), (wire.MIB - 8192, wire.digest(8192)))
            self.assertEqual(server.early_close, {"/early-413": "eof"})
            self.assertEqual(server.arrivals["/early-413"], 1)

    def test_missing_ack_is_bounded_and_is_not_clean_eof(self):
        with patch.object(wire, "EARLY_ACK_TIMEOUT", 0.02):
            with origin() as server, socket.create_connection(server.server_address, timeout=2) as client:
                self.send_prefix(client, "/early-413")
                wire.Trial.read(client, "POST", 413)
                wait_receipt(server, "/early-413")
                self.assertEqual(server.early_close, {"/early-413": "ack-timeout"})

    def test_502_is_never_accepted_as_a_clean_413(self):
        client, peer = socket.socketpair()
        with client, peer:
            peer.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
            with self.assertRaisesRegex(AssertionError, "502, 413"):
                wire.Trial.read(client, "POST", 413)

    def test_abortive_origin_sends_no_final_response(self):
        with origin() as server, socket.create_connection(server.server_address, timeout=2) as client:
            self.send_prefix(client, "/abortive-reset")
            try:
                data = client.recv(1)
            except ConnectionResetError:
                data = b""
            self.assertEqual(data, b"")
            remaining, checksum = wait_receipt(server, "/abortive-reset")
            self.assertEqual(checksum, wire.digest(wire.MIB - remaining))
            self.assertNotIn("/abortive-reset", server.early_close)


class DrainTests(unittest.TestCase):
    def test_drain_counts_and_hashes_bytes_until_eof(self):
        value = hashlib.sha256()
        remaining, outcome = wire.drain_early_close(Mock(), io.BytesIO(b"abc"), 8, value)
        self.assertEqual((remaining, outcome, value.hexdigest()), (5, "eof", hashlib.sha256(b"abc").hexdigest()))

    def test_reset_and_timeout_do_not_count_as_eof(self):
        for effect, expected in ((ConnectionResetError(), "reset"), (TimeoutError(), "drain-timeout")):
            with self.subTest(expected=expected):
                reader = Mock()
                reader.read1.side_effect = effect
                self.assertEqual(wire.drain_early_close(Mock(), reader, 2, hashlib.sha256()), (2, expected))

    def test_excess_body_hashes_every_observed_byte_and_counts_overrun(self):
        value = hashlib.sha256(b"prefix")
        remaining, outcome = wire.drain_early_close(Mock(), io.BytesIO(b"abc"), 2, value)
        self.assertEqual((remaining, outcome), (-1, "excess-body"))
        self.assertEqual(value.hexdigest(), hashlib.sha256(b"prefixabc").hexdigest())
        self.assertEqual(2 - remaining, 3)  # Two framed bytes and one excess byte read.

    def test_continuous_trickle_cannot_extend_total_drain_deadline(self):
        connection, reader = Mock(), Mock()
        reader.read1.return_value = b"a"
        with patch.object(wire.time, "monotonic", side_effect=[10, 10, 11, 12]):
            self.assertEqual(wire.drain_early_close(connection, reader, 10, hashlib.sha256()), (8, "drain-timeout"))
        self.assertEqual([call.args[0] for call in connection.settimeout.call_args_list], [2, 1])
        self.assertEqual(reader.read1.call_count, 2)


if __name__ == "__main__":
    unittest.main()

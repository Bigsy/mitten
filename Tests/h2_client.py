"""A minimal HTTP/2 client for the wire fixtures, with no dependency outside the standard library."""
import json
import socket
import ssl
import struct
import time


class H2:
    """A minimal HTTP/2 client: requests, stream resets and a receive window the test controls.

    It reads only when the test pumps it, so one thread uses the TLS socket. Response headers are
    not decoded; a stream records whether headers arrived, its body bytes, its end and any reset.
    """

    def __init__(self, port, ca, window=65535):
        context = ssl.create_default_context(cafile=ca)
        context.set_alpn_protocols(["h2"])
        self.sock = context.wrap_socket(socket.create_connection(("127.0.0.1", port), timeout=8),
                                        server_hostname="127.0.0.1")
        assert self.sock.selected_alpn_protocol() == "h2", self.sock.selected_alpn_protocol()
        self.port = port
        self.buffer = b""
        self.streams = {}
        self.next_id = 1
        # SETTINGS: no server push, and the initial stream receive window.
        settings = struct.pack(">HI", 0x2, 0) + struct.pack(">HI", 0x4, window)
        self.sock.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + self.frame(0x4, 0, 0, settings))

    @staticmethod
    def frame(kind, flags, stream, payload):
        return len(payload).to_bytes(3, "big") + bytes([kind, flags]) + stream.to_bytes(4, "big") + payload

    @staticmethod
    def hpack(headers):
        def integer(value):
            if value < 127:
                return bytes([value])
            encoded, value = bytearray([127]), value - 127
            while value >= 128:
                encoded.append(value & 0x7F | 0x80)
                value >>= 7
            return bytes(encoded + bytes([value]))
        # Literal header fields without indexing, new names, no Huffman coding.
        return b"".join(b"\0" + integer(len(name)) + name + integer(len(value)) + value for name, value in headers)

    def request(self, path, marker, probe=False):
        stream, self.next_id = self.next_id, self.next_id + 2
        self.streams[stream] = dict(headers=False, data=bytearray(), ended=False, reset=None)
        body = b'{"quantity":0}'
        headers = [(b":method", b"POST"), (b":scheme", b"https"), (b":path", path.encode()),
                   (b":authority", f"127.0.0.1:{self.port}".encode()), (b"content-type", b"application/json"),
                   (b"content-length", str(len(body)).encode()), (b"x-mitten-test", marker.encode()),
                   (b"x-mitten-allow-mock", b"1")] + ([(b"x-mitten-probe", b"streams")] if probe else [])
        self.sock.sendall(self.frame(0x1, 0x4, stream, self.hpack(headers)) + self.frame(0x0, 0x1, stream, body))
        return stream

    def reset(self, stream):
        self.sock.sendall(self.frame(0x3, 0, stream, (0x8).to_bytes(4, "big")))  # CANCEL

    def open_window(self, stream, increment=65535):
        self.sock.sendall(self.frame(0x8, 0, stream, increment.to_bytes(4, "big")))

    def pump(self, predicate, timeout=6):
        deadline = time.monotonic() + timeout
        while not predicate():
            remaining = deadline - time.monotonic()
            assert remaining > 0, f"HTTP/2 stream state: {self.streams}"
            self.sock.settimeout(remaining)
            chunk = self.sock.recv(65536)
            assert chunk, "The proxy closed the HTTP/2 connection"
            self.buffer += chunk
            while len(self.buffer) >= 9 and len(self.buffer) >= 9 + int.from_bytes(self.buffer[:3], "big"):
                length = int.from_bytes(self.buffer[:3], "big")
                kind, flags = self.buffer[3], self.buffer[4]
                stream = int.from_bytes(self.buffer[5:9], "big") & 0x7FFFFFFF
                payload, self.buffer = self.buffer[9:9 + length], self.buffer[9 + length:]
                self.handle(kind, flags, stream, payload)

    def handle(self, kind, flags, stream, payload):
        if kind == 0x4 and not flags & 0x1:
            self.sock.sendall(self.frame(0x4, 0x1, 0, b""))
        elif kind == 0x6 and not flags & 0x1:
            self.sock.sendall(self.frame(0x6, 0x1, 0, payload))
        state = self.streams.get(stream)
        if state is None:
            return
        if kind == 0x0:
            if flags & 0x8:
                payload = payload[1:len(payload) - payload[0]]
            state["data"] += payload
        elif kind == 0x1:
            state["headers"] = True
        elif kind == 0x3:
            state["reset"] = int.from_bytes(payload[:4], "big")
        if kind in (0x0, 0x1) and flags & 0x1:
            state["ended"] = True

    def body(self, stream):
        self.pump(lambda: self.streams[stream]["ended"] or self.streams[stream]["reset"] is not None)
        assert self.streams[stream]["ended"], self.streams[stream]
        return json.loads(self.streams[stream]["data"])

    def close(self):
        self.sock.close()

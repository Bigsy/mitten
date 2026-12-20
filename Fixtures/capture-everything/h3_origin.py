#!/usr/bin/env python3
"""HTTP/3 origin for capture everything's QUIC checks.

It serves HTTPS on TCP 443 with Alt-Svc: h3=":443", and HTTP/3 on UDP 443, with
the certificate from capture_origin.py certs. It writes JSON lines: every QUIC connection (its source port)
and every request with its protocol (h1 or h3) and marker. A positive control first shows a client really
using HTTP/3 here (the log has h3 requests); then an app with HTTPS enabled must show none, because its UDP
443 is closed and it falls back to TCP. Needs aioquic (pip install aioquic in a virtual environment).

  python h3_origin.py --dir DIR [--bind IP] [--port 443] [--log PATH]
"""
import argparse
import asyncio
import json
import os
import ssl
import threading
import time
import urllib.parse

from origin_address import LOOPBACK, origin_ip

LOCK = threading.Lock()


class Log:
    def __init__(self, path):
        self.handle = open(path, "a")

    def write(self, **record):
        record.setdefault("time", round(time.time(), 4))
        with LOCK:
            self.handle.write(json.dumps(record) + "\n")
            self.handle.flush()


def marker_of(path):
    query = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)
    return query.get("marker", [""])[0][:128]


def h3_protocol(log, alt_svc):
    from aioquic.asyncio import QuicConnectionProtocol
    from aioquic.h3.connection import H3_ALPN, H3Connection
    from aioquic.h3.events import HeadersReceived
    from aioquic.quic.events import HandshakeCompleted, ProtocolNegotiated, QuicEvent

    class H3Protocol(QuicConnectionProtocol):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.http = None
            self.peer = None

        def quic_event_received(self, event: QuicEvent):
            if isinstance(event, ProtocolNegotiated) and event.alpn_protocol in H3_ALPN:
                self.http = H3Connection(self._quic)
            if isinstance(event, HandshakeCompleted):
                address = self._quic._network_paths[0].addr if self._quic._network_paths else None
                self.peer = address
                log.write(event="quic", peer=address[0] if address else None,
                          sourcePort=address[1] if address else None, alpn=event.alpn_protocol)
            if self.http is None:
                return
            for http_event in self.http.handle_event(event):
                if isinstance(http_event, HeadersReceived):
                    headers = {name.decode(): value.decode(errors="replace") for name, value in http_event.headers}
                    path = headers.get(":path", "/")
                    log.write(event="request", protocol="h3", marker=marker_of(path), path=path,
                              authority=headers.get(":authority"),
                              sourcePort=self.peer[1] if self.peer else None)
                    body = json.dumps({"protocol": "h3", "marker": marker_of(path)}).encode()
                    self.http.send_headers(http_event.stream_id, [
                        (b":status", b"200"), (b"content-type", b"application/json"),
                        (b"content-length", str(len(body)).encode()), (b"alt-svc", alt_svc.encode())])
                    self.http.send_data(http_event.stream_id, body, end_stream=True)
            self.transmit()

    return H3Protocol


async def https(bind, port, context, log, alt_svc):
    """HTTP/1.1 over TLS on TCP, advertising HTTP/3."""

    async def handle(reader, writer):
        peer = writer.get_extra_info("peername")
        try:
            while True:
                head = await reader.readuntil(b"\r\n\r\n")
                line = head.split(b"\r\n", 1)[0].decode(errors="replace")
                path = line.split(" ")[1] if " " in line else "/"
                fields = dict(item.split(": ", 1) for item in head.decode(errors="replace").split("\r\n")[1:] if ": " in item)
                length = int(fields.get("Content-Length", "0") or 0)
                if length:
                    await reader.readexactly(length)
                log.write(event="request", protocol="h1", marker=marker_of(path), path=path, authority=fields.get("Host"),
                          sourcePort=peer[1] if peer else None)
                body = json.dumps({"protocol": "h1", "marker": marker_of(path)}).encode()
                writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
                             + str(len(body)).encode() + b"\r\nAlt-Svc: " + alt_svc.encode() + b"\r\n\r\n" + body)
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError, ssl.SSLError):
            pass
        finally:
            writer.close()

    server = await asyncio.start_server(handle, bind, port, ssl=context)
    return server


async def main(arguments):
    from aioquic.asyncio import serve
    from aioquic.h3.connection import H3_ALPN
    from aioquic.quic.configuration import QuicConfiguration

    directory = arguments.dir
    log = Log(arguments.log or os.path.join(directory, "h3.log"))
    alt_svc = f'h3=":{arguments.port}"; ma=3600'
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(os.path.join(directory, "origin.pem"), os.path.join(directory, "origin.key"))
    tls.set_alpn_protocols(["http/1.1"])
    configuration = QuicConfiguration(is_client=False, alpn_protocols=H3_ALPN, max_datagram_frame_size=65536)
    configuration.load_cert_chain(os.path.join(directory, "origin.pem"), os.path.join(directory, "origin.key"))
    await serve(arguments.bind, arguments.port, configuration=configuration, create_protocol=h3_protocol(log, alt_svc))
    await https(arguments.bind, arguments.port, tls, log, alt_svc)
    print(f"serving HTTP/3 on udp {arguments.bind}:{arguments.port} and HTTPS with Alt-Svc on tcp", flush=True)
    await asyncio.Future()


def cli(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dir", required=True)
    parser.add_argument("--bind", default=LOOPBACK, type=origin_ip, metavar="IP",
                        help="listener IP literal (default: %(default)s)")
    parser.add_argument("--port", type=int, default=443)
    parser.add_argument("--log")
    asyncio.run(main(parser.parse_args(argv)))


if __name__ == "__main__":
    cli()

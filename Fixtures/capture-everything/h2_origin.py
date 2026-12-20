#!/usr/bin/env python3
"""HTTP/2 origin for capture everything's domain-scope checks.

Serves origin.mitten.test and second.mitten.test from one address and one certificate (capture_origin.py
certs), negotiating h2, so a conforming client can coalesce both names onto one connection when nothing
stops it. It logs each connection (source port, SNI, ALPN) and each stream as soon as its headers arrive
(connection ID, :authority, method, path, marker), then answers 200 with a small JSON body. Needs the h2
package (pip install h2 in a virtual environment).

  python h2_origin.py --dir DIR [--bind IP] --port 8443 [--log PATH]
"""
import argparse
import asyncio
import itertools
import json
import os
import ssl
import time
import urllib.parse

from origin_address import LOOPBACK, origin_ip

CONNECTIONS = itertools.count(1)


def marker_of(path):
    return urllib.parse.parse_qs(urllib.parse.urlsplit(path).query).get("marker", [""])[0][:128]


async def main(arguments):
    import h2.config
    import h2.connection
    import h2.events

    log = open(arguments.log or os.path.join(arguments.dir, "h2.log"), "a")

    def write(**record):
        record.setdefault("time", round(time.time(), 4))
        log.write(json.dumps(record) + "\n")
        log.flush()

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(os.path.join(arguments.dir, "origin.pem"), os.path.join(arguments.dir, "origin.key"))
    context.set_alpn_protocols(["h2"])

    def remember(sock, name, _context):
        sock.mitten_sni = name

    context.sni_callback = remember

    async def handle(reader, writer):
        ident = next(CONNECTIONS)
        peer = writer.get_extra_info("peername")
        tls = writer.get_extra_info("ssl_object")
        write(event="open", conn=ident, peer=peer[0] if peer else None, sourcePort=peer[1] if peer else None,
              sni=getattr(tls, "mitten_sni", None) if tls else None, alpn=tls.selected_alpn_protocol() if tls else None)
        connection = h2.connection.H2Connection(h2.config.H2Configuration(client_side=False))
        connection.initiate_connection()
        writer.write(connection.data_to_send())
        try:
            while data := await reader.read(65536):
                for event in connection.receive_data(data):
                    if isinstance(event, h2.events.RequestReceived):
                        headers = {name.decode(): value.decode(errors="replace") for name, value in event.headers}
                        path = headers.get(":path", "/")
                        write(event="headers", conn=ident, stream=event.stream_id, authority=headers.get(":authority"),
                              method=headers.get(":method"), path=path, marker=marker_of(path))
                        body = json.dumps({"authority": headers.get(":authority"), "marker": marker_of(path)}).encode()
                        connection.send_headers(event.stream_id, [(":status", "200"), ("content-type", "application/json"),
                                                                  ("content-length", str(len(body)))])
                        connection.send_data(event.stream_id, body, end_stream=True)
                    elif isinstance(event, h2.events.DataReceived):
                        connection.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                    elif isinstance(event, h2.events.StreamReset):
                        write(event="reset", conn=ident, stream=event.stream_id, code=int(event.error_code))
                writer.write(connection.data_to_send())
                await writer.drain()
        except (ConnectionError, ssl.SSLError, h2.exceptions.ProtocolError) as error:
            write(event="error", conn=ident, error=str(error)[:200])
        finally:
            write(event="close", conn=ident, sourcePort=peer[1] if peer else None)
            writer.close()

    server = await asyncio.start_server(handle, arguments.bind, arguments.port, ssl=context)
    print(f"serving HTTP/2 on {arguments.bind}:{arguments.port}", flush=True)
    async with server:
        await server.serve_forever()


def cli(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dir", required=True)
    parser.add_argument("--bind", default=LOOPBACK, type=origin_ip, metavar="IP",
                        help="listener IP literal (default: %(default)s)")
    parser.add_argument("--port", type=int, default=8443)
    parser.add_argument("--log")
    asyncio.run(main(parser.parse_args(argv)))


if __name__ == "__main__":
    cli()

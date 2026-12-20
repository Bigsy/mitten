#!/usr/bin/env python3
"""Exercise the production Local Project mode of the pinned Mitten event bridge."""

import argparse
import base64
from contextlib import ExitStack, contextmanager, suppress
import json
from pathlib import Path
import secrets
import socket
import ssl
import sys

from body_origin import SpoolReader
from origin_helpers import assert_clean_log, fixture_root
from project_wire import (BIG, BINARY_REPLY, FORM_REPLY, HOST, ProxyEngine, close_promptly, response, run_origin, send,
                          tls_origin)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Fixtures/orbstack-clojure"))
from project_client import BINARY_PATTERN, BINARY_TYPE, FORM_TYPE
from harness import certificates, safe_output

BODY_METHODS = ("POST", "PUT", "PATCH")
BODY_LIMIT = 65_536
JSON_TYPE = 'Content-Type: Application/JSON; Charset="UTF-8"'
JSON_PREFIX = '{ "name" : "café ☕", "value" : "'.encode()
JSON_SUFFIX = b'" }\n'
JSON_AT_LIMIT = JSON_PREFIX + b"x" * (BODY_LIMIT - len(JSON_PREFIX) - len(JSON_SUFFIX)) + JSON_SUFFIX
EDN_TYPES = ("Content-Type: application/edn", "Content-Type: application/edn; charset=utf-8",
             'Content-Type: Application/EDN; Charset = "UTF-8"')
EDN_PREFIX = '; literal EDN\n{:name #mitten/item "café ☕"  :value "'.encode()
EDN_SUFFIX = b'"}\n'
EDN_AT_LIMIT = EDN_PREFIX + b"x" * (BODY_LIMIT - len(EDN_PREFIX) - len(EDN_SUFFIX)) + EDN_SUFFIX
FORM_TYPES = (f"Content-Type: {FORM_TYPE}", f"Content-Type: {FORM_TYPE}; charset=utf-8",
              'Content-Type: Application/X-WWW-Form-Urlencoded; Charset = "UTF-8"')
FORM_PREFIX = b"item=caf%C3%A9+%E2%98%95&item=&escaped=%2B%26&item=again&padding="
FORM_AT_LIMIT = FORM_PREFIX + b"x" * (BODY_LIMIT - len(FORM_PREFIX))
BINARY_TYPES = (f"Content-Type: {BINARY_TYPE}", "Content-Type: Application/Octet-Stream", f"Content-Type: {BINARY_TYPE}")
BINARY_AT_LIMIT = BINARY_PATTERN * 4096
APP_AUTH = "Bearer synthetic-wire-authorization"
# Each body method at the body limit, in each media type a project upload accepts.
UPLOAD_CASES = [(method, method.lower(), JSON_TYPE, JSON_AT_LIMIT) for method in BODY_METHODS]
UPLOAD_CASES += [(method, f"edn-{method.lower()}", content_type, EDN_AT_LIMIT)
                 for method, content_type in zip(BODY_METHODS, EDN_TYPES)]
UPLOAD_CASES += [(method, f"form-{method.lower()}", content_type, FORM_AT_LIMIT)
                 for method, content_type in zip(BODY_METHODS, FORM_TYPES)]
UPLOAD_CASES += [(method, f"binary-{method.lower()}", content_type, BINARY_AT_LIMIT)
                 for method, content_type in zip(BODY_METHODS, BINARY_TYPES)]


class ProjectWire:
    """One Local Project session in front of three loopback origins, checked in stages that share it."""

    def __init__(self, resources, executable, default_ports):
        self.default_ports = default_ports
        scratch = fixture_root(resources, "mitten-project.")
        self.certs = certs = scratch / "certificates"
        certs.mkdir()
        certificates(certs, HOST)
        self.origin = run_origin(resources, 80 if default_ports else 0)
        if default_ports:
            self.secure = run_origin(resources, 443, tls_origin(certs, "valid"))
        else:
            # The pinned runtime has a DNS-specific protocol branch at this port.
            try:
                self.secure = run_origin(resources, 5353, tls_origin(certs, "valid"))
            except OSError:
                self.secure = run_origin(resources, tls=tls_origin(certs, "valid"))
        self.other = run_origin(resources)
        self.http_port, self.https_port = self.origin.server_port, self.secure.server_port
        self.http_host, self.https_host = f"{HOST}:{self.http_port}", f"{HOST}:{self.https_port}"
        self.alternate = f"{HOST}:{self.other.server_port}"
        self.token = secrets.token_hex(32)
        self.auth = "Proxy-Authorization: Basic " + base64.b64encode(f"mitten:{self.token}".encode()).decode()
        self.engine = resources.enter_context(ProxyEngine(
            executable, scratch, {"http": self.http_port, "https": self.https_port}, self.token, certs / "origin-ca.crt"))
        self.app, self.spool, self.key, self.ca = self.engine.app, self.engine.spool, self.engine.key, self.engine.ca
        self.reader = resources.enter_context(SpoolReader(executable))
        self.deletes = set()

    def connect(self):
        return self.engine.connect()

    def encrypted(self, connection, cafile=None, sni=HOST):
        return self.engine.encrypted(connection, cafile, sni)

    def command(self, ident, kind, expected=True):
        self.engine.command(ident, kind, expected)

    def tunnel(self, connection):
        send(connection, "CONNECT", self.https_host, self.https_host, self.auth)
        assert response(connection, "CONNECT")[0] == 200

    @contextmanager
    def no_admission(self):
        app, servers = self.app, (self.origin, self.secure, self.other)
        before = [(len(server.peers), len(server.requests)) for server in servers]
        previous = len(app.events)
        yield
        self.command(f"denial-{previous}", "ping")
        assert before == [(len(server.peers), len(server.requests)) for server in servers]
        unexpected = [event for event in app.events[previous:] if event["type"] in {
            "request", "response", "error", "preview", "stored", "tunnel",
        } or event.get("category") in {"requestAdmitted", "dial", "upstream"}]
        assert not unexpected, [event["type"] for event in unexpected]

    def bodyless_delete(self, connection, server, scheme, marker, host, *fields):
        app, spool, deletes = self.app, self.spool, self.deletes
        path = f"/{marker}?source=wire"
        url = f"{scheme}://{host}{path}"
        send(connection, "DELETE", url if scheme == "http" else path, host, *fields)
        assert response(connection, "DELETE") == (200, path.encode())
        receipts = [item for item in server.requests if item[0] == path]
        assert len(receipts) == 1 and receipts[0][2:] == (False, "DELETE"), receipts
        flow_id = app.flow(path)
        app.stored(flow_id, "response")
        requests = [event for event in app.events if event["type"] == "request" and event.get("url") == url]
        assert {event["flowID"] for event in requests} == {flow_id}
        assert {event["method"] for event in requests} == {"DELETE"}
        bodies = [event["request"]["body"] for event in app.events if event["type"] == "request"
                  and event["flowID"] == flow_id and "body" in event.get("request", {})]
        assert any(body["kind"] == "empty" and body["byteCount"] == 0 for body in bodies), bodies
        assert not any(body["flowID"] == flow_id and body["side"] == "request"
                       for event in app.events if event["type"] == "stored" for body in event["bodies"])
        assert not (spool / f"{flow_id}.request").exists()
        self.deletes.add(path[1:])

    def paced_upload(self, connection, server, method, target, host, marker, content_type, body, *fields, text=True):
        app, token, spool, key, reader = self.app, self.token, self.spool, self.key, self.reader
        no_admission = self.no_admission
        media = content_type.removeprefix("Content-Type: ")
        mime = media.split(";", 1)[0].lower()
        is_form = mime == FORM_TYPE
        is_binary = mime == BINARY_TYPE
        if is_form:
            fields += (f"Authorization: {APP_AUTH}",)
        server.upload_headers.clear()
        records = set(spool.iterdir()) if is_binary else None
        with no_admission():
            send(connection, method, target, host, content_type, f"Content-Length: {len(body)}", *fields)
            connection.sendall(body[:-1])
            assert not server.upload_headers.wait(0.25), f"Origin received {method} headers before the last request byte"
        if is_binary:
            assert set(spool.iterdir()) == records, marker
        connection.sendall(body[-1:])
        assert response(connection) == (200, FORM_REPLY if is_form else BINARY_REPLY if is_binary else body)
        requests = [item for item in server.requests if item[0] == marker]
        assert len(requests) == 1 and requests[0][2:] == (False, method, media), requests
        flow_id = app.flow(marker)
        methods = [event["method"] for event in app.events if event["type"] == "request"
                   and event.get("url", "").endswith(marker)]
        assert methods == [method], methods
        event = app.wait(lambda event: event["type"] == "request" and event["flowID"] == flow_id
                         and "body" in event.get("request", {}))
        preview = event["request"]["body"]
        assert preview["mime"] == mime and preview["byteCount"] == len(body)
        if text and not is_binary:
            assert preview["kind"] == "text" and preview["replayUTF8"] and not preview["truncated"]
            assert preview["text"].encode() == body
        else:
            assert preview["kind"] == "binary" and "text" not in preview and not preview.get("replayUTF8")
        self.engine.stored_upload(flow_id, "request")
        self.engine.stored_upload(flow_id, "response")
        assert reader.read(spool / f"{flow_id}.request", key) == body
        if is_form:
            receipts = [(headers, authorization, data) for path, headers, authorization, data in server.form_receipts
                        if path == marker]
            assert len(receipts) == 1
            headers, authorization, data = receipts[0]
            safe_output(headers + data.decode(), [("mitten", token)])
            assert authorization == APP_AUTH and data == body
            request_headers = app.wait(lambda event: event["type"] == "request" and event["flowID"] == flow_id
                                       and "headers" in event.get("request", {}))["request"]["headers"]
            assert any(name.lower() == "authorization" and value == APP_AUTH for name, value in request_headers)
            reply = app.wait(lambda event: event["type"] == "response" and event["flowID"] == flow_id)["response"]
            assert any(name.lower() == "x-receipt" and value == "wire-form" for name, value in reply["headers"])
            assert reply["body"]["text"].encode() == FORM_REPLY
            assert reader.read(spool / f"{flow_id}.response", key) == FORM_REPLY
        if is_binary:
            receipts = [(headers, data) for path, headers, data in server.binary_receipts if path == marker]
            assert len(receipts) == 1
            headers, data = receipts[0]
            assert data == body
            for name, values in (("content-type", [media]), ("content-length", [str(len(body))]),
                                 ("transfer-encoding", []), ("content-encoding", []), ("proxy-authorization", [])):
                assert [value for field, value in headers if field.lower() == name] == values, (marker, name)
            reply = app.wait(lambda event: event["type"] == "response" and event["flowID"] == flow_id)["response"]
            assert any(name.lower() == "x-receipt" and value == "wire-binary" for name, value in reply["headers"])
            assert reply["body"]["text"].encode() == BINARY_REPLY
            assert reader.read(spool / f"{flow_id}.response", key) == BINARY_REPLY

    def check_admission_and_deletes(self):
        """Positive controls, upstream socket reuse, bodyless DELETE and its refusals."""
        app, origin, secure, http_host = self.app, self.origin, self.secure, self.http_host
        https_host, alternate, auth, spool = self.https_host, self.alternate, self.auth, self.spool
        key, reader, connect, tunnel = self.key, self.reader, self.connect, self.tunnel
        encrypted, no_admission, bodyless_delete = self.encrypted, self.no_admission, self.bodyless_delete
        # Positive controls and upstream socket reuse, including a refusal while it is available.
        with connect() as client:
            send(client, "GET", f"http://{http_host}/plain", http_host, auth, "X-Mitten-Project: forged")
            assert response(client) == (200, b"/plain")
            send(client, "HEAD", f"http://{http_host}/head", http_host, auth, "Content-Length: 0")
            assert response(client, "HEAD") == (200, b"")
            app.stored(app.flow("/plain"), "response")
            app.wait(lambda event: event["type"] == "response" and event.get("url", "").endswith("/head"))
            with no_admission():
                send(client, "GET", f"http://{http_host}/bad-host", alternate, auth)
                assert response(client)[0] == 403
            bodyless_delete(client, origin, "http", "delete-http-absent", http_host, auth)
            bodyless_delete(client, origin, "http", "delete-http-zero", http_host, auth, "Content-Length: 0")
            assert len(origin.peers) == 1
        with connect() as client:
            tunnel(client)
            with encrypted(client) as tls:
                send(tls, "GET", "/secure", https_host, auth)
                assert response(tls) == (200, b"/secure")
                app.stored(app.flow("/secure"), "response")
                with no_admission():
                    send(tls, "GET", f"http://{alternate}/wrong-inner-target", https_host)
                    assert response(tls)[0] == 403
                send(tls, "GET", "/big", https_host)
                assert response(tls) == (200, BIG)
                app.stored(app.flow("/big"), "response")
                with no_admission():
                    send(tls, "Delete", "/mixed-case-inner-delete", https_host)
                    assert response(tls)[0] == 403
                with no_admission():
                    send(tls, "DELETE", "/wrong-inner-delete-host", alternate)
                    assert response(tls)[0] == 403
                bodyless_delete(tls, secure, "https", "delete-https-absent", https_host, auth)
                bodyless_delete(tls, secure, "https", "delete-https-zero", https_host, "Content-Length: 0")
                assert len(secure.peers) == 1
                with no_admission():
                    send(tls, "CONNECT", https_host, https_host, auth)
                    assert response(tls, "CONNECT")[0] == 400
        big = app.stored(app.flow("/big"), "response")
        assert reader.read(spool / f"{big['flowID']}.response", key) == BIG
        assert [item[0] for item in origin.requests] == ["/plain", "/head", "/delete-http-absent?source=wire",
                                                        "/delete-http-zero?source=wire"]
        assert [item[0] for item in secure.requests] == ["/secure", "/big", "/delete-https-absent?source=wire",
                                                        "/delete-https-zero?source=wire"]
        assert not any(item[2] for item in origin.requests + secure.requests)
        assert [item[1] for item in secure.requests] == [secure.peers[0]] * 4

        for method in ("delete", "DeLeTe"):
            with no_admission(), connect() as client:
                send(client, method, f"http://{http_host}/case-refusal", http_host, auth)
                assert response(client)[0] == 403
        for method, authority in (("DELETE", http_host), ("DELETE", alternate), ("delete", http_host)):
            for credentials in ([], ["Proxy-Authorization: Basic d3Jvbmc="], [auth, auth]):
                with no_admission(), connect() as client:
                    send(client, method, f"http://{authority}/auth-refusal", authority, *credentials)
                    assert response(client)[0] == 407
        with no_admission(), connect() as client:
            send(client, "DELETE", f"http://{alternate}/authority-refusal", alternate, auth)
            assert response(client)[0] == 403
        with no_admission(), connect() as client:
            send(client, "DELETE", f"http://{http_host}/delete-with-body", http_host, auth,
                 JSON_TYPE, "Content-Length: 2", body=b"{}")
            close_promptly(client)
        for framing in (("Content-Length: 00",), ("Content-Length: invalid",),
                        ("Content-Length: 0", "Content-Length: 0"), ("Transfer-Encoding: chunked",),
                        ("Expect: 100-continue",), ("Trailer: Digest",), ("Connection: upgrade", "Upgrade: websocket"),
                        ("Bad header",)):
            with no_admission(), connect() as client:
                send(client, "DELETE", f"http://{http_host}/delete-framing", http_host, auth, *framing)
                close_promptly(client)
        with connect() as client:
            tunnel(client)
            with encrypted(client) as tls:
                bodyless_delete(tls, secure, "https", "delete-before-inner-refusal", https_host)
                with no_admission():
                    send(tls, "DELETE", "/delete-inner-framing", https_host, "Content-Length: 2")
                    close_promptly(tls)

    def check_uploads(self):
        """Paced uploads at the body limit over HTTP and a reused verified HTTPS tunnel."""
        app, origin, secure, http_host = self.app, self.origin, self.secure, self.http_host
        https_host, alternate, auth, connect = self.https_host, self.alternate, self.auth, self.connect
        tunnel, encrypted, no_admission = self.tunnel, self.encrypted, self.no_admission
        paced_upload, upload_cases = self.paced_upload, UPLOAD_CASES
        for method, label, content_type, body in upload_cases:
            marker = f"/{label}-http"
            with connect() as client:
                paced_upload(client, origin, method, f"http://{http_host}{marker}", http_host, marker, content_type, body, auth)
                with no_admission():
                    send(client, method, f"http://{http_host}/wrong-host", alternate, auth, content_type, "Content-Length: 2")
                    client.sendall(b"{}")
                    assert response(client)[0] == 403
        with connect() as client:
            paced_upload(client, origin, "PUT", f"http://{http_host}/edn-invalid-utf8", http_host,
                         "/edn-invalid-utf8", EDN_TYPES[0], b"\xff\n", auth, text=False)
        with connect() as client:
            paced_upload(client, origin, "POST", f"http://{http_host}/binary-smoke-http", http_host,
                         "/binary-smoke-http", BINARY_TYPES[0], BINARY_PATTERN, auth)
        with connect() as client:
            paced_upload(client, origin, "PATCH", f"http://{http_host}/binary-one-byte-http", http_host,
                         "/binary-one-byte-http", BINARY_TYPES[0], BINARY_PATTERN[:1], auth)
        with connect() as client:
            tunnel(client)
            with encrypted(client) as tls:
                send(tls, "HEAD", "/upload-reuse", https_host)
                assert response(tls, "HEAD") == (200, b"")
                app.wait(lambda event: event["type"] == "response" and event.get("url", "").endswith("/upload-reuse"))
                for method, label, content_type, body in upload_cases:
                    marker = f"/{label}-https"
                    paced_upload(tls, secure, method, marker, https_host, marker, content_type, body, auth)
                    assert secure.requests[-2][1] == secure.requests[-1][1], f"{method} did not reuse the verified connection"
                paced_upload(tls, secure, "PATCH", "/binary-one-byte-https", https_host,
                             "/binary-one-byte-https", BINARY_TYPES[0], BINARY_PATTERN[:1])

    def check_binary_refusals(self):
        """Binary uploads refused for their framing, media type or method."""
        app, http_host, https_host, alternate = self.app, self.http_host, self.https_host, self.alternate
        auth, connect, tunnel, encrypted = self.auth, self.connect, self.tunnel, self.encrypted
        no_admission = self.no_admission
        binary_type = BINARY_TYPES[0]
        binary_headers = (binary_type, "Content-Length: 16")
        with no_admission(), connect() as client:
            send(client, "POST", f"http://{http_host}/binary-http10", http_host, auth, *binary_headers, version="HTTP/1.0")
            assert close_promptly(client) == b""
        with no_admission(), connect() as client:
            tunnel(client)
            with encrypted(client) as tls:
                send(tls, "POST", "/binary-inner-http10", https_host, *binary_headers, version="HTTP/1.0")
                assert close_promptly(tls) == b""
        binary_denials = [
            ("POST", fields) for fields in (
                (binary_type,), (binary_type, "Content-Length: 0"), (binary_type, "Content-Length: 016"),
                (binary_type, "Content-Length: +16"), (binary_type, "Content-Length: 65537"),
                (*binary_headers, "Content-Length: 16"), ("Content-Length: 16",),
                (*binary_headers, binary_type), (*binary_headers, "Content-Encoding: identity"),
                (*binary_headers, "Content-Encoding: gzip"), (binary_type, "Transfer-Encoding: chunked"),
                (*binary_headers, "Expect: 100-continue"), (*binary_headers, "Trailer: Digest"),
                (*binary_headers, "Connection: upgrade", "Upgrade: websocket"),
                *((f"Content-Type: {media}", "Content-Length: 16") for media in (
                    "application/x-octet-stream", "binary/octet-stream", f"{BINARY_TYPE}; charset=utf-8",
                    f'{BINARY_TYPE}; charset="utf-8"', f"{BINARY_TYPE}; profile=test",
                    f"{BINARY_TYPE}, application/json",
                )),
            )
        ] + [(method, binary_headers) for method in ("GET", "HEAD", "DELETE", "OPTIONS", "post", "PuT", "PaTcH")]
        for index, (method, fields) in enumerate(binary_denials):
            with no_admission(), connect() as client:
                path = f"/binary-denied-{index}-http"
                send(client, method, f"http://{http_host}{path}", alternate, *fields)
                denied = close_promptly(client)
                assert not denied or denied.startswith(b"HTTP/1.1 400 "), (path, denied[:80])
            with no_admission(), connect() as client:
                tunnel(client)
                with encrypted(client) as tls:
                    path = f"/binary-denied-{index}-https"
                    send(tls, method, path, https_host, *fields)
                    denied = close_promptly(tls)
                    assert not denied or denied.startswith(b"HTTP/1.1 400 "), (path, denied[:80])
        with connect() as client:
            tunnel(client)
            with encrypted(client) as tls:
                send(tls, "HEAD", "/binary-prime-https", https_host)
                assert response(tls, "HEAD") == (200, b"")
                app.wait(lambda event: event["type"] == "response" and event.get("url", "").endswith("/binary-prime-https"))
                with no_admission():
                    send(tls, "PATCH", "/binary-primed-denied-https", https_host,
                         *binary_headers, "Content-Encoding: identity")
                    assert close_promptly(tls) == b""

    def check_upload_refusals(self):
        """Uploads and requests refused for credentials, framing, media type or method."""
        origin, http_host, https_host = self.origin, self.http_host, self.https_host
        alternate, auth, connect, no_admission = self.alternate, self.auth, self.connect, self.no_admission
        upload_cases = UPLOAD_CASES
        for method, _, content_type, _ in upload_cases:
            bad_framing = (
                (content_type,),
                (content_type, "Content-Length: 0"),
                (content_type, "Content-Length: 02"),
                (content_type, f"Content-Length: {BODY_LIMIT + 1}"),
                (content_type, "Content-Length: 2", "Content-Length: 2"),
                ("Content-Length: 2",),
                ("Content-Length: 2", "Content-Type: text/plain"),
                ("Content-Length: 2", "Content-Type: application/json; charset=latin-1"),
                ("Content-Length: 2", content_type, content_type),
                ("Content-Length: 2", content_type, "Content-Encoding: gzip"),
                ("Transfer-Encoding: chunked", content_type),
                ("Content-Length: 2", content_type, "Trailer: Digest"),
                ("Content-Length: 2", content_type, "Expect: 100-continue"),
                ("Content-Length: 2", content_type, "Connection: upgrade", "Upgrade: websocket"),
            )
            for bad in ([], ["Proxy-Authorization: Basic d3Jvbmc="], [auth, auth]):
                with no_admission(), connect() as client:
                    send(client, method, f"http://{http_host}/unauthorized-upload", alternate,
                         content_type, "Content-Length: 2", *bad)
                    client.sendall(b"{}")
                    assert response(client)[0] == 407
            for fields in bad_framing:
                with no_admission(), connect() as client:
                    send(client, method, f"http://{http_host}/upload-framing", http_host, auth, *fields)
                    close_promptly(client)
            with no_admission(), connect() as client:
                send(client, method, f"http://{http_host}/short-upload", http_host, auth, content_type, "Content-Length: 2")
                client.sendall(b"{")
                client.shutdown(socket.SHUT_WR)
                close_promptly(client)
        for media in ("application/x-edn", "text/edn", "application/example+edn", "application/edn; charset=latin-1",
                      "application/edn; charset=utf8", "application/edn; charset=utf-8; profile=example",
                      "multipart/form-data; boundary=test", f"{FORM_TYPE}; charset=latin-1",
                      f"{FORM_TYPE}; charset=utf-8; charset=utf-8", f"{FORM_TYPE}, application/json"):
            for host, fields in ((http_host, []), (alternate, [auth])):
                with no_admission(), connect() as client:
                    # Content-type refusal precedes both a missing credential and a mismatched Host.
                    send(client, "PUT", f"http://{http_host}/invalid-upload-type", host,
                         f"Content-Type: {media}", "Content-Length: 2", *fields)
                    assert close_promptly(client) == b""
        for method in ("put", "PuT", "patch", "PaTcH"):
            for content_type in (JSON_TYPE, EDN_TYPES[0], FORM_TYPES[0]):
                with no_admission(), connect() as client:
                    send(client, method, f"http://{http_host}/unsupported-method", http_host, auth, content_type)
                    assert response(client)[0] == 403
                with no_admission(), connect() as client:
                    send(client, method, f"http://{http_host}/unsupported-upload", http_host, auth, content_type, "Content-Length: 2")
                    close_promptly(client)

        for method, target, authority in (("GET", f"http://{http_host}/denied", http_host),
                                          ("CONNECT", https_host, https_host)):
            for headers in ([], ["Proxy-Authorization: Basic d3Jvbmc="], [auth, auth]):
                with no_admission(), connect() as client:
                    send(client, method, target, authority, *headers)
                    assert response(client, method)[0] == 407
        for method, target, authority in (("GET", "/origin-form", http_host),
                                          ("GET", f"http://{alternate}/wrong-port", alternate),
                                          ("CONNECT", alternate, alternate)):
            with no_admission(), connect() as client:
                send(client, method, target, authority, auth)
                assert response(client, method)[0] == 403
        for fields in (("Content-Length: 6",), ("Expect: 100-continue", "Content-Length: 6"),
                       (auth, "Transfer-Encoding: chunked"), (auth, "Content-Length: invalid")):
            with no_admission(), connect() as client:
                send(client, "GET", f"http://{http_host}/framing", http_host, *fields)
                close_promptly(client)
        with no_admission(), connect() as client:
            client.sendall(f"GET http://{http_host}/parser HTTP/1.1\r\n{auth}\r\nBad header\r\n\r\n".encode())
            close_promptly(client)

    def check_tls(self):
        """Client TLS controls, upstream certificate failures and recovery, and an upgrade."""
        app, origin, secure, http_host = self.app, self.origin, self.secure, self.http_host
        https_host, auth, certs, ca, connect = self.https_host, self.auth, self.certs, self.ca, self.connect
        tunnel, encrypted, no_admission = self.tunnel, self.encrypted, self.no_admission
        with no_admission(), connect() as client, suppress(ssl.SSLError, ConnectionResetError):
            with encrypted(client):
                raise AssertionError("Direct TLS reached the project signer")
        with no_admission(), connect() as client:
            tunnel(client)
            client.sendall(b"plaintext after CONNECT")
            close_promptly(client)
        for cafile, sni in ((certs / "origin-ca.crt", HOST), (ca, "localhost")):
            before = len(secure.peers)
            with no_admission(), connect() as client:
                tunnel(client)
                try:
                    encrypted(client, cafile, sni).close()
                except (ssl.SSLError, ConnectionResetError):
                    pass
                else:
                    raise AssertionError("Client TLS control unexpectedly completed")
            assert len(secure.peers) == before
        secure_receipts = len(secure.requests)
        for material, reason in (("wrong-name", "upstreamName"), ("untrusted", "upstreamIssuer")):
            secure.tls = tls_origin(certs, material)
            before = len(secure.peers)
            with connect() as client:
                tunnel(client)
                with encrypted(client) as tls:
                    send(tls, "GET", f"/{material}", https_host)
                    assert response(tls)[0] == 502
            app.wait(lambda event: event.get("reason") == reason)
            assert len(secure.peers) == before + 1 and len(secure.requests) == secure_receipts
        secure.tls = tls_origin(certs, "valid")
        with connect() as client:
            tunnel(client)
            with encrypted(client) as tls:
                send(tls, "GET", "/recovered", https_host)
                assert response(tls) == (200, b"/recovered")
        with connect() as client:
            send(client, "GET", f"http://{http_host}/upgrade", http_host, auth)
            close_promptly(client)

    def check_default_ports(self):
        """Requests to ports 80 and 443 named without a port, on a machine where those are free."""
        app, https_host, auth, connect = self.app, self.https_host, self.auth, self.connect
        encrypted, no_admission = self.encrypted, self.no_admission
        default_markers = set()
        if self.default_ports:
            with connect() as client:
                send(client, "GET", f"http://{HOST}/default-http", HOST, auth)
                assert response(client) == (200, b"/default-http")
            with connect() as client:
                send(client, "CONNECT", https_host, HOST, auth)
                assert response(client, "CONNECT")[0] == 200
                with encrypted(client) as tls:
                    send(tls, "GET", "/default-https", HOST)
                    assert response(tls) == (200, b"/default-https")
            default_markers = {"default-http", "default-https"}
            for marker in default_markers:
                app.stored(app.flow(f"/{marker}"), "response")
            with no_admission(), connect() as client:
                client.sendall(f"GET http://{HOST}/absent-host HTTP/1.1\r\n{auth}\r\n\r\n".encode())
                assert response(client)[0] == 403
            with no_admission(), connect() as client:
                send(client, "CONNECT", HOST, HOST, auth)
                assert response(client, "CONNECT")[0] == 400
        return default_markers

    def check_accounting_and_stop(self, default_markers):
        """Every event belongs to an admitted request, and Stop closes the listener."""
        app, secure, other, https_host, token = self.app, self.secure, self.other, self.https_host, self.token
        connect, tunnel, encrypted, command = self.connect, self.tunnel, self.encrypted, self.command
        no_admission, deletes, child = self.no_admission, self.deletes, self.engine.process
        parent, log_path, http_port = self.engine.parent, self.engine.log_path, self.http_port
        https_port, upload_cases = self.https_port, UPLOAD_CASES
        for ident, kind, expected in (("ping", "ping", True), ("policy", "setPolicy", False)):
            command(ident, kind, expected)
        assert not other.peers and not other.requests
        requests = {event["flowID"]: event["url"].rsplit("/", 1)[-1]
                    for event in app.events if event["type"] == "request" and "url" in event}
        uploads = {f"{label}-{scheme}" for _, label, _, _ in upload_cases for scheme in ("http", "https")}
        uploads.update({"edn-invalid-utf8", "binary-smoke-http", "binary-one-byte-http", "binary-one-byte-https"})
        assert set(requests.values()) == default_markers | uploads | deletes | {
            "plain", "head", "secure", "big", "upload-reuse", "binary-prime-https",
            "wrong-name", "untrusted", "recovered", "upgrade",
        }
        assert all(event["flowID"] in requests for event in app.events
                   if event["type"] in {"request", "response", "error", "preview"})
        upgrade = next(flow for flow, marker in requests.items() if marker == "upgrade")
        assert any(event["type"] == "error" and event["flowID"] == upgrade for event in app.events), "the 101 row stayed pending"
        assert all(body["flowID"] in requests for event in app.events if event["type"] == "stored" for body in event["bodies"])
        assert sum(event["type"] == "response" for event in app.events) == 7 + len(uploads) + len(deletes) + len(default_markers)
        with connect() as held:
            tunnel(held)
            with encrypted(held) as tls:
                with no_admission():
                    send(tls, "PATCH", "/form-stop", https_host, FORM_TYPES[0], "Content-Length: 3")
                    tls.sendall(b"x=")
                parent.shutdown(socket.SHUT_RDWR)
                close_promptly(tls)
        assert child.wait(timeout=7) == 0
        assert_clean_log(log_path)
        safe_output(log_path.read_text() + json.dumps(app.events), [("mitten", token)])
        with suppress(ConnectionRefusedError):
            with connect():
                raise AssertionError("Project listener remained open")
        print(f"Local project wire checks passed on HTTP port {http_port} and TLS port {https_port}.")


def exercise(executable, *, default_ports=False):
    with ExitStack() as resources:
        wire = ProjectWire(resources, executable, default_ports)
        wire.check_admission_and_deletes()
        wire.check_uploads()
        wire.check_binary_refusals()
        wire.check_upload_refusals()
        wire.check_tls()
        default_markers = wire.check_default_ports()
        wire.check_accounting_and_stop(default_markers)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable")
    parser.add_argument("--default-ports", action="store_true", help="Use free loopback ports 80 and 443 on a test machine")
    args = parser.parse_args()
    exercise(args.executable, default_ports=args.default_ports)

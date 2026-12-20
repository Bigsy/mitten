"""Proxy listener client-check correlation with the pinned runtime's HTTP fields and flow events."""
import unittest

from mitmproxy import connection, http, tcp
from mitmproxy.flow import Error
from mitmproxy.net.http import http1
from mitmproxy.proxy.mode_specs import ProxyMode

from bridge_test_support import load_script, record_sends

bridge = load_script("mitten_events_engine_client_check", "Engine/mitten_events.py")

HEADER = b"X-Mitten-Client-Run"
MARKER = b"48197270-48B1-4987-9A11-DCF38A4901FA"
OTHER_MARKER = b"26E4EA44-606A-4B44-9257-D6B4DD12194C"
HOST = "approved.test"


class ListenerClientCheckTests(unittest.TestCase):
    def setUp(self):
        self.addon = bridge.AllAppsBridge()
        self.addon.listener_port = 9191
        self.listener_mode = self.addon.listener_spec(9191)
        self.addon.listener_specs.add(self.listener_mode)
        self.addon.listener_credentials = self.addon.listener_credential("a" * 64)
        self.addon.policy = bridge.Policy.parse(dict(revision=1, apps=[], httpsApps=[], httpsDomains=[HOST],
                                                     system=False, paused=False))
        self.sent = record_sends(self.addon)

    def client(self):
        client = connection.Client(peername=("127.0.0.1", 40000), sockname=("127.0.0.1", 9191),
                                   proxy_mode=ProxyMode.parse(self.listener_mode))
        self.addon.connection_info(client, None)
        return client

    def connect(self, client, fields, authorized=True, host=HOST):
        server = connection.Server(address=(HOST, 443))
        flow = http.HTTPFlow(client, server)
        lines = [b"CONNECT approved.test:443 HTTP/1.1", f"Host: {host}:443".encode("ascii")]
        if authorized:
            lines.append(b"Proxy-Authorization: Basic " + self.addon.listener_credentials)
        lines.extend(name + b": " + value for name, value in fields)
        request = flow.request = http1.read_request_head(lines)
        request.mitten_target = (request.data.scheme, request.data.authority, request.data.path)
        self.addon.http_connect(flow)
        return flow

    def inside(self, client, fields=()):
        flow = http.HTTPFlow(client, connection.Server(address=(HOST, 443)))
        flow.request = http.Request.make("GET", f"https://{HOST}/cart",
                                         headers=[(b"Host", HOST.encode("ascii")), *fields])
        flow.request.mitten_target = (b"", b"", b"/cart")
        self.addon.requestheaders(flow)
        return flow

    def marker_fields(self, client):
        return self.addon.connection_fields(client, None).get("clientRunMarker")

    def test_admitted_connect_header_is_consumed_and_its_marker_tags_events(self):
        client = self.client()
        connect = self.connect(client, [(HEADER.lower(), MARKER)])
        self.assertIsNone(connect.response)
        self.assertNotIn(HEADER, connect.request.headers)
        self.assertIsNone(self.marker_fields(self.client()))

        flow = self.inside(client)
        self.assertIsNone(flow.response)
        self.assertNotIn(HEADER, flow.request.headers)
        self.addon.request(flow)
        flow.response = http.Response.make(422, b"fixture")
        self.addon.response(flow)
        failed = self.inside(client)
        failed.error = Error("fixture error")
        self.addon.error(failed)
        self.addon.http_connect_error(connect)

        tunnel = tcp.TCPFlow(client, connect.server_conn)
        self.addon.tcp_start(tunnel)
        self.addon.tcp_end(tunnel)
        self.assertEqual([kind for kind, _ in self.sent],
                         ["request", "request", "response", "request", "error", "tunnel", "tunnel", "tunnel"])
        self.assertNotIn("clientRunMarker", self.sent[1][1])
        for kind, fields in [self.sent[0], *self.sent[2:]]:
            self.assertEqual(fields.get("clientRunMarker"), MARKER.decode("ascii"), kind)

    def test_bad_or_multiple_values_are_consumed_without_correlating(self):
        for fields in ([], [(HEADER, MARKER.lower())], [(HEADER, MARKER.replace(b"-", b""))],
                       [(HEADER, MARKER + b", " + OTHER_MARKER)],
                       [(HEADER, MARKER), (HEADER.lower(), MARKER)],
                       [(HEADER, MARKER), (HEADER, OTHER_MARKER)]):
            with self.subTest(fields=fields):
                client = self.client()
                flow = self.connect(client, fields)
                self.assertIsNone(flow.response)
                self.assertNotIn(HEADER, flow.request.headers)
                self.assertIsNone(self.marker_fields(client))

    def test_marker_does_not_replace_listener_credentials_or_host_checks(self):
        for authorized, host, status in ((False, HOST, 407), (True, "other.test", 403)):
            with self.subTest(status=status):
                client = self.client()
                flow = self.connect(client, [(HEADER, MARKER)], authorized=authorized, host=host)
                self.assertEqual(flow.response.status_code, status)
                self.assertNotIn(HEADER, flow.request.headers)
                self.assertIsNone(self.marker_fields(client))
                self.addon.http_connect_error(flow)
                self.assertEqual(self.sent, [])

    def test_application_headers_do_not_tag_or_replace_the_connection_marker(self):
        for initial in (None, MARKER):
            with self.subTest(initial=initial):
                client = self.client()
                expected = initial.decode("ascii") if initial else None
                self.connect(client, [(HEADER, initial)] if initial else [])
                inside = self.inside(client, [(HEADER, OTHER_MARKER)])
                self.assertIsNone(inside.response)
                self.assertEqual(inside.request.headers.get_all(HEADER), [OTHER_MARKER.decode("ascii")])
                self.assertEqual(self.sent[-1][1].get("clientRunMarker"), expected)
                self.connect(client, [(HEADER, OTHER_MARKER)])
                self.assertEqual(self.marker_fields(client), expected)
                self.addon.client_disconnected(client)
                self.assertIsNone(self.marker_fields(client))

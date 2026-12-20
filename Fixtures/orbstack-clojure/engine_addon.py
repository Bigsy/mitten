"""Admission and response observations for the isolated stock-engine fixture."""

import base64
import hmac
import ipaddress
import json
import os
from pathlib import Path
import sys
from weakref import WeakKeyDictionary

from mitmproxy import ctx, http


class Proof:
    def __init__(self):
        self.config = json.loads(Path(os.environ["MITTEN_PROOF_CONFIG"]).read_text())
        self.ingress = self.basic("worker", self.config["ingress"])
        self.upstream = self.basic("relay", self.config["upstream"]) if "upstream" in self.config else None
        authorities = self.config.get("authorities", {"http": [["orders", 8080]], "https": [["orders", 8443]]})
        self.authorities = {scheme: {tuple(address) for address in entries} for scheme, entries in authorities.items()}
        self.tunnels = WeakKeyDictionary()

    @staticmethod
    def basic(user, token):
        return b"Basic " + base64.b64encode(f"{user}:{token}".encode())

    def take_credentials(self, request):
        values = request.headers.get_all("proxy-authorization")
        request.headers.pop("proxy-authorization", None)
        if not values:
            return "missing"
        return "valid" if len(values) == 1 and hmac.compare_digest(values[0].encode(), self.ingress) else "invalid"

    def observe(self, event, client, **fields):
        if self.upstream is None:
            print("proof-event " + json.dumps({"event": event, "client": client.id, **fields}), flush=True)

    def client_connected(self, client):
        self.observe("ingress", client, peer=client.peername, local=client.sockname)

    def server_connect(self, data):
        self.observe("dial", data.client, server=data.server.id, address=data.server.address)
        if self.upstream is None and not any(data.server.address in entries for entries in self.authorities.values()):
            data.server.error = "Destination outside the loopback fixture"

    def server_connected(self, data):
        self.observe("upstream", data.client, server=data.server.id, local=data.server.sockname, peer=data.server.peername)

    def tls_failed_server(self, data):
        self.observe("upstream-tls-failed", data.context.client, error=data.conn.error)

    def running(self):
        sys.stdout.reconfigure(line_buffering=True)
        listeners = ctx.master.addons.get("proxyserver").listen_addrs()
        if len(listeners) != 1 or listeners[0][0] != "127.0.0.1":
            raise RuntimeError(f"unexpected fixture listeners: {listeners}")
        print(f"proof-ready {listeners[0][1]}", flush=True)

    @staticmethod
    def deny(flow, status):
        headers = {"Proxy-Authenticate": 'Basic realm="mitten-proof"'} if status == 407 else {}
        flow.response = http.Response.make(status, b"", headers)

    @staticmethod
    def matches(request, address):
        host, port = address
        return (request.host, request.port) == address and request.headers.get_all("host") == [f"{host}:{port}"]

    @staticmethod
    def sni(host):
        try:
            ipaddress.ip_address(host)
        except ValueError:
            return host
        return None

    def http_connect(self, flow):
        request = flow.request
        credential = self.take_credentials(request)
        address = (request.host, request.port)
        allowed = (address in self.authorities["https"] and self.matches(request, address)
                   and request.authority == f"{address[0]}:{address[1]}")
        status = 407 if credential != "valid" else 200 if allowed else 403
        self.observe("connect", flow.client_conn, credential=credential, status=status, address=address)
        if status != 200:
            self.deny(flow, status)
            return
        self.tunnels[flow.client_conn] = address

    def requestheaders(self, flow):
        request = flow.request
        credential = self.take_credentials(request)
        tunnel = self.tunnels.get(flow.client_conn)
        marker = request.headers.get("x-request-marker", "")
        if tunnel is None and credential != "valid":
            self.observe("request-denied", flow.client_conn, marker=marker, credential=credential, status=407)
            self.deny(flow, 407)
            return
        if tunnel is not None:
            allowed = (request.scheme == "https" and flow.client_conn.tls and self.matches(request, tunnel)
                       and flow.client_conn.sni == self.sni(tunnel[0]))
        else:
            address = (request.host, request.port)
            allowed = request.scheme == "http" and address in self.authorities["http"] and self.matches(request, address)
        if (not allowed or request.method != "GET" or not marker.isascii() or not marker.replace("-", "").isalnum()
                or request.path != f"/proof/{marker}" or "content-length" in request.headers
                or "transfer-encoding" in request.headers or "upgrade" in request.headers):
            self.observe("request-denied", flow.client_conn, marker=marker, credential=credential, status=403,
                         sni=flow.client_conn.sni)
            self.deny(flow, 403)
            return
        flow.metadata["proof_marker"] = marker
        self.observe("request-admitted", flow.client_conn, marker=marker, sni=flow.client_conn.sni)
        if tunnel is None and self.upstream is not None:
            request.headers["proxy-authorization"] = self.upstream

    def http_connect_upstream(self, flow):
        if self.upstream is not None:
            flow.request.headers["proxy-authorization"] = self.upstream

    def response(self, flow):
        marker = flow.metadata.get("proof_marker")
        self.observe("response", flow.client_conn, marker=flow.request.headers.get("x-request-marker"),
                     status=flow.response.status_code)
        if marker and flow.response.status_code == 200:
            print("proof-row " + json.dumps({
                "session": self.config["session"], "project": self.config["project"], "service": "worker",
                "marker": marker, "url": flow.request.url, "status": flow.response.status_code,
                "body": flow.response.get_text(),
            }), flush=True)

    def error(self, flow):
        self.observe("request-error", flow.client_conn, marker=flow.request.headers.get("x-request-marker"))


addons = [Proof()]

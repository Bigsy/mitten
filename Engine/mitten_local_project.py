"""Local Project mode (LocalProjectBridge): an explicit, authenticated proxy for one opted-in project."""
import base64
from dataclasses import dataclass
import hmac
import importlib.util
import json
import logging
import os
import re
import shutil
import stat
import time
from typing import NamedTuple, Optional

from mitmproxy import ctx, http

from mitten_common import (DEFAULT_WEB_PORT, SHA256_HEX, could_be_tls, encode_frame, format_address, patch_once,
                           sni_extension_sent, valid_port)
from mitten_spool import body_settings, open_private
from mitten_bridge import Bridge


class ProjectRequest(NamedTuple):
    """The one request a project connection has admitted: its flow, and the scheme and port it may dial."""
    flow_id: str
    scheme: str
    port: int


@dataclass
class ProjectClient:
    tunnel: Optional[tuple] = None
    hello_allowed: bool = False
    request: Optional[ProjectRequest] = None
    relay_socket: Optional[str] = None
    relay_peer: Optional[tuple] = None


class LocalProjectBridge(Bridge):
    """An explicit, authenticated proxy for one opted-in project."""

    HOST = "127.0.0.1"
    REALM = 'Basic realm="Mitten Local Project"'
    BODY_METHODS = frozenset((b"POST", b"PUT", b"PATCH"))
    REQUEST_BODY_LIMIT = 64 * 1024
    BODY_CONTENT_TYPE = re.compile(
        r'application/(?:json|edn|x-www-form-urlencoded)(?:[ \t]*;[ \t]*charset[ \t]*=[ \t]*(?:utf-8|"utf-8"))?'
        r'|application/octet-stream',
        re.ASCII | re.IGNORECASE,
    )

    def __init__(self):
        super().__init__()
        self.ports = {}
        self.credentials = None
        self.project_clients = {}
        self.accepting = False
        self.audit = False
        self.project_directory = None
        self.origin_host = self.HOST
        self.connector = None
        self.relay_endpoint = None
        self.relay_attempts = {}

    def load(self, _loader):
        logging.disable(logging.CRITICAL)
        self.load_identity()
        self.connect_app(os.environ["MITTEN_EVENT_SOCKET"])
        stage = "configuration"
        try:
            self.load_project(os.environ["MITTEN_PROJECT_CONFIG"])
            stage = "engineHooks"
            spool, limits, _, key = body_settings()
            self.start_runtime(spool, limits, key)
        except (AttributeError, ImportError, KeyError, OSError, RecursionError, TypeError, ValueError):
            try:
                self.connection.sendall(encode_frame(self.envelope("diagnostic", category="projectSetupFailed",
                                                                   reason=stage)) + b"\n")
            except OSError:
                pass
            os._exit(1)

    def load_project(self, path):
        directory = os.path.dirname(path)
        parent, name = os.path.split(directory)
        if (os.path.basename(path) != "engine.json" or os.path.realpath(parent) != "/private/tmp"
                or not re.fullmatch(r"mitten-project\.[a-zA-Z0-9_]{8}", name)):
            raise ValueError("Unexpected project directory")
        fd, identity = open_private(directory, stat.S_IFDIR, 0o700, error="Project directory is not private")
        try:
            self.project_directory = (directory, identity.st_dev, identity.st_ino)
            config_fd, info = open_private("engine.json", stat.S_IFREG, 0o600, dir_fd=fd, flags=os.O_NONBLOCK,
                                           error="Project configuration is not private")
            with os.fdopen(config_fd, "rb") as config_file:
                if not 0 < info.st_size <= 4096:
                    raise ValueError("Project configuration is not private")
                config = json.loads(config_file.read(4097))
        finally:
            os.close(fd)
        if (type(config) is not dict or set(config) - {"orbstack"} != {"version", "ports", "password", "audit"}
                or type(config["version"]) is not int or config["version"] != 1 or type(config["audit"]) is not bool
                or type(config["ports"]) is not dict or not config["ports"]
                or set(config["ports"]) - {"http", "https"}
                or not all(valid_port(port) for port in config["ports"].values())
                or type(config["password"]) is not str or not SHA256_HEX.fullmatch(config["password"])):
            raise ValueError("Invalid project configuration")
        self.ports = config["ports"]
        self.audit = config["audit"]
        self.credentials = base64.b64encode(("mitten:" + config["password"]).encode("ascii"))
        if "orbstack" in config:
            helper_path = os.path.join(os.path.dirname(__file__), "orbstack_relay.py")
            spec = importlib.util.spec_from_file_location("orbstack_relay", helper_path)
            if spec is None or spec.loader is None:
                raise ValueError("Missing OrbStack relay")
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            self.connector = module.OrbStackConnector(config["orbstack"], self.ports, self.is_accepting, self.relay_origin)
            self.origin_host = self.connector.route["host"]

    def install_tls_policy(self):
        from mitmproxy.net.http import http1
        from mitmproxy.proxy import commands, layer, layers
        from mitmproxy.proxy.layers.http import HTTPMode

        nextlayer = self.master.addons.get("nextlayer")
        tlsconfig = self.master.addons.get("tlsconfig")
        parse = http1.read_request_head
        start_tls = tlsconfig.tls_start_client
        if not callable(nextlayer._next_layer) or not callable(parse) or not callable(start_tls):
            raise ValueError("Missing pinned project hook")

        class CloseClient(layer.Layer):
            def _handle_event(self, _event):
                yield commands.CloseConnection(self.context.client)

        def choose(context, data_client, _data_server):
            client = context.client
            state = self.project_clients.get(client.id)
            if state is None or not self.is_accepting():
                return CloseClient(context)
            if state.tunnel is None and not client.tls:
                if could_be_tls(data_client):
                    return CloseClient(context)
                return layers.HttpLayer(context, HTTPMode.regular)
            if state.tunnel != context.server.address:
                return CloseClient(context)
            if client.tls_established and state.hello_allowed and client.alpn in (None, b"", b"http/1.1"):
                return layers.HttpLayer(context, HTTPMode.transparent)
            if not client.tls and could_be_tls(data_client):
                server = layers.ServerTLSLayer(context)
                server.child_layer = layers.ClientTLSLayer(context)
                return server
            return CloseClient(context)

        def parse_with_original_target(lines):
            request = parse(lines)
            request.mitten_target = (request.data.scheme, request.data.authority, request.data.path)
            return request

        def start_admitted_tls(data):
            state = self.project_clients.get(data.context.client.id)
            if self.is_accepting() and state is not None and state.hello_allowed:
                start_tls(data)

        patch_once(nextlayer, "_next_layer", choose)
        patch_once(http1, "read_request_head", parse_with_original_target)
        patch_once(tlsconfig, "tls_start_client", start_admitted_tls)

    def is_accepting(self):
        return self.accepting and not self.app_gone.is_set()

    async def running(self):
        from mitmproxy.utils.human import parse_size

        proxy = self.master.addons.get("proxyserver")
        servers = list(proxy.servers) if proxy else []
        addresses = proxy.listen_addrs() if proxy else []
        options = ctx.options
        streaming_threshold = parse_size(options.stream_large_bodies)
        if (len(servers) != 1 or servers[0].mode.full_spec != "regular" or not servers[0].is_running
                or len(addresses) != 1 or addresses[0][0] != self.HOST or not addresses[0][1]
                or addresses[0][1] in self.ports.values()
                or options.connection_strategy != "lazy" or options.upstream_cert or options.ssl_insecure
                or streaming_threshold is not None and streaming_threshold < self.REQUEST_BODY_LIMIT
                or options.http2 or options.rawtcp or options.websocket or self.app_gone.is_set()):
            self.abort_start("projectSetupFailed")
            return
        if self.connector is not None:
            try:
                self.relay_endpoint = await self.connector.start()
            except OSError:
                self.abort_start("projectSetupFailed", reason="orbStackConnector")
                return
            if self.app_gone.is_set():
                self.master.shutdown()
                return
        self.accepting = True
        self.send_ready(mode="localProject", listenerPort=addresses[0][1])

    def remove_scratch(self):
        # The live parent removes the scratch at settlement. If it died, remove only the
        # private directory we opened and verified when reading the project configuration.
        if self.project_directory is None or os.getppid() == self.parent:
            return
        directory, device, inode = self.project_directory
        try:
            current = os.lstat(directory)
            if (stat.S_ISDIR(current.st_mode) and current.st_uid == os.getuid()
                    and (current.st_dev, current.st_ino) == (device, inode)):
                shutil.rmtree(directory)
        except OSError:
            pass

    def done(self):
        self.accepting = False
        if self.connector is not None:
            self.connector.close()
        super().done()

    def observe(self, category, client, **fields):
        if self.audit:
            self.send("projectTrace", category=category, projectConnection=client.id, **fields)

    def client_connected(self, client):
        if not self.is_accepting() or client.transport_protocol != "tcp":
            client.error = "Local project listener unavailable"
            return
        self.project_clients[client.id] = ProjectClient()
        self.observe("ingress", client, projectPeer=format_address(client.peername))

    def client_disconnected(self, client):
        state = self.project_clients.pop(client.id, None)
        if state is not None:
            self.relay_attempts.pop(state.relay_peer, None)
        super().client_disconnected(client)

    def credentials_status(self, request):
        values = request.headers.get_all("proxy-authorization")
        request.headers.pop("proxy-authorization", None)
        if not values:
            return "missing"
        if len(values) == 1 and values[0].isascii():
            scheme, _, payload = values[0].partition(" ")
            if scheme.lower() == "basic" and hmac.compare_digest(payload.encode("ascii"), self.credentials):
                return "valid"
        return "invalid"

    @staticmethod
    def authority_matches(value, scheme, port, *, host, explicit=False):
        return value == f"{host}:{port}" or (not explicit and port == DEFAULT_WEB_PORT[scheme] and value == host)

    @classmethod
    def validated_length(cls, flow):
        """Return the admitted byte count, or None for a terminal header refusal."""
        from mitmproxy.net.http.validate import validate_headers

        request = flow.request
        headers = request.headers
        if (flow.error or not request.is_http11 or request.stream
                or any(name in headers for name in ("transfer-encoding", "expect", "upgrade", "trailer"))
                or any(part.strip().lower() == "upgrade" for value in headers.get_all("connection")
                       for part in value.split(","))
                or any(set(value) & {0, 10, 13} for _, value in headers.fields)):
            return None
        try:
            validate_headers(request)
        except ValueError:
            return None
        lengths = headers.get_all("content-length")
        if request.data.method not in cls.BODY_METHODS:
            return 0 if lengths in ([], ["0"]) else None
        types = headers.get_all("content-type")
        if (len(lengths) != 1 or not re.fullmatch(r"[1-9][0-9]{0,4}", lengths[0])
                or len(types) != 1 or not cls.BODY_CONTENT_TYPE.fullmatch(types[0])
                or "content-encoding" in headers):
            return None
        length = int(lengths[0])
        return length if length <= cls.REQUEST_BODY_LIMIT else None

    def deny(self, flow, status):
        reply = {"Proxy-Authenticate": self.REALM} if status == 407 else {}
        flow.response = http.Response.make(status, b"", reply)

    def route(self, flow, state, *, connect=False):
        request = flow.request
        client = flow.client_conn
        original = getattr(request, "mitten_target", None)
        if original is None:
            return None
        raw_scheme, authority, path = original
        scheme = "https" if connect or state.tunnel is not None else "http"
        port = self.ports.get(scheme)
        if not port or (request.host, request.port) != (self.origin_host, port):
            return None
        hosts = request.headers.get_all("host")
        if len(hosts) != 1 or not self.authority_matches(hosts[0], scheme, port, host=self.origin_host):
            return None
        authority = authority.decode("ascii", "replace")
        if connect:
            if (state.tunnel is None and not client.tls and raw_scheme == b"" and path == b""
                    and self.authority_matches(authority, scheme, port, host=self.origin_host, explicit=True)):
                return scheme, port
            return None
        if ((request.method not in ("GET", "HEAD") and request.data.method != b"DELETE"
             and request.data.method not in self.BODY_METHODS)
                or not path.startswith(b"/") or path.startswith(b"//")
                or b"#" in path or request.scheme != scheme):
            return None
        if state.tunnel is None:
            if not client.tls and raw_scheme == b"http" and self.authority_matches(authority, scheme, port, host=self.origin_host):
                return scheme, port
        elif (state.hello_allowed and client.tls_established and state.tunnel == (self.origin_host, port)
              and raw_scheme == b"" and not authority):
            return scheme, port
        return None

    def check_headers(self, flow, *, connect=False):
        credential = self.credentials_status(flow.request)
        state = self.project_clients.get(flow.client_conn.id)
        if not self.is_accepting() or state is None or (length := self.validated_length(flow)) is None:
            self.reject_request(flow)
            self.observe("terminalRefusal", flow.client_conn)
            return None
        route = self.route(flow, state, connect=connect)
        status = (407 if (connect or state.tunnel is None) and credential != "valid"
                  else 403 if route is None else None)
        if status is not None:
            self.deny(flow, status)
            self.observe("connectDenied" if connect else "requestDenied", flow.client_conn,
                         status=status, reason=credential)
            return None
        return route, length

    def http_connect(self, flow):
        admitted = self.check_headers(flow, connect=True)
        if admitted is not None:
            route, _ = admitted
            self.project_clients[flow.client_conn.id].tunnel = (self.origin_host, route[1])
            self.observe("connectAdmitted", flow.client_conn)

    def tls_clienthello(self, data):
        state = self.project_clients.get(data.context.client.id)
        if state is not None and state.tunnel == data.context.server.address:
            if self.connector is None:
                state.hello_allowed = (data.client_hello.sni is None and not sni_extension_sent(data.client_hello))
            else:
                name = self.origin_host.encode("ascii")
                entry = b"\0" + len(name).to_bytes(2, "big") + name
                expected = len(entry).to_bytes(2, "big") + entry
                state.hello_allowed = [raw for kind, raw in data.client_hello.extensions if kind == 0] == [expected]
        data.establish_server_tls_first = False

    def requestheaders(self, flow):
        admitted = self.check_headers(flow)
        if admitted is not None:
            flow.metadata["mitten_project_provisional"] = admitted

    def request(self, flow):
        provisional = flow.metadata.pop("mitten_project_provisional", None)
        if provisional is None:
            return
        route, length = provisional
        state = self.project_clients.get(flow.client_conn.id)
        request = flow.request
        if (not self.is_accepting() or state is None or state.request is not None or flow.error
                or request.stream or request.raw_content is None or len(request.raw_content) != length
                or request.trailers is not None or self.route(flow, state) != route):
            self.reject_request(flow)
            return
        state.request = ProjectRequest(flow.id, *route)
        if self.connector is not None:
            flow.server_conn.via = ("http", self.relay_endpoint)
        flow.metadata["mitten_project_admitted"] = True
        self.observe("requestAdmitted", flow.client_conn, flowID=flow.id)
        super().requestheaders(flow)
        super().request(flow)

    def server_connect(self, data):
        state = self.project_clients.get(data.client.id)
        server = data.server
        if not self.is_accepting() or state is None or state.request is None:
            allowed = False
        elif self.connector is not None:
            allowed = server.via is None and server.address == self.relay_endpoint and not server.tls
        else:
            allowed = (server.via is None and server.address == (self.origin_host, state.request.port)
                       and server.tls == (state.request.scheme == "https"))
        if not allowed:
            server.error = "Local project route refused"
            self.observe("dialRefused", data.client)
            return
        if self.connector is not None:
            state.relay_socket = server.id
        self.observe("dial", data.client, flowID=state.request.flow_id, destination=format_address(server.address))

    def http_connect_upstream(self, flow):
        if self.connector is None or not self.is_accepting():
            return
        state = self.project_clients.get(flow.client_conn.id)
        if state is None or state.request is None or state.relay_socket != flow.server_conn.id:
            return
        state.relay_socket = None
        port = state.request.port
        if ((flow.request.host, flow.request.port) == (self.origin_host, port)
                and flow.request.authority == f"{self.origin_host}:{port}"):
            flow.request.headers["Proxy-Authorization"] = self.connector.authorization

    def relay_origin(self, peer, address, port):
        attempt = self.relay_attempts.pop(peer, None)
        if attempt is not None:
            client, flow = attempt
            self.send("projectTrace", category="orbStackOrigin", projectConnection=client, flowID=flow, projectPeer=format_address(peer),
                      destination=format_address((address, port)))

    def server_connected(self, data):
        state = self.project_clients.get(data.client.id)
        if state is not None and state.request is not None:
            if self.audit and self.connector is not None and data.server.address == self.relay_endpoint and data.server.sockname:
                state.relay_peer = data.server.sockname[:2]
                self.relay_attempts[state.relay_peer] = (data.client.id, state.request.flow_id)
            self.observe("upstream", data.client, flowID=state.request.flow_id, upstream={
                "local": format_address(data.server.sockname), "remote": format_address(data.server.peername)})

    def connection_fields(self, client, server):
        fields = super().connection_fields(client, server)
        state = self.project_clients.get(client.id)
        if state is not None and state.request is not None:
            fields["destination"] = format_address((self.origin_host, state.request.port))
        return fields

    def responseheaders(self, flow):
        if not flow.metadata.get("mitten_project_admitted"):
            return
        flow.response.headers.pop("proxy-authorization", None)
        # The client would read an origin's proxy challenge as one from this proxy.
        flow.response.headers.pop("proxy-authenticate", None)
        if flow.response.status_code == 101:
            # The app already has this request. End its row here, because the refusal
            # below makes the error hook that follows silent.
            if not self.silent(flow):
                self.send_error(flow, time.time(), "Local project sessions do not support protocol upgrades")
                self.unfollow(flow.id)
            self.reject_request(flow)
            self.retire(flow)
            return
        super().responseheaders(flow)

    def retire(self, flow):
        state = self.project_clients.get(flow.client_conn.id)
        if state is not None and state.request is not None and state.request.flow_id == flow.id:
            state.request = None
            state.relay_socket = None
            self.relay_attempts.pop(state.relay_peer, None)
            state.relay_peer = None

    def response(self, flow):
        if flow.metadata.get("mitten_project_admitted"):
            super().response(flow)
            self.retire(flow)

    def error(self, flow):
        if not flow.metadata.get("mitten_project_admitted"):
            return
        self.responding.pop(flow.id, None)
        self.end_stream_window(flow.id, flush=True)
        if not self.silent(flow) and not flow.metadata.get("mitten_stream_terminated"):
            self.send_error(flow, flow.error.timestamp, "Local project request failed")
            self.unfollow(flow.id)
        self.retire(flow)

    def tls_failure(self, data, category):
        client = data.context.client
        state = self.project_clients.get(client.id)
        if state is None or state.tunnel is None:
            return
        error = (data.conn.error or "").lower()
        if category == "clientTLS":
            reason = "clientHandshake" if state.hello_allowed else "clientHelloRefused"
        elif state.request is None:
            return
        elif "ip address mismatch" in error or "hostname mismatch" in error:
            reason = "upstreamName"
        elif "local issuer certificate" in error or "self-signed certificate" in error:
            reason = "upstreamIssuer"
        else:
            reason = "upstreamHandshake"
        self.send("diagnostic", category=category, host=self.origin_host, reason=reason,
                  projectConnection=client.id)

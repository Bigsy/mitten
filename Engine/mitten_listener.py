"""The proxy listener in All Apps capture (ListenerHooks, part of AllAppsBridge).

setListener and its fixed loopback port, the credential each client presents, and the checks that keep a
connection to the one destination it named. A standalone listener capture uses the same code.
"""
import base64
import errno
import hmac
import ipaddress
import json
import os
import re
import socket
import stat

from mitmproxy import ctx, http

from mitten_common import (AUTHORITY, SHA256_HEX, CommandError, authority_key, format_address, request_authorities,
                           safe_text)
from mitten_flow_state import flow_state
from mitten_spool import open_private

OPEN_LISTENER = object()
CLIENT_RUN_HEADER = "X-Mitten-Client-Run"
CLIENT_RUN_MARKER = re.compile(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}")


class ListenerHooks:
    """The explicit proxy listener beside All Apps routing, or on its own."""

    def __init__(self):
        super().__init__()
        self.listener_port = None
        self.listener_credentials = None
        # A standalone listener capture, without the extension.
        self.listener_only = False
        # Per listener connection, by client ID: its admitted target, tunnel and generation.
        self.listener_clients = {}
        self.listener_specs = set()
        # Changes with every configuration. A connection from an earlier generation is refused.
        self.listener_generation = 0
        self.listener_task = None

    @staticmethod
    def listener_spec(port):
        return f"regular@127.0.0.1:{port}"

    @staticmethod
    def valid_listener_port(port):
        return type(port) is int and 1024 <= port <= 65535

    def is_listener(self, client):
        return getattr(getattr(client, "proxy_mode", None), "full_spec", None) in self.listener_specs

    def active_listener(self, client):
        return (self.listener_port is not None and self.is_listener(client)
                and client.proxy_mode.full_spec == self.listener_spec(self.listener_port))

    def listener_client_current(self, client):
        """Whether a listener connection was admitted under the configuration now in force."""
        state = self.listener_clients.get(client.id)
        return (state is not None and state["generation"] == self.listener_generation
                and self.active_listener(client))

    @staticmethod
    def listener_port_available(port):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            try:
                probe.bind(("127.0.0.1", port))
            except OSError as failure:
                if failure.errno == errno.EADDRINUSE:
                    return False
                raise
        return True

    @staticmethod
    def read_listener_config(path):
        try:
            fd, info = open_private(path, stat.S_IFREG, 0o600, error="Listener configuration is not private")
            with os.fdopen(fd, "rb") as source:
                if not 0 < info.st_size <= 4096:
                    return None
                config = json.loads(source.read(4097))
        except (OSError, ValueError, TypeError):
            return None
        if (type(config) is not dict or not ListenerHooks.valid_listener_port(config.get("port"))
                or not ListenerHooks.valid_listener_authentication(config)):
            return None
        return config

    @staticmethod
    def valid_listener_authentication(config, base_keys=frozenset({"port"})):
        if config.keys() == base_keys | {"authentication"}:
            return config["authentication"] == "none" and type(config["authentication"]) is str
        return (config.keys() == base_keys | {"password"}
                and type(config["password"]) is str and SHA256_HEX.fullmatch(config["password"]) is not None)

    @staticmethod
    def listener_auth(config):
        return (OPEN_LISTENER if "authentication" in config else
                ListenerHooks.listener_credential(config["password"]))

    @staticmethod
    def listener_credential(password):
        return base64.b64encode(("mitten:" + password).encode("ascii"))

    def set_listener(self, message):
        if self.listener_only:
            raise CommandError("invalidCommand")
        if self.listener_task is not None and not self.listener_task.done() or self.policy_busy:
            raise CommandError("busy")
        keys = {"v", "id", "type", "port"}
        port = message.get("port")
        if port is None:
            if message.keys() != keys:
                raise CommandError("invalidCommand")
        elif (not self.valid_listener_port(port)
              or not self.valid_listener_authentication(message, keys)):
            raise CommandError("invalidCommand")
        if self.listener_port is not None and port is not None and port != self.listener_port:
            raise CommandError("invalidCommand")
        if port == self.listener_port:
            # Re-enabling rotates credentials. Existing clients must authenticate again.
            if port is not None:
                self.listener_generation += 1
                self.listener_credentials = self.listener_auth(message)
                for client_id in tuple(self.listener_clients):
                    self.close_client(client_id)
            return False
        self.listener_task = self.loop.create_task(self.change_listener(message["id"], port,
            self.listener_auth(message) if port is not None else None))
        return True

    async def change_listener(self, ident, port, credentials):
        prior = self.listener_port
        prior_credentials = self.listener_credentials
        error = None
        attempted = False
        try:
            from mitmproxy.proxy import mode_specs
            proxy = ctx.master.addons.get("proxyserver")
            if proxy is None or self.capture_ending():
                error = "busy"
            elif port is not None and not self.listener_port_available(port):
                error = "addressInUse"
            else:
                prior_modes = list(ctx.options.mode)
                attempted = True
                if port is not None:
                    self.listener_specs.add(self.listener_spec(port))
                self.listener_generation += 1
                self.listener_port, self.listener_credentials = None, None
                for client_id in tuple(self.listener_clients):
                    self.cancel_simulations(client_id, abort=True)
                modes = [self.mode] + ([self.listener_spec(port)] if port is not None else [])
                ctx.options.update(mode=modes)
                updated = await proxy.servers.update([mode_specs.ProxyMode.parse(spec) for spec in modes])
                if not updated:
                    bound = self.listener_spec(port) if port is not None else None
                    conflict = (bound is not None and any(
                        server.mode.full_spec == bound
                        and getattr(getattr(server, "last_exception", None), "errno", None) == errno.EADDRINUSE
                        for server in proxy.servers))
                    error = "addressInUse" if conflict else "listenerUnavailable"
                    raise RuntimeError("listener mode update failed")
                if not self.listener_servers_match(proxy, modes) or list(ctx.options.mode) != modes:
                    raise RuntimeError("listener mode verification failed")
                self.listener_port, self.listener_credentials = port, credentials
                if prior is not None:
                    for client_id in tuple(self.listener_clients):
                        self.close_client(client_id)
        except Exception as failure:
            if error is None:
                error = ("addressInUse" if port is not None and isinstance(failure, OSError)
                         and failure.errno == errno.EADDRINUSE else "listenerUnavailable")
            if attempted:
                # Fence every client before awaiting restoration; even a server that remains
                # bound cannot admit traffic with an unverified listener configuration.
                self.listener_generation += 1
                self.listener_port, self.listener_credentials = None, None
                for client_id in tuple(self.listener_clients):
                    self.close_client(client_id)
                try:
                    ctx.options.update(mode=prior_modes)
                    restored = await proxy.servers.update(
                        [mode_specs.ProxyMode.parse(spec) for spec in prior_modes])
                    if not restored or list(ctx.options.mode) != prior_modes or not self.listener_servers_match(proxy, prior_modes):
                        raise OSError("listener mode restoration failed")
                except Exception:
                    # The native client must observe capture teardown, not a command rejection
                    # that would claim the old listener is still usable.
                    self.abort_start("listenerUnavailable", reason="unavailable")
                    return
                self.listener_port, self.listener_credentials = prior, prior_credentials
        finally:
            self.listener_task = None
        if not self.capture_ending():
            self.answer(ident, error)

    @staticmethod
    def listener_servers_match(proxy, modes):
        servers = list(proxy.servers)
        return ({server.mode.full_spec for server in servers} == set(modes)
                and len(servers) == len(modes) and all(server.is_running for server in servers))

    def listener_authentication(self, request):
        values = request.headers.get_all("proxy-authorization")
        request.headers.pop("proxy-authorization", None)
        if self.listener_credentials is OPEN_LISTENER:
            return True
        if len(values) != 1 or not values[0].isascii() or self.listener_credentials is None:
            return False
        scheme, separator, payload = values[0].partition(" ")
        return (separator == " " and scheme.lower() == "basic"
                and hmac.compare_digest(payload.encode("ascii"), self.listener_credentials))

    @staticmethod
    def listener_authority(authority, scheme):
        if type(authority) is not str:
            return None
        match = AUTHORITY.fullmatch(authority)
        key = authority_key(authority)
        if match is None or key is None:
            return None
        port = int(match["port"]) if match["port"] is not None else (443 if scheme == "https" else 80)
        return key, port

    def listener_self_target(self, host, port):
        if port != self.listener_port:
            return False
        if host.rstrip(".").lower() == "localhost":
            return True
        try:
            address = ipaddress.IPv4Address(socket.inet_aton(host))
        except (OSError, ipaddress.AddressValueError):
            try:
                address = ipaddress.ip_address(host.strip("[]"))
            except ValueError:
                return False
        if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped is not None:
            address = address.ipv4_mapped
        return address.is_loopback or address.is_unspecified

    def listener_refusal(self, flow, status):
        flow_state(flow).refused = True
        fields = {"Proxy-Authenticate": 'Basic realm="Mitten Proxy Listener"'} if status == 407 else {}
        flow.response = http.Response.make(status, b"", fields)

    def listener_admit(self, flow, *, connect=False):
        request, client = flow.request, flow.client_conn
        if not self.listener_client_current(client) or self.capture_ending():
            self.listener_refusal(flow, 403)
            return False
        state = self.listener_clients[client.id]
        markers = []
        if connect:
            markers = request.headers.get_all(CLIENT_RUN_HEADER)
            request.headers.pop(CLIENT_RUN_HEADER, None)
        credential = self.listener_authentication(request)
        if state["tunnel"] is None and not credential:
            self.listener_refusal(flow, 407)
            return False
        original = getattr(request, "mitten_target", None)
        if original is None and request.is_http2 and state["tunnel"] is not None and not connect:
            # HTTP/2 does not use the HTTP/1 request-head parser. Its :authority is
            # checked below against the already admitted CONNECT destination.
            original = (b"", b"", request.data.path)
        if original is None or len(original) != 3:
            self.listener_refusal(flow, 403)
            return False
        scheme = "https" if connect or state["tunnel"] is not None else "http"
        raw_scheme, raw_authority, raw_path = original
        if connect:
            if raw_scheme or raw_path or not raw_authority:
                self.listener_refusal(flow, 403)
                return False
        elif state["tunnel"] is None:
            if raw_scheme != b"http" or not raw_authority or not raw_path.startswith(b"/"):
                self.listener_refusal(flow, 403)
                return False
        elif raw_scheme or raw_authority:
            self.listener_refusal(flow, 403)
            return False
        try:
            raw = raw_authority.decode("ascii") if raw_authority else None
        except UnicodeError:
            raw = None
        target = self.listener_authority(raw, scheme) if raw else state["tunnel"]
        hosts = request.headers.get_all("host")
        authorities = request_authorities(request)
        header_ok = (len(hosts) == 1 if not request.is_http2 else len(hosts) <= 1)
        header_ok = (header_ok and bool(authorities)
                     and all(self.listener_authority(value, scheme) == target for value in authorities))
        if (target is None or (request.host, request.port) != (target[0], target[1])
                and self.listener_authority(format_address((request.host, request.port)), scheme) != target
                or not header_ok or state["target"] is not None
                and state["target"] != (request.host, request.port)
                or state["tunnel"] is not None and target != state["tunnel"]
                or self.listener_self_target(request.host, request.port)):
            self.listener_refusal(flow, 403)
            return False
        state["target"] = (request.host, request.port)
        state["dial_targets"].add(state["target"])
        self.client_info(client.id).destination = format_address(state["target"])
        if connect:
            if state["tunnel"] is None and len(markers) == 1 and CLIENT_RUN_MARKER.fullmatch(markers[0]):
                # Correlate events only after admission. This marker grants no listener or inspection access.
                state["client_run_marker"] = markers[0]
            state["tunnel"] = target
            state["key"] = target[0]
        return True

    def http_connect(self, flow):
        if self.is_listener(flow.client_conn):
            self.listener_admit(flow, connect=True)

    def http_connect_error(self, flow):
        if not self.is_listener(flow.client_conn) or flow_state(flow).refused:
            return
        info = self.client_info(flow.client_conn.id)
        self.send("tunnel", flowID=flow.id, state="error", protocol="tcp",
                  key=info.key, port=flow.request.port, started=flow.request.timestamp_start,
                  sent=0, received=0, reason=safe_text(str(flow.error or "CONNECT failed"), 512),
                  **self.connection_fields(flow.client_conn, flow.server_conn))

    async def server_connect(self, data):
        if not self.is_listener(data.client):
            return
        state = self.listener_clients.get(data.client.id)
        target = state["target"] if state else None
        if (self.capture_ending() or not self.active_listener(data.client)
                or target is None or state["generation"] != self.listener_generation
                or data.server.via is not None
                or data.server.address not in state["dial_targets"]
                or self.listener_self_target(*data.server.address)):
            data.server.error = "Proxy listener destination refused"
            return
        host, port = data.server.address
        if port != self.listener_port:
            return
        generation = self.listener_generation
        # The pinned dial resolves names after this hook. Resolve same-port names here and
        # pin the numeric address, so a DNS alias or later rebinding cannot reach us.
        try:
            answers = await self.loop.getaddrinfo(host, port, type=socket.SOCK_STREAM)
        except (OSError, ValueError):
            answers = ()
        if (generation != self.listener_generation or state["generation"] != self.listener_generation
                or not self.active_listener(data.client)
                or self.capture_ending() or data.client.id not in self.listener_clients):
            data.server.error = "Proxy listener destination refused"
            return
        addresses = [answer[4][0] for answer in answers if answer[4]]
        if not addresses or any(self.listener_self_target(address, port) for address in addresses):
            data.server.error = "Proxy listener destination refused"
            return
        if data.server.tls and not data.server.sni:
            data.server.sni = host
        data.server.address = (addresses[0], port)

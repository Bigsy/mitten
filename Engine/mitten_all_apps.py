"""All Apps capture (AllAppsBridge).

The capture policy and the extension's routing, the connections it admits, and the hooks that apply
saved rules (mitten_rule_hooks) and keep tunnel rows (mitten_tunnels).
"""
import asyncio
import base64
import copy
import errno
import hmac
import importlib.metadata
import ipaddress
import json
import os
import re
import socket
import stat

from mitmproxy import ctx, http

from mitten_common import (AUTHORITY, COMMAND_LIMIT, SHA256_HEX, CommandError, authority_key, client_transport, dial_status,
                           flow_metadata, format_address, loopback_address, mode_name, peer_uid, request_authorities,
                           running_code_hash, safe_text, strip_map_headers, system_process, valid_path, patch_once)
from mitten_bodies import body
from mitten_policy import Classifier, Policy, PolicyError, routing_actions
from mitten_spool import body_settings, open_private
from mitten_bridge import PROVIDER_LIMIT, Bridge, ClientState, FinalTLSChecks
from mitten_rule_hooks import MAP_SAME_SOCKET_ERROR, RuleHooks
from mitten_tunnels import TunnelRows
from mitten_websocket import WebSocketHooks, install_websocket_relay

# A paused flow resumes unchanged after this many seconds.
PAUSE_TIMEOUT = 300.0
MAP_RESPONSE_HEADERS = {b"set-cookie", b"set-cookie2", b"strict-transport-security", b"alt-svc",
                        b"clear-site-data", b"nel", b"report-to", b"reporting-endpoints"}
OPEN_LISTENER = object()
CLIENT_RUN_HEADER = "X-Mitten-Client-Run"
CLIENT_RUN_MARKER = re.compile(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}")


class AllAppsBridge(RuleHooks, TunnelRows, WebSocketHooks, Bridge):
    """All Apps capture: the capture policy and the extension's routing, the classifier and tunnel rows, and
    saved rules (Map Local, Map Remote and breakpoints)."""

    def __init__(self):
        super().__init__()
        # The local mode spec and the socket the redirector acknowledges on.
        self.mode = None
        self.rules_path = None
        self.rules_socket = None
        self.final_tls_checks = FinalTLSChecks(self)
        self.saved_rules = ()
        self.rule_generation = 0
        self.saved_rule_bindings = {}
        self.mock_body_input = None
        self.rule_candidate = None
        self.mock_replies = {}
        self.mock_reply_bytes = 0
        self.mock_delays = {}
        self.simulations = {}
        self.simulation_attempts = {}
        self.changed_development_apps = {}
        self.paused = {}
        self.pause_timeout = PAUSE_TIMEOUT
        self.reset_timer = None
        # Capture everything: the current policy revision.
        self.policy = None
        self.classifier = Classifier(self)
        # Per client connection, by client ID: origin, destination, classification, reports.
        self.clients = {}
        # Counted TCP flows shown as tunnel rows, by flow ID.
        self.tunnels = {}
        # Intercepted connections and the grant each was intercepted under, by client ID.
        self.intercepted = {}
        # Waiters for the extension's acknowledgements: a revision number, or "quiesce".
        self.provider_waiters = {}
        self.provider_task = None
        # The routing part the extension last acknowledged, and whether a setPolicy is outstanding.
        self.acknowledged_routing = None
        self.scoped_localhost = False
        self.watches_ports = False
        self.policy_busy = False
        self.install_task = None
        self.installing_policy = None
        # After a quiesce that was not acknowledged, held flows are aborted rather than resumed.
        self.abort_holds = False
        # The single-name certificates of domain-only interceptions, by domain key.
        self.single_name = {}
        self.listener_port = None
        self.listener_credentials = None
        self.listener_only = False
        self.listener_clients = {}
        self.listener_specs = set()
        self.listener_generation = 0
        self.listener_task = None
        self.listener_parse_restore = None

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
        if (type(config) is not dict or not AllAppsBridge.valid_listener_port(config.get("port"))
                or not AllAppsBridge.valid_listener_authentication(config)):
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
                AllAppsBridge.listener_credential(config["password"]))

    def load(self, _loader):
        self.load_identity()
        scope = os.environ.get("MITTEN_CAPTURE_SCOPE")
        self.mode = os.environ.get("MITTEN_LOCAL_MODE")
        listener = os.environ.get("MITTEN_PROXY_LISTENER")
        self.listener_only = self.mode is None and listener is not None
        if (scope != "all" or not (self.mode == "local" and listener is None or self.listener_only)
                or self.listener_only and any(os.environ.get(name) for name in (
                    "MITTEN_PROJECT_CONFIG", "MITMPROXY_KEEP_REDIRECTOR"))):
            os._exit(1)
        if self.listener_only:
            config = self.read_listener_config(os.environ.get("MITTEN_LISTENER_CONFIG", ""))
            if (config is None or listener != f"127.0.0.1:{config['port']}"
                    or os.environ.get("MITTEN_RULES_SOCKET") or os.environ.get("MITTEN_ROUTING_FILE")
                    or os.environ.get("MITTEN_AUTH_SOCKET")):
                os._exit(1)
            self.listener_port = config["port"]
            self.listener_credentials = self.listener_auth(config)
            self.mode = self.listener_spec(self.listener_port)
            self.listener_specs.add(self.mode)
        # Revision 1 of the policy comes from the run's private file.
        self.policy = self.read_policy(os.environ.get("MITTEN_POLICY", ""))
        if self.policy is None:
            os._exit(1)
        if not self.listener_only:
            self.rules_path = os.environ["MITTEN_RULES_SOCKET"]
            self.rules_socket = socket.socket(socket.AF_UNIX)
            try:
                self.rules_socket.bind(self.rules_path)
                self.rules_socket.listen(1)
            except OSError:
                os._exit(1)
            self.rules_socket.setblocking(False)
        self.connect_app(os.environ["MITTEN_EVENT_SOCKET"])
        if self.listener_only:
            proxy = ctx.master.addons.get("proxyserver")
            failed = next((server for server in proxy.servers
                           if server.mode.full_spec == self.mode and getattr(server, "last_exception", None)), None) if proxy else None
            if failed is not None:
                reason = "addressInUse" if getattr(failed.last_exception, "errno", None) == errno.EADDRINUSE else "unavailable"
                self.send("diagnostic", category="listenerUnavailable", reason=reason)
                os._exit(1)
        # Provider 3.1/5 waits for the flow handshake: check the module has it before any routing starts.
        if not self.listener_only and not self.capable():
            self.send("diagnostic", category="versionMismatch")
            os._exit(1)
        # In All Apps mode stock NextLayer must never intercept a connection without a grant.
        if not self.classifier.install():
            self.send("diagnostic", category="classifierUnavailable")
            os._exit(1)
        from mitten_simulation_transport import install_simulation_transport
        install_simulation_transport()
        spool, limits, mock_bodies, key = body_settings()
        if mock_bodies:
            self.open_mock_bodies(mock_bodies, self.session, key)
        self.start_runtime(spool, limits, key)

    @staticmethod
    def listener_credential(password):
        return base64.b64encode(("mitten:" + password).encode("ascii"))

    @staticmethod
    def read_policy(path):
        """Revision 1 of the policy, from the private file the app wrote for this run, or None."""
        try:
            fd, _ = open_private(path, stat.S_IFREG)
        except (OSError, ValueError):
            return None
        try:
            with os.fdopen(fd, "rb", closefd=False) as source:
                raw = source.read(COMMAND_LIMIT + 1)
        except OSError:
            return None
        finally:
            os.close(fd)
        if len(raw) > COMMAND_LIMIT:
            return None
        try:
            return Policy.parse(json.loads(raw))
        except (ValueError, RecursionError, PolicyError):
            return None

    @staticmethod
    def capable():
        """Whether the native module has the flow handshake that provider 3.1/5 waits for."""
        try:
            import mitmproxy_rs
            import mitmproxy_rs.local
        except ImportError:
            return False
        stream, redirector = getattr(mitmproxy_rs, "Stream", None), getattr(mitmproxy_rs.local, "LocalRedirector", None)
        return all(callable(getattr(owner, name, None)) for owner, name in (
            (stream, "report_admitted"), (stream, "report_connected"), (stream, "report_stream_error"),
            (redirector, "provider_message")))

    def install_tls_policy(self):
        # A normal script hook runs before the stock TlsConfig hook. Append
        # this final decision without changing the TLS verification options.
        ctx.master.addons.add(self.final_tls_checks)
        from mitmproxy.net.http import http1
        original = http1.read_request_head

        def parse_with_original_target(lines):
            request = original(lines)
            request.mitten_target = (request.data.scheme, request.data.authority, request.data.path)
            return request

        self.listener_parse_restore = patch_once(http1, "read_request_head", parse_with_original_target)
        self.websocket_relay_restore = install_websocket_relay(self.websocket_queues)

    def command_handlers(self):
        return {**super().command_handlers(), "setRules": self.set_rules, "resume": self.resume_flow,
                "abort": self.abort_flow, "setPolicy": self.set_policy, "setListener": self.set_listener,
                "websocketControl": self.websocket_control}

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

    def set_policy(self, message):
        """Install the next policy revision. One at a time: the routing part goes to the extension and the
        answer waits for its acknowledgement; a revision with the same routing is answered at once. The
        engine decides decryption by the revision it has committed."""
        if self.policy_busy or self.listener_task is not None and not self.listener_task.done():
            raise CommandError("busy")
        try:
            policy = Policy.parse({key: value for key, value in message.items() if key not in ("v", "id", "type")})
        except PolicyError as error:
            raise CommandError(error.args[0]) from None
        if (policy.revision <= self.policy.revision
                or policy.development != self.development_policy):
            raise CommandError("invalidPolicy")
        if policy.localhost_ports and not self.scoped_localhost:
            raise CommandError("localhostUnsupported")
        if policy.watched_ports and not self.watches_ports:
            raise CommandError("watchedPortsUnsupported")
        if self.listener_only or policy.routing_part() == self.acknowledged_routing:
            self.acknowledged_routing = policy.routing_part()
            self.commit_policy(policy)
            return False
        redirector = self.redirector()
        if redirector is None:
            raise CommandError("providerUnavailable")
        # The old routing can still admit connections until the provider answers.
        # Fence revoked holds as soon as we accept the replacement.
        self.installing_policy = policy
        self.cancel_revoked_mock_delays(policy)
        self.cancel_revoked_breakpoints(policy)
        self.cancel_revoked_simulations(policy)
        self.fence_websocket_controls()
        self.policy_busy = True
        self.install_task = self.loop.create_task(self.install_policy(message["id"], policy, redirector))
        return True

    async def install_policy(self, ident, policy, redirector):
        def send():
            # The app may have gone since the command started: never send a routing change then.
            if self.capture_ending():
                raise RuntimeError("capture ending")
            redirector.set_intercept(routing_actions(os.getpid(), policy))

        installed = await self.provider_update(policy.revision, send)
        self.policy_busy = False
        self.install_task = None
        self.installing_policy = None
        if self.capture_ending():
            # Nothing commits once the app has gone: the quiesce that follows ends the lease.
            return
        if not installed:
            # The routing may or may not be in force: stop capture, so every app goes direct.
            self.answer(ident, "providerTimeout")
            self.send("diagnostic", category="providerTimeout")
            self.cancel_mock_delays()
            self.cancel_simulations(abort=True)
            self.master.shutdown()
            return
        self.acknowledged_routing = policy.routing_part()
        self.commit_policy(policy)
        self.answer(ident)

    def commit_policy(self, policy):
        unwatched = self.policy.watched_ports - policy.watched_ports if self.policy is not None else frozenset()
        self.policy = policy
        self.cancel_revoked_mock_delays(policy)
        self.cancel_revoked_breakpoints(policy)
        self.cancel_revoked_simulations(policy)
        self.fence_websocket_controls()
        if self.development_policy:
            # Rules are bound to the grant at publication. Revocation permanently retires that
            # snapshot's authorization, even if the same app is approved again in this run.
            self.saved_rule_bindings = {
                (app, port): grant for (app, port), grant in self.saved_rule_bindings.items()
                if policy.binding(app, port) and policy.apps[app] == grant
            }
            rules = tuple(rule for rule in self.saved_rules
                          if rule.app is None or (rule.app, rule.localhost_port) in self.saved_rule_bindings)
            if rules != self.saved_rules:
                self.rule_generation += 1
                self.saved_rules = rules
            self.changed_development_apps = {
                app: grant for app, grant in self.changed_development_apps.items()
                if app in policy.https_apps and policy.apps[app] == grant
            }
        # Disabling a grant closes the intercepted connections that only it allowed; clients reconnect tunnelled.
        for client_id, basis in list(self.intercepted.items()):
            if not self.still_granted(basis):
                self.close_client(client_id)
        # The same goes for connections that only a watched port routed here; clients reconnect directly.
        for client_id, info in list(self.clients.items()):
            if self.watch_routed(info) and info.localhost_port in unwatched:
                self.close_client(client_id)

    @staticmethod
    def watch_routed(info):
        """Whether only a watched port can have routed this connection: the extension stamps any other
        loopback connection it routes with the grant that allowed it."""
        return info is not None and info.localhost_port is not None and not info.origin.get("grant")

    def watch_granted(self, info, policy=None):
        policy = policy if policy is not None else self.policy
        return policy is not None and self.watch_routed(info) and info.localhost_port in policy.watched_ports

    def still_granted(self, basis, policy=None):
        policy = policy if policy is not None else self.policy
        kind, value, binding = basis
        if kind == "app":
            return (policy.apps.get(value) == binding and value in policy.https_apps
                    and value not in self.changed_development_apps
                    if isinstance(binding, dict) else policy.binding(value) == binding)
        if kind == "localhost":
            entry, port = binding
            return (policy.localhost_https and policy.localhost_ports.get(value) == port
                    and policy.apps.get(value) == entry)
        if kind == "localhostHTTP":
            entry, port = binding
            return policy.localhost_ports.get(value) == port and policy.apps.get(value) == entry
        if kind == "service":
            return policy.services.get(value) == binding
        if kind == "inspectionApp":
            return policy.inspection_apps.get(value) == binding
        return value in policy.https_domains

    def websocket_visible(self, flow):
        policy = self.installing_policy or self.policy
        if (policy is None or policy.paused or self.policy.paused or self.capture_ending() or self.silent(flow)):
            return False
        client = flow.client_conn
        info = self.clients.get(client.id)
        if info is None or info.hidden:
            return False
        if self.is_listener(client):
            state = self.listener_clients.get(client.id)
            if (state is None or state["generation"] != self.listener_generation or not self.active_listener(client)):
                return False
        basis = self.intercepted.get(client.id)
        return self.still_granted(basis, policy) if basis is not None else info.kind != "intercepted"

    @property
    def development_policy(self):
        return self.policy is not None and self.policy.development

    def development_app(self, client):
        info = self.client_info(client.id)
        origin = info.origin
        path = origin.get("path")
        port = info.localhost_port
        if port is not None:
            app = origin.get("grant")
            grant = self.policy.apps.get(app)
            if (not grant or self.policy.localhost_ports.get(app) != port
                    or origin.get("team") != grant["binding"] or path != grant["developmentCode"]["path"]):
                return None
        else:
            grant = self.policy.development_clients.get(path)
        if not grant or system_process(path) or (port is None and grant["app"] in self.changed_development_apps):
            return None
        app = grant["app"]
        approved = grant["developmentCode"]["cdHash"]
        actual = self.client_code_hash(origin.get("pid"), origin.get("pidVersion"))
        if actual == approved:
            # The provider supplied this path and process generation on an
            # ordinary routed TCP connection. The CDHash binds the running
            # executable to the CodeDirectory of the approved signed bundle.
            return app
        if actual is not None and port is None:
            self.changed_development_apps[app] = grant
            self.saved_rule_bindings.pop((app, None), None)
            self.send("diagnostic", category="developmentAppChanged", host=app, reason=approved)
            for ident, basis in list(self.intercepted.items()):
                if not self.still_granted(basis):
                    self.loop.call_soon(self.close_client, ident)
        return None

    client_code_hash = staticmethod(running_code_hash)

    # The provider, a Network Extension, runs as root and sends the routing acknowledgement.
    rules_peer_uid = staticmethod(peer_uid)

    def close_client(self, client_id):
        for flow_id, flow in list(self.followed.items()):
            if flow.client_conn.id == client_id and "mitten_stream_end" in flow_metadata(flow):
                flow.metadata["mitten_stream_revoked"] = True
                self.end_stream_window(flow_id)
        self.cancel_simulations(client_id, abort=True)
        self.intercepted.pop(client_id, None)
        self.close_websocket_client(client_id)
        # Abort held requests and responses before the close can race a late resume.
        for pause in tuple(self.paused.values()):
            if pause.flow.client_conn.id == client_id:
                self.release(pause.flow.id, "revoked", abort=True)
        super().close_client(client_id)

    @staticmethod
    def redirector():
        """The pinned engine's local redirector, or None (not local mode)."""
        try:
            from mitmproxy.proxy.mode_servers import LocalRedirectorInstance
        except ImportError:
            return None
        return getattr(LocalRedirectorInstance, "_server", None)

    async def provider_update(self, key, send):
        """Send one update to the extension and wait PROVIDER_LIMIT for its acknowledgement."""
        waiter = self.loop.create_future()
        self.provider_waiters[key] = waiter
        try:
            send()
            return await asyncio.wait_for(waiter, PROVIDER_LIMIT)
        except (asyncio.TimeoutError, OSError, ValueError, RuntimeError):
            return False
        finally:
            if self.provider_waiters.get(key) is waiter:
                del self.provider_waiters[key]

    async def read_provider(self, redirector):
        """Resolve waiters from the extension's acknowledgements until its control channel closes."""
        try:
            while (message := await redirector.provider_message()) is not None:
                revision, quiesced = message
                waiter = self.provider_waiters.get("quiesce" if quiesced else revision)
                if waiter is not None and not waiter.done():
                    waiter.set_result(True)
        except Exception:
            pass
        for waiter in list(self.provider_waiters.values()):
            if not waiter.done():
                waiter.set_result(False)

    def stop_without_app(self):
        """Resume every paused flow unchanged once the extension has quiesced, then stop."""
        if self.listener_only:
            self.release_and_stop()
            return
        redirector = self.redirector()
        if redirector is None:
            self.release_and_stop()
            return
        if self.install_task is not None:
            self.install_task.cancel()
        # Held flows stay held until the extension has acknowledged the quiesce: no timer releases one first.
        for pause in self.paused.values():
            pause.timer.cancel()
        for control in self.websocket_controls.values():
            control.timer.cancel()
        self.loop.create_task(self.wind_down(redirector))

    async def wind_down(self, redirector):
        """Quiesce the extension, then release held flows unchanged and stop.

        The extension stops claiming new flows and latches that, and acknowledges it; only then are
        held flows released, so a released request cannot race a still-routing extension. Without the
        acknowledgement within PROVIDER_LIMIT the engine stops at once (the extension fails open)."""
        quiesced = await self.provider_update("quiesce", lambda: redirector.set_intercept(
            f"!{os.getpid()},mitten:quiesce"))
        if not quiesced:
            # The extension may still route: never resume a held flow into it. done() aborts them.
            self.abort_holds = True
            self.master.shutdown()
            return
        # The extension claims no new flows: every connection it admitted keeps the grace to finish.
        proxy = ctx.master.addons.get("proxyserver")
        self.release_and_stop(open_clients=set(proxy.connections) if proxy else set())

    def release_and_stop(self, open_clients=frozenset()):
        released = [self.release(flow_id, "closed") for flow_id in list(self.paused)]
        clients = {pause.flow.client_conn.id for pause in released} | set(open_clients)
        super().release_and_stop(clients | self.release_websocket_controls())

    async def running(self):
        proxy = ctx.master.addons.get("proxyserver")
        servers = list(proxy.servers) if proxy else []
        expected = {self.mode}
        if not self.listener_only and self.listener_port is not None:
            expected.add(self.listener_spec(self.listener_port))
        if {server.mode.full_spec for server in servers} != expected or not all(server.is_running for server in servers):
            self.abort_start("listenerUnavailable" if self.listener_only else "localModeUnavailable",
                             **({"reason": "addressInUse"} if self.listener_only else {}))
            return
        if self.listener_only:
            self.acknowledged_routing = self.policy.routing_part()
            self.send_ready(mode="proxyListener", listenerPort=self.listener_port)
            return
        try:
            rs_version = importlib.metadata.version("mitmproxy_rs")
        except importlib.metadata.PackageNotFoundError:
            # The upstream frozen executable omits wheel distribution metadata.
            rs_version = None
        if rs_version not in (None, "0.12.16"):
            self.abort_start("versionMismatch")
            return
        try:
            capabilities = await asyncio.wait_for(self.wait_for_rules(), timeout=5) or 0
        except (TimeoutError, OSError, ValueError):
            self.abort_start("rulesUnavailable")
            return
        self.scoped_localhost, self.watches_ports = capabilities >= 1, capabilities >= 2
        if not self.scoped_localhost:
            self.policy.localhost_ports = {}
        if not self.watches_ports:
            self.policy.watched_ports = frozenset()
        self.acknowledged_routing = self.policy.routing_part()
        redirector = self.redirector()
        if redirector is not None:
            self.provider_task = self.loop.create_task(self.read_provider(redirector))
        self.send_ready(**({"scopedLocalhost": True} if self.scoped_localhost else {}),
                        **({"watchedPorts": True} if self.watches_ports else {}))

    async def wait_for_rules(self):
        """Wait for the extension to install revision 1. Returns how many capabilities it names: scoped
        localhost, then watched ports."""
        peer, _ = await self.loop.sock_accept(self.rules_socket)
        expected = (self.session + "\n").encode("ascii")
        scoped = expected + b"scoped-localhost\n"
        accepted = (expected, scoped, scoped + b"watched-ports\n")
        limit = len(accepted[-1])
        with peer:
            # Another process of this user could connect first; only the root provider may acknowledge.
            if self.rules_peer_uid(peer) != 0:
                raise ValueError("Unexpected redirector acknowledgement peer")
            message = bytearray()
            while len(message) <= limit:
                chunk = await self.loop.sock_recv(peer, limit + 1 - len(message))
                if not chunk:
                    break
                message.extend(chunk)
            if message not in accepted:
                raise ValueError("Incorrect redirector acknowledgement")
            return accepted.index(message)

    def connection_fields(self, client, server):
        """origin, destination and upstream for an event: who made the connection, where it was going,
        and the engine's own upstream socket once connected (for attribution)."""
        fields = {}
        info = self.clients.get(client.id)
        if info is not None:
            if info.origin:
                fields["origin"] = info.origin
            if info.destination:
                fields["destination"] = info.destination
        if self.is_listener(client):
            fields["source"] = "proxyListener"
            peer = format_address(getattr(client, "peername", None))
            if peer:
                fields["peer"] = peer
            state = self.listener_clients.get(client.id)
            if state is not None and (marker := state.get("client_run_marker")) is not None:
                fields["clientRunMarker"] = marker
        fields.update(super().connection_fields(client, server))
        return fields

    @staticmethod
    def client_stream(client, handler):
        transport = client_transport(client, handler)
        return transport.writer if transport else None

    def connection_info(self, client, stream):
        """What the extension verified about a new client connection, kept for its events."""
        if self.is_listener(client):
            info = ClientState(hidden=self.policy is not None and self.policy.paused)
            self.clients[client.id] = info
            self.listener_clients[client.id] = {"target": None, "dial_targets": set(),
                                                "tunnel": None, "key": None,
                                                "generation": self.listener_generation}
            return info
        def extra(name):
            try:
                return stream.get_extra_info(name)
            except Exception:
                return None
        origin = {}
        executable = None
        for key, name in (("pid", "pid"), ("pidVersion", "pid_version"), ("path", "process_name"),
                          ("signingID", "signing_identifier"), ("team", "team_id"), ("grant", "granted_identity"),
                          ("policyRevision", "policy_revision"), ("flowID", "flow_id")):
            value = extra(name) if stream is not None else None
            if key == "path" and valid_path(value) and safe_text(value, 4096) == value:
                executable = value
            if type(value) is str:
                value = safe_text(value, 4096)
            if value not in (None, ""):
                origin[key] = value
        endpoint = extra("remote_endpoint") if stream is not None else None
        destination = format_address(endpoint) or format_address(client.sockname)
        local = loopback_address(endpoint)
        hidden = self.policy is not None and self.policy.paused
        pid, version = origin.get("pid"), origin.get("pidVersion")
        if not (type(pid) is int and pid > 0 and type(version) is int and 0 <= version < 2**32):
            executable = None
        info = ClientState(origin=origin, destination=destination, stream=stream, hidden=hidden,
                           localhost_port=local[1] if local else None, verified_executable=executable)
        self.clients[client.id] = info
        return info

    def client_info(self, client_id):
        """The state of a client connection, or a blank one for a connection the engine does not know."""
        return self.clients.get(client_id) or ClientState()

    def report(self, client, status, message=None):
        """Tell the extension the upstream outcome of a routed connection, once."""
        info = self.clients.get(client.id)
        if info is None or info.reported:
            return
        info.reported = True
        report = getattr(info.stream, "report_connected", None)
        if callable(report):
            try:
                report(status, message)
            except Exception:
                pass

    def client_connected(self, client):
        handler = self.connection_handler(client)
        if not handler or client.transport_protocol != "tcp":
            return
        stream = self.client_stream(client, handler)
        info = self.connection_info(client, stream)
        # The engine's event loop has admitted the connection: the extension now waits for its status.
        admitted = getattr(stream, "report_admitted", None)
        if callable(admitted):
            try:
                admitted()
            except OSError:
                client.error = "Provider closed before admission"
                return
        context = handler.layer.context
        if self.is_listener(client):
            # Regular mode's default eager dial would reach a CONNECT target before http_connect.
            context.options = copy.copy(context.options)
            context.options.connection_strategy = "lazy"
        if mode_name(client) == "local" and context.options.connection_strategy != "eager":
            # The extension opens the app's flow only after the upstream status, which only an eager dial
            # produces; a configured lazy strategy would make every flow wait out its deadline. Only the
            # explicit lazy routes below report early.
            context.options = copy.copy(context.options)
            context.options.connection_strategy = "eager"
        if self.development_policy:
            self.development_client_connected(client, info, context)

    def development_client_connected(self, client, info, context):
        """Dial lazily, and report the connection at once, when a published saved rule may answer it."""
        app = self.development_app(client)
        port = info.localhost_port
        if app and self.saved_rule_bindings.get((app, port)) == self.policy.apps[app] and any(
                rule.enabled and rule.app == app and rule.localhost_port == port
                and (rule.mapped_origin is not None or info.destination in rule.addresses)
                for rule in self.saved_rules):
            context.options = copy.copy(context.options)
            context.options.connection_strategy = "lazy"
            self.report(client, "connected")

    def server_connected(self, data):
        if data.server is self.own_server(data.client):
            self.report(data.client, "connected")

    def server_connect_error(self, data):
        if data.server is self.own_server(data.client):
            self.report(data.client, dial_status(data.server.error), safe_text(data.server.error or "", 512))

    def upstream_failed(self, client, server, error):
        info = self.clients.get(client.id)
        if info is None:
            return
        # An idle HTTP connection might be reused with a new server socket. An incomplete response
        # and a counted raw connection must end with the actual transport error.
        responding = any(flow.server_conn is server for flow in self.responding.values())
        awaiting_classification = info.kind is None
        if not responding and not awaiting_classification and info.kind not in ("tcp", "tls"):
            return
        info.upstream_error = (server, str(error))
        report = getattr(info.stream, "report_stream_error", None)
        if callable(report):
            try:
                report()
            except OSError:
                pass

    def upstream_error(self, flow):
        failure = self.client_info(flow.client_conn.id).upstream_error
        return failure[1] if failure and failure[0] is flow.server_conn else None

    def own_server(self, client):
        """The server connection a routed client's handshake waits for: its own destination."""
        handler = self.connection_handler(client)
        return handler.layer.context.server if handler else None

    def client_disconnected(self, client):
        self.close_websocket_client(client.id, peer_details=True)
        self.cancel_mock_delays(client.id)
        self.cancel_simulations(client.id, abort=True)
        for reply in tuple(self.mock_replies.values()):
            if reply.flow.client_conn.id == client.id and not reply.sending:
                reply.release()
        if (info := self.clients.get(client.id)) and (idle := info.take_idle_tunnel()) is not None:
            self.tcp_end(idle)
        self.end_bodies(client)
        self.listener_clients.pop(client.id, None)
        self.clients.pop(client.id, None)
        self.intercepted.pop(client.id, None)
        self.classifier.forget(client.id)
        # The proxy records the disconnection as the flow's error once it resumes.
        for flow_id, pause in list(self.paused.items()):
            if pause.flow.client_conn.id == client.id:
                self.release(flow_id, "clientClosed")
        self.forget_closing(client)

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
        flow.metadata["mitten_refused"] = True
        fields = {"Proxy-Authenticate": 'Basic realm="Mitten Proxy Listener"'} if status == 407 else {}
        flow.response = http.Response.make(status, b"", fields)

    def listener_admit(self, flow, *, connect=False):
        request, client = flow.request, flow.client_conn
        state = self.listener_clients.get(client.id)
        if (state is None or state["generation"] != self.listener_generation
                or not self.active_listener(client) or self.capture_ending()):
            self.listener_refusal(flow, 403)
            return False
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
        if not self.is_listener(flow.client_conn) or flow.metadata.get("mitten_refused"):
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

    def refuse(self, flow):
        """Check the scope of every intercepted request before emitting headers or keeping its body."""
        info = self.clients.get(flow.client_conn.id)
        granted = info.domain_only if info else None
        if granted is None:
            if self.development_policy and info and info.kind == "intercepted":
                basis = self.intercepted.get(flow.client_conn.id)
                if (basis is None or not self.still_granted(basis)
                        or basis.kind in ("app", "localhost") and self.development_app(flow.client_conn) != basis.value):
                    self.reject_request(flow)
                    # A different grant may apply when the client reconnects. This
                    # connection's certificate was issued under the old app grant.
                    self.loop.call_soon(self.close_client, flow.client_conn.id)
                    return True
            return False
        authorities = request_authorities(flow.request)
        basis = self.intercepted.get(flow.client_conn.id)
        if self.development_policy and (basis is None or not self.still_granted(basis)):
            self.reject_request(flow)
            return True
        # Every authority must name the granted key; none at all, or one that does not parse, is refused.
        service = info.development_service
        port = int(service["endpoint"].rsplit(":", 1)[1]) if service else None
        if authorities and all(self.granted_authority(authority, granted, port) for authority in authorities):
            return False
        self.reject_request(flow)
        return True

    @staticmethod
    def granted_authority(authority, granted, port):
        if port is not None:
            if not isinstance(authority, str) or not authority.isascii():
                return False
            match = AUTHORITY.fullmatch(authority)
            if match is None or match["port"] is not None and int(match["port"]) != port:
                return False
        return authority_key(authority) == granted

    def requestheaders(self, flow):
        if self.is_listener(flow.client_conn) and not self.listener_admit(flow):
            return
        if self.refuse(flow):
            return
        metadata = getattr(flow, "metadata", None)
        if metadata is None:
            metadata = flow.metadata = {}
        hidden = self.policy is not None and self.policy.paused
        conditional_rules = any(rule.app is None and rule.enabled and rule.conditions is not None
                                for rule in self.saved_rules)
        inspect_target = not hidden or conditional_rules or any(
            rule.app is None and rule.enabled and rule.mapped_origin is not None for rule in self.saved_rules)
        target = self.any_app_rule_target(flow) if inspect_target else None
        if hidden:
            # Pause: a flow that starts now sends no events and keeps no body. Mocks and maps still apply.
            metadata["mitten_hidden"] = True
        else:
            self.follow_body(flow, "request", flow.request)
            snapshot = self.request_head(flow)
            if target is not None:
                metadata["mitten_any_app_target"] = True
                # An origin can answer before a streamed upload reaches the request hook.
                if rule := self.select_web_rule(flow, target, request_eligible=False, header_evidence=True):
                    metadata["mitten_early_response_rule"] = rule
        map_binding = self.development_requestheaders(flow) if self.development_policy else None
        any_app_map = target is not None and self.map_request_form(flow.request)
        simulation_eligible = not hidden and target is not None and self.simulation_eligible(flow)
        if any_app_map or simulation_eligible or target is not None and conditional_rules:
            self.apply_web_header_rule(flow, target, simulation_eligible=simulation_eligible)
        simulated = metadata.get("mitten_simulation_winner")
        if simulated:
            metadata.pop("mitten_early_response_rule", None)
        if any_app_map and self.is_listener(flow.client_conn) and not metadata.get("mitten_map_error"):
            if (mapped := metadata.get("mitten_mapped")) is not None:
                self.listener_clients[flow.client_conn.id]["dial_targets"].add((mapped.host, mapped.port))
        if not hidden:
            fields = self.request_fields(flow)
            if target is not None and (executable := self.client_info(flow.client_conn.id).verified_executable):
                fields["ruleExecutablePath"] = executable
            if map_binding:
                fields["mapRemoteBinding"] = map_binding
            if any_app_map:
                fields["anyAppMapRemoteEligible"] = True
            if simulation_eligible:
                fields["anyAppSimulationEligible"] = True
            self.send("request", **fields, **self.streamed(flow), request=snapshot)
            if simulated:
                metadata["mitten_simulation_head_sent"] = True

    def request(self, flow):
        metadata = flow_metadata(flow)
        if metadata.get("mitten_request_rewrite_done"):
            return
        selected = metadata.pop("mitten_selected_rule", None)
        deferred = flow.__dict__.pop("_mitten_deferred_generation", None)
        deferred_scoped = flow.__dict__.pop("_mitten_deferred_scoped", None)
        deferred_simulation = flow.__dict__.pop("_mitten_deferred_simulation", False)
        if metadata.get("mitten_mapped"):
            original_trailers = flow.request.trailers
            flow.request.trailers = None
            if not metadata.get("mitten_hidden"):
                snapshot = {"body": body(flow.request)}
                if original_trailers:
                    snapshot["replayUnsupported"] = "Request trailers are not supported for replay."
                self.send("request", flowID=flow.id, **self.streamed(flow), **self.rule_decision_fields(flow), request=snapshot)
                self.store_body(flow, "request", flow.request)
            flow.__dict__.pop("_mitten_condition_evidence", None)
            return
        if metadata.get("mitten_refused") or self.development_policy and self.refuse(flow):
            flow.__dict__.pop("_mitten_condition_evidence", None)
            return
        hidden = metadata.get("mitten_hidden")
        original_snapshot = self.request_body(flow) if not hidden else None
        response_started = getattr(flow, "response", None) is not None
        simulated = metadata.get("mitten_simulation_winner", False)
        binding, scoped = None, simulated
        if self.development_policy and not simulated:
            if deferred is None:
                binding, scoped = self.development_request(flow, selected)
            else:
                binding, scoped = self.development_request(flow, selected, deferred=deferred,
                                                           deferred_scoped=deferred_scoped)
        target = self.any_app_rule_target(flow)
        buffered = target is not None and self.rule_eligible(flow)
        request_eligible = buffered and not response_started
        rewrite = None
        selection_current = deferred is None or deferred == self.rule_generation
        if request_eligible and not scoped and getattr(flow, "response", None) is None and selection_current:
            rule = self.select_web_rule(flow, target, request_eligible=True, simulation_eligible=deferred_simulation,
                                        deferred_body=deferred is not None)
            if rule is not None and rule.simulation is not None and not self.simulation_eligible(flow):
                rule = None
            if rule is not None:
                if rule.simulation is not None and not hidden and not rule.simulation.upload_bytes_per_second:
                    self.start_simulation(flow, rule, True, target=target, at_headers=False)
                    metadata["mitten_simulation_head_sent"] = True
                elif rule.mock is not None:
                    self.apply_saved_mock(flow, rule)
                elif rule.phases:
                    flow.metadata["mitten_breakpoint"] = (rule, None)
                elif rule.rewrite is not None and not hidden:
                    if rule.rewrite.phase == "response":
                        flow.metadata["mitten_response_rewrite"] = rule
                    else:
                        rewrite = rule
        elif (not hidden and target is not None and not buffered and not scoped
              and selection_current and self.select_web_rule(flow, target, request_eligible=False) is None):
            # A request-only rewrite may explain why it could not act, but cannot displace
            # a rule eligible to act on the response to this upload.
            rewrite = self.select_web_rule(flow, target, request_eligible=True, request_rewrite_only=True)
        if not hidden:
            fields = {"anyAppMockEligible": True} if request_eligible else {}
            if self.development_policy:
                fields["developmentMockBinding"] = binding
            if rewrite is None:
                if not simulated and metadata.get("mitten_simulation_winner"):
                    fields.update(self.rule_decision_fields(flow))
                self.send("request", flowID=flow.id, **self.streamed(flow), request=original_snapshot, **fields)
            else:
                flow.metadata["mitten_request_rewrite_done"] = True

                def snapshot(current):
                    return dict(self.request_fields(current), **self.streamed(current), **fields,
                                request={**self.request_head(current), **self.request_body(current)})

                self.send("request", **self.rewrite_fields(flow, rewrite, "request", snapshot))
            if not self.pause(flow, "request"):
                self.store_body(flow, "request", flow.request)
        flow.__dict__.pop("_mitten_condition_evidence", None)

    def request_fields(self, flow):
        return {**super().request_fields(flow), **self.rule_decision_fields(flow)}

    def send_error(self, flow, ended, reason):
        fields = self.request_fields(flow)
        decision = fields.get("ruleDecision")
        if decision is not None and decision["action"] == "mapRemote" and decision["outcome"] == "routed":
            fields["ruleDecision"] = dict(decision, outcome="failed")
        self.send("error", **fields, **self.streamed(flow), **self.stream_end_fields(flow),
                  ended=ended, reason=reason)

    def stream_response_early(self, flow):
        metadata = flow_metadata(flow)
        # These actions still need their stock buffering decision. A streamed body already cannot
        # be held or rewritten. Preserve that behavior if the runtime switches after its threshold.
        if (metadata.get("mitten_response_rewrite") or metadata.get("mitten_early_response_rule")
                or (metadata.get("mitten_simulation_winner")
                    and (metadata.get("mitten_rule_decision") or {}).get("outcome") != "passedThrough")):
            return False
        selected = metadata.get("mitten_breakpoint")
        return selected is None or "response" not in selected[0].phases

    def stream_window_visible(self, flow):
        if not super().stream_window_visible(flow) or flow_metadata(flow).get("mitten_stream_revoked"):
            return False
        # Fence a revoked interception even during the change of routing policy.
        client = flow.client_conn
        if self.is_listener(client):
            state = self.listener_clients.get(client.id)
            if (state is None or state["generation"] != self.listener_generation
                    or not self.active_listener(client)):
                return False
        basis = self.intercepted.get(client.id)
        if basis is not None:
            return self.still_granted(basis, self.installing_policy or self.policy)
        info = self.clients.get(client.id)
        return info is None or info.kind != "intercepted"

    def responseheaders(self, flow):
        if flow.metadata.get("mitten_mapped"):
            strip_map_headers(flow.response, MAP_RESPONSE_HEADERS)
        super().responseheaders(flow)

    def response(self, flow):
        self.responding.pop(flow.id, None)
        self.end_stream_window(flow.id, flush=True)
        if flow.metadata.get("mitten_mapped"):
            flow.response.trailers = None
        if self.silent(flow) or flow_metadata(flow).get("mitten_stream_terminated"):
            return
        if failure := self.upstream_error(flow):
            from mitmproxy.flow import Error
            flow.error = Error(failure)
            self.error(flow)
            return
        # Map Remote has already routed a mapped flow, and no rule holds it.
        eligible = (flow.metadata.get("mitten_any_app_target") and not flow.metadata.get("mitten_mapped")
                    and self.any_app_hold_eligible(flow, "response"))
        fields = {"anyAppResponseBreakpointEligible": True} if eligible else {}
        rewrite = flow.metadata.pop("mitten_response_rewrite", None)
        early = flow.metadata.pop("mitten_early_response_rule", None)
        if early and not flow.metadata.get("mitten_mapped") and not self.rule_eligible(flow):
            if early.rewrite is not None:
                rewrite = early
            else:
                flow.metadata["mitten_breakpoint"] = (early, None)
        if rewrite is not None and not flow.metadata.get("mitten_mocked"):
            def snapshot(current):
                return dict(self.response_fields(current), **fields)

            self.send("response", **self.rewrite_fields(flow, rewrite, "response", snapshot))
        else:
            self.send_response(flow, **fields)
        if not self.pause(flow, "response"):
            self.store_body(flow, "response", flow.response)

    def error(self, flow):
        flow.__dict__.pop("_mitten_condition_evidence", None)
        flow.__dict__.pop("_mitten_deferred_generation", None)
        flow.__dict__.pop("_mitten_deferred_scoped", None)
        flow.__dict__.pop("_mitten_deferred_simulation", None)
        self.finish_mock_delay(flow.id)
        self.cancel_simulation(flow.id, abort=True)
        reply = self.mock_replies.get(flow.id)
        if reply is not None and not reply.sending:
            reply.release()
        self.responding.pop(flow.id, None)
        self.end_stream_window(flow.id, flush=True)
        metadata = flow_metadata(flow)
        if metadata.get("mitten_map_error") == MAP_SAME_SOCKET_ERROR and not flow.request.is_http2:
            self.close_writer_after_kill(flow.client_conn)
        if self.silent(flow) or metadata.get("mitten_stream_terminated"):
            return
        reason = metadata.get("mitten_map_error", flow.error.msg)
        self.send_error(flow, flow.error.timestamp, safe_text(reason, 2048))
        # A body cut off by the error keeps the prefix that arrived.
        self.unfollow(flow.id)

    def tls_start_client(self, tls_start):
        """A domain-only interception names only its domain key, so a conforming HTTP/2 client does not
        coalesce another authority onto the connection. TlsConfig leaves a context set here alone."""
        info = self.clients.get(tls_start.context.client.id)
        key = info.domain_only if info else None
        if key is None or tls_start.ssl_conn is not None:
            return
        tlsconfig = ctx.master.addons.get("tlsconfig")
        if tlsconfig is None:
            return
        entry = self.single_name_entry(tlsconfig.certstore, key)
        if entry is None:
            return
        # TlsConfig builds the context as for any interception, with this single-name certificate.
        tlsconfig.get_cert = lambda _context: entry
        try:
            tlsconfig.tls_start_client(tls_start)
        finally:
            del tlsconfig.get_cert

    def single_name_entry(self, store, key):
        """A leaf for exactly this key, generated from Mitten's CA. The store's own lookup would prefer a
        configured or wildcard certificate, which can name more than the grant."""
        entry = self.single_name.get(key)
        if entry is not None:
            return entry
        from mitmproxy import certs
        from mitmproxy.addons import tlsconfig as stock
        name = stock._ip_or_dns_name(key[1:-1] if key.startswith("[") else key)
        cert = certs.dummy_cert(store.default_privatekey, store.default_ca._cert, str(name.value), [name], None)
        if [str(value.value) for value in cert.altnames] != [str(name.value)]:
            return None
        entry = certs.CertStoreEntry(cert=cert, privatekey=store.default_privatekey,
                                     chain_file=store.default_chain_file, chain_certs=store.default_chain_certs)
        if len(self.single_name) > 256:
            self.single_name.clear()
        self.single_name[key] = entry
        return entry

    def tls_failure(self, data, category):
        info = self.clients.get(data.context.client.id)
        if info is not None and info.hidden:
            return
        address = data.context.server.address
        host = data.conn.sni or (address[0] if address else "")
        self.send("diagnostic", category=category, host=safe_text(host, 512))

    def done(self):
        self.classifier.done()
        if self.listener_parse_restore is not None:
            self.listener_parse_restore()
            self.listener_parse_restore = None
        if self.websocket_relay_restore is not None:
            self.websocket_relay_restore()
            self.websocket_relay_restore = None
        self.release_websocket_controls(abort=self.abort_holds)
        self.cancel_mock_delays()
        self.cancel_simulations(abort=True)
        self.simulation_attempts.clear()
        if self.provider_task is not None:
            self.provider_task.cancel()
        if self.closed is not None:
            # Never leave a client waiting on a flow the stopped engine still holds.
            self.saved_rules = ()
            for reply in tuple(self.mock_replies.values()):
                reply.release()
            if self.mock_body_input is not None:
                self.mock_body_input.close()
                self.mock_body_input = None
            for flow_id in list(self.paused):
                self.release(flow_id, "stop", abort=self.abort_holds)
        super().done()
        if self.closed is not None:
            if self.final_tls_checks in self.master.addons:
                self.master.addons.remove(self.final_tls_checks)
            if self.rules_socket is not None:
                self.rules_socket.close()
                try:
                    os.unlink(self.rules_path)
                except FileNotFoundError:
                    pass

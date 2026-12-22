"""The capture policy (Policy) and the first layer decision on a routed All Apps connection (Classifier)."""
from dataclasses import dataclass
import json
import re
from typing import NamedTuple, Optional

from mitmproxy import ctx

from mitten_common import (SHA256_HEX, canonical_endpoint, could_be_tls, domain_key, mode_name, patch_once, valid_path,
                           valid_port)

CODE_HASH = re.compile(r"[0-9a-f]{40}")

# Capture everything: All Apps mode, the policy, the
# classifier, tunnel rows and the extension's flow handshake.
POLICY_IDENTITIES = 256
POLICY_ROOTS = 64
POLICY_DOMAINS = 512
POLICY_WATCHED_PORTS = 32
# The routing part of a policy, serialized, at every layer (app, helper, extension, engine).
ROUTING_LIMIT = 64 * 1024
# The classifier waits this long, or for this many bytes, for a complete ClientHello.
CLASSIFY_LIMIT = 2.0
CLASSIFY_BYTES = 16 * 1024
BINDING = re.compile(r"unsigned|apple|[0-9A-Z]{10}")
BUNDLE_ID = re.compile(r"[0-9A-Za-z.-]{1,255}")


class PolicyError(Exception):
    """A policy document the engine refuses. The app hears invalidPolicy."""

    def __init__(self):
        super().__init__("invalidPolicy")


class Basis(NamedTuple):
    """Why the committed policy lets the engine decrypt a connection: the kind of grant, the app or
    domain key it names, and the binding or policy entry it was granted with."""
    kind: str
    value: str
    binding: object


@dataclass(eq=False)
class Policy:
    """One revision of the capture policy. apps lists every identity with HTTPS enabled (or rules), each
    with the evidence it was approved with: bundle roots or the executable path, and the binding (the
    team ID verified when it was enabled, or unsigned). The routing part (granted apps and system) goes to
    the extension; the rest is the engine's decision part."""

    FIELDS = frozenset(("revision", "apps", "httpsApps", "httpsDomains", "system", "paused"))

    revision: int
    apps: dict
    https_apps: tuple
    https_domains: frozenset
    system: bool
    paused: bool
    development: bool = False
    services: Optional[dict] = None
    localhost_ports: Optional[dict] = None
    localhost_https: bool = False
    inspection_apps: Optional[dict] = None
    # Localhost ports captured for every client. The extension routes them without a grant.
    watched_ports: frozenset = frozenset()

    def __post_init__(self):
        self.services = self.services or {}
        self.localhost_ports = self.localhost_ports or {}
        self.inspection_apps = self.inspection_apps or {}
        self.development_clients = {
            entry["developmentCode"]["path"]: entry
            for app in self.https_apps if (entry := self.apps[app]).get("developmentCode")
        }

    @classmethod
    def parse(cls, document):
        """Validate a policy document (a setPolicy command without v, id and type). PolicyError otherwise."""
        if (type(document) is not dict or not cls.FIELDS <= document.keys()
                or document.keys() - cls.FIELDS - {"development", "httpsServices", "localhostPorts",
                                                   "localhostHTTPS", "inspectionApps", "watchedPorts"}):
            raise PolicyError
        revision, entries = document["revision"], document["apps"]
        https_apps, https_domains = document["httpsApps"], document["httpsDomains"]
        system, paused = document["system"], document["paused"]
        if (type(revision) is not int or not 1 <= revision < 2 ** 63 or type(entries) is not list
                or len(entries) > POLICY_IDENTITIES or type(https_apps) is not list
                or type(https_domains) is not list or len(https_domains) > POLICY_DOMAINS
                or type(system) is not bool or type(paused) is not bool):
            raise PolicyError
        development = document.get("development", False)
        if type(development) is not bool:
            raise PolicyError
        apps = {}
        for entry in entries:
            app = cls.entry(entry, development)
            if app in apps:
                raise PolicyError
            apps[app] = entry
        if (not all(type(app) is str and app in apps for app in https_apps)
                or len(set(https_apps)) != len(https_apps)):
            raise PolicyError
        if (not all(type(key) is str and domain_key(key) == key for key in https_domains)
                or len(set(https_domains)) != len(https_domains)):
            raise PolicyError
        if development and any(
                apps[app]["binding"] in ("unsigned", "apple") or "developmentCode" not in apps[app]
                for app in https_apps):
            raise PolicyError
        inspection_apps = {}
        inspection_entries = document.get("inspectionApps", [])
        if (type(inspection_entries) is not list or len(inspection_entries) > POLICY_IDENTITIES
                or "inspectionApps" in document and not development):
            raise PolicyError
        for entry in inspection_entries:
            app = cls.entry(entry)
            if app in inspection_apps:
                raise PolicyError
            inspection_apps[app] = entry
        ports = document.get("localhostPorts", {})
        localhost_https = document.get("localhostHTTPS", False)
        paths = set()
        if (type(ports) is not dict or type(localhost_https) is not bool
                or not development and ("localhostPorts" in document or "localhostHTTPS" in document)):
            raise PolicyError
        for app, port in ports.items():
            entry = apps.get(app)
            code = entry.get("developmentCode") if entry else None
            if not code or entry["binding"] in ("unsigned", "apple") or code["path"] in paths or not valid_port(port):
                raise PolicyError
            paths.add(code["path"])
        watched = document.get("watchedPorts", [])
        if (type(watched) is not list or len(watched) > POLICY_WATCHED_PORTS or watched and not development
                or not all(valid_port(port) for port in watched) or len(set(watched)) != len(watched)):
            raise PolicyError
        services = document.get("httpsServices", [])
        if type(services) is not list or len(services) > POLICY_DOMAINS or services and not development:
            raise PolicyError
        approved = {}
        for entry in services:
            if type(entry) is not dict or entry.keys() != {"domain", "endpoint", "leafSHA256"}:
                raise PolicyError
            host, endpoint, leaf = entry["domain"], entry["endpoint"], entry["leafSHA256"]
            if (type(host) is not str or not host.isascii() or domain_key(host) != host or host in approved
                    or type(endpoint) is not str or canonical_endpoint(endpoint) != endpoint
                    or type(leaf) is not str or not SHA256_HEX.fullmatch(leaf)):
                raise PolicyError
            approved[host] = entry
        policy = cls(revision, apps, tuple(https_apps), frozenset(https_domains), system, paused, development, approved,
                     ports, localhost_https, inspection_apps, frozenset(watched))
        try:
            routing_size = len(policy.routing())
        except UnicodeEncodeError:
            raise PolicyError from None
        if routing_size > ROUTING_LIMIT or development and len(policy.development_clients) != len(https_apps):
            raise PolicyError
        return policy

    @staticmethod
    def entry(entry, development=False):
        if type(entry) is not dict or type(entry.get("app")) is not str:
            raise PolicyError
        app, binding = entry["app"], entry.get("binding")
        if type(binding) is not str or not BINDING.fullmatch(binding):
            raise PolicyError
        if app.startswith("bundle:"):
            roots = entry.get("roots")
            required = {"app", "roots", "binding"}
            allowed = required | {"developmentCode"} if development else required
            if (not required <= entry.keys() <= allowed or not BUNDLE_ID.fullmatch(app[len("bundle:"):])
                    or type(roots) is not list or not 1 <= len(roots) <= POLICY_ROOTS
                    or len(set(map(str, roots))) != len(roots)
                    or not all(valid_path(root) and root.endswith(".app") for root in roots)):
                raise PolicyError
            if "developmentCode" in entry:
                code = entry["developmentCode"]
                if (type(code) is not dict or code.keys() != {"path", "cdHash"} or not valid_path(code["path"])
                        or not any(code["path"].startswith(root + "/") for root in roots)
                        or type(code["cdHash"]) is not str or not CODE_HASH.fullmatch(code["cdHash"])):
                    raise PolicyError
        elif app.startswith("path:"):
            path = app[len("path:"):]
            if entry.keys() != {"app", "executable", "binding"} or not valid_path(path) or entry["executable"] != path:
                raise PolicyError
        else:
            raise PolicyError
        return app

    def grants(self):
        return list(self.inspection_apps.values()) if self.development else [self.apps[app] for app in self.https_apps]

    def routing_part(self):
        """Compare the installed routing independently of observation-only revisions."""
        return self.routing(revision=1)

    def routing(self, revision=None):
        """The routing document the extension parses (its RoutingTable)."""
        document = {"v": 1, "revision": self.revision if revision is None else revision,
                    "system": self.system, "grants": self.grants()}
        if self.inspection_apps or self.localhost_ports or self.watched_ports:
            document["v"] = 4 if self.watched_ports else 3 if self.inspection_apps else 2
            document["localhost"] = [
                {"app": app, "team": entry["binding"], "port": self.localhost_ports[app], **entry["developmentCode"]}
                for app, entry in self.apps.items() if app in self.localhost_ports
            ]
        if self.watched_ports:
            document["watchedPorts"] = sorted(self.watched_ports)
        return json.dumps(document, sort_keys=True,
                          separators=(",", ":"), ensure_ascii=False).encode("utf-8")

    def binding(self, app, localhost_port=None):
        """The binding for this specific remote or localhost grant."""
        authorized = (app in self.https_apps if localhost_port is None
                      else self.localhost_ports.get(app) == localhost_port)
        return self.apps[app]["binding"] if authorized else None


def routing_actions(engine, policy):
    """The intercept actions that carry a routing update: comma-free, percent-encoded."""
    from urllib.parse import quote
    routing = quote(policy.routing().decode("utf-8"), safe="-._~")
    return f"!{engine},mitten:rev={policy.revision},mitten:routing={routing}"


class Classifier:
    """Owns the first layer decision on a routed All Apps TCP connection.

    The pinned NextLayer intercepts every connection that starts like TLS, and it asks for a decision
    only when data arrives. This wraps its _next_layer for the decision right after the mode layer:
    a server greeting or EOF makes a counted raw tunnel; a possible TLS record waits up to CLASSIFY_BYTES or
    CLASSIFY_LIMIT for a complete ClientHello, which the bridge's consent tunnels or intercepts; an
    unparseable or still incomplete one makes a counted raw tunnel of the bytes as they are; anything
    else gets the stock decision. A timer asks again once the deadline passes, through the connection
    handler's server_event with an empty DataReceived. Installed only when the pinned shapes match.
    """

    def __init__(self, bridge, modes=("local",)):
        self.bridge = bridge
        self.modes = modes
        self.addon = None
        self.original = None
        self.restores = []
        self.pending = {}

    def install(self):
        try:
            import inspect
            from mitmproxy.addons import next_layer as stock
            from mitmproxy.proxy import events, layer, layers, server
            from mitmproxy.proxy.layers import modes, tls
        except ImportError:
            return False
        addon = ctx.master.addons.get("nextlayer")
        original = getattr(addon, "_next_layer", None)
        handler = getattr(server, "ConnectionHandler", None)
        try:
            shapes = (
                callable(original) and list(inspect.signature(original).parameters) == ["context", "data_client", "data_server"]
                and handler is not None and inspect.iscoroutinefunction(handler.server_event)
                and list(inspect.signature(handler.server_event).parameters) == ["self", "event"]
                and list(inspect.signature(events.DataReceived).parameters) == ["connection", "data"]
                and inspect.isgeneratorfunction(modes.DestinationKnown.finish_start)
                and list(inspect.signature(modes.DestinationKnown.finish_start).parameters) == ["self"]
                and "ask_on_start" in inspect.signature(layer.NextLayer).parameters
                and inspect.isgeneratorfunction(layer.NextLayer._handle_event)
                and list(inspect.signature(layer.NextLayer._handle_event).parameters) == ["self", "event"]
                and inspect.isgeneratorfunction(layer.NextLayer._ask)
                and list(inspect.signature(layer.NextLayer._ask).parameters) == ["self"]
                and callable(getattr(tls, "parse_client_hello", None))
                and isinstance(getattr(stock, "NeedsMoreData", None), type)
                and all(hasattr(layers, name) for name in ("TCPLayer", "ServerTLSLayer", "ClientTLSLayer"))
                and all(hasattr(modes, name) for name in ("TransparentProxy", "ReverseProxy")))
        except (AttributeError, TypeError, ValueError):
            shapes = False
        if not shapes:
            return False
        self.events, self.layers, self.mode_layers = events, layers, (modes.TransparentProxy, modes.ReverseProxy)
        self.parse_client_hello, self.needs_more_data = tls.parse_client_hello, stock.NeedsMoreData
        self.addon, self.original = addon, original
        original_start = modes.DestinationKnown.finish_start
        original_handle = layer.NextLayer._handle_event

        def finish_start(mode):
            # The pinned mode starts its child only after an eager upstream dial completes.
            if self.owns(mode.context):
                mode.child_layer._ask_on_start = True
            return (yield from original_start(mode))

        def handle_event(child, event):
            yield from original_handle(child, event)
            if (isinstance(event, events.ConnectionClosed) and event.connection is child.context.server
                    and self.owns(child.context)):
                # NextLayer buffers upstream EOF without asking. A relay can replay that FIN now and
                # leave the client's sending side open. The upstream cannot send a handshake anymore.
                child.layer = self.decide(child.context, b"", b"", upstream_closed=True)
                yield from child._ask()

        self.restores = [patch_once(addon, "_next_layer", self.decide),
                         patch_once(modes.DestinationKnown, "finish_start", finish_start),
                         patch_once(layer.NextLayer, "_handle_event", handle_event)]
        return True

    def done(self):
        for restore in self.restores:
            if restore is not None:
                restore()
        self.restores = []
        self.addon = None
        for state in self.pending.values():
            state["timer"].cancel()
        self.pending.clear()

    def owns(self, context):
        client = context.client
        if self.bridge.is_listener(client):
            from mitmproxy.proxy.layers import http, modes
            layers = context.layers
            return (client.transport_protocol == "tcp" and len(layers) == 3
                    and isinstance(layers[0], modes.HttpProxy)
                    and isinstance(layers[1], http.HttpLayer)
                    and isinstance(layers[2], http.HttpStream)
                    and self.bridge.listener_clients.get(client.id, {}).get("tunnel") is not None)
        return (client.transport_protocol == "tcp"
                and mode_name(client) in self.modes
                and len(context.layers) == 1 and isinstance(context.layers[0], self.mode_layers))

    def decide(self, context, data_client, data_server, *, upstream_closed=False):
        if self.addon is None or not self.owns(context):
            return self.original(context, data_client, data_server)
        try:
            layer = self.classify(context, data_client, data_server, upstream_closed)
        except self.needs_more_data:
            self.defer(context.client, bool(data_client))
            raise
        self.forget(context.client.id)
        if (info := self.bridge.clients.get(context.client.id)) is not None:
            tunnel = isinstance(layer, self.layers.TCPLayer)
            if info.kind is None:
                info.kind = "tcp" if tunnel else "stock"
            if not tunnel and (idle := info.take_idle_tunnel()) is not None:
                self.bridge.discard_idle_tunnel(idle)
        return layer

    def classify(self, context, data_client, data_server, upstream_closed):
        state = self.pending.get(context.client.id)
        expired = state is not None and state["expired"]
        if data_server or upstream_closed:
            return self.bridge.tunnel_layer(context, None)
        if not data_client:
            if expired:
                self.bridge.show_idle_tunnel(context)
            raise self.needs_more_data
        if could_be_tls(data_client):
            # Only the first CLASSIFY_BYTES count, however the bytes arrived: a ClientHello that needs more
            # is relayed raw.
            try:
                hello = self.parse_client_hello(data_client[:CLASSIFY_BYTES])
            except ValueError:
                return self.bridge.tunnel_layer(context, None)
            if hello is None:
                if (expired and state["prefix"]) or len(data_client) >= CLASSIFY_BYTES:
                    return self.bridge.tunnel_layer(context, None)
                raise self.needs_more_data
            return self.bridge.tls_layer(context, hello)
        return self.original(context, data_client, data_server)

    def defer(self, client, prefix):
        state = self.pending.get(client.id)
        if state is None or (prefix and not state["prefix"]):
            # An idle row never spends the time allowed to complete the first TLS record.
            self.forget(client.id)
            timer = self.bridge.loop.call_later(CLASSIFY_LIMIT, self.expire, client.id)
            self.pending[client.id] = {"client": client, "prefix": prefix, "expired": False, "timer": timer}

    def expire(self, client_id):
        state = self.pending.get(client_id)
        if state is None:
            return
        state["expired"] = True
        handler = self.bridge.connection_handler(state["client"])
        if handler is None:
            self.forget(client_id)
            return
        # NextLayer asks again on data: an empty DataReceived makes it decide with what is buffered.
        self.bridge.loop.create_task(handler.server_event(self.events.DataReceived(state["client"], b"")))

    def forget(self, client_id):
        state = self.pending.pop(client_id, None)
        if state is not None:
            state["timer"].cancel()

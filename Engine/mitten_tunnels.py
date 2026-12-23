"""Tunnel rows (TunnelRows, part of AllAppsBridge): every TCP connection the engine relays as a counted
flow, and the classifier's decision that makes one.
"""
import time

from mitten_common import canonical_endpoint, domain_key, safe_text, sni_extension_sent, system_process
from mitten_policy import Basis

# A tunnel row's counters update at most this often while bytes move.
TUNNEL_UPDATE = 1.0


class TunnelRows:
    """Tunnel rows: every TCP connection the engine relays as a counted flow (All Apps mode)."""

    def __init__(self):
        super().__init__()
        # Counted TCP flows shown as tunnel rows, by flow ID.
        self.tunnels = {}

    def show_idle_tunnel(self, context):
        """Record an admitted connection with no bytes while protocol selection is still pending."""
        info = self.clients.get(context.client.id)
        if info is None or info.hidden or info.idle_tunnel is not None:
            return
        from mitmproxy.tcp import TCPFlow
        idle = TCPFlow(context.client, context.server)
        info.idle_tunnel = idle
        state = self.tunnel_state(idle)
        if state is not None:
            self.tunnel_event(idle, state, "open")

    def discard_idle_tunnel(self, idle):
        self.tunnels.pop(idle.id, None)
        self.send("tunnel", flowID=idle.id, state="discard")

    def tunnel_layer(self, context, hello):
        """A counted raw relay: a TLS tunnel when hello is a ClientHello, else raw TCP."""
        from mitmproxy.proxy import layers
        self.classify_client(context, hello)
        return layers.TCPLayer(context)

    def tls_layer(self, context, hello):
        """Tunnel a complete ClientHello, or intercept it when the current revision grants the app or the
        domain key. A domain-only interception presents a certificate for that key alone."""
        from mitmproxy.proxy import layers
        info = self.classify_client(context, hello)
        basis = self.consent(context.client, info.consent_key)
        if basis is None:
            return layers.TCPLayer(context)
        info.kind = "intercepted"
        self.intercepted[context.client.id] = basis
        if basis.kind == "domain":
            info.domain_only = basis.value
        elif basis.kind == "service":
            info.domain_only = basis.value
            info.development_service = basis.binding
        server_tls = layers.ServerTLSLayer(context)
        server_tls.child_layer = layers.ClientTLSLayer(context)
        return server_tls

    def classify_client(self, context, hello):
        info = self.clients.get(context.client.id)
        if info is None:
            info = self.connection_info(context.client, None)
        address = context.server.address
        if hello is not None:
            try:
                sni = hello.sni
            except UnicodeError:
                sni = None
            info.kind, info.sni = "tls", sni
            info.alpn = [safe_text(alpn.decode("latin-1"), 64) for alpn in hello.alpn_protocols][:16]
            info.sni_sent = sni_extension_sent(hello)
        else:
            info.kind = "tcp"
        sni_key = domain_key(info.sni)
        info.key = sni_key or (domain_key(str(address[0])) if address else None)
        # A domain grant for an address covers only connections that sent no SNI at all: a present but
        # unrecognised server name is not consent to its address.
        if self.development_policy:
            info.consent_key = (sni_key if info.sni and info.sni.isascii()
                                else info.key if not info.sni_sent else None)
        else:
            info.consent_key = sni_key if sni_key else (info.key if not info.sni_sent else None)
        return info

    def consent(self, client, key):
        """The grant that allows decrypting this connection under the committed revision, or None.

        The extension stamps each flow with the grant it verified and its binding. That counts only if this
        revision still grants that identity with the same binding, so a flow routed under an older revision
        from a revoked or re-bound app is tunnelled. Otherwise its domain key may be granted."""
        policy = self.policy
        if policy is None:
            return None
        info = self.client_info(client.id)
        if self.is_listener(client):
            listener = self.listener_clients.get(client.id)
            # A proxy client carries no verified app identity. An exact CONNECT authority and
            # ClientHello name must both agree with a current domain grant.
            if (self.listener_client_current(client)
                    and listener.get("tunnel") is not None and info.sni is not None
                    and domain_key(info.sni) == key and key
                    and key == listener["key"] and key in policy.https_domains):
                return Basis("domain", key, None)
            return None
        origin = info.origin
        if self.development_policy:
            app = self.development_app(client)
            port = info.localhost_port
            if port is not None:
                if self.watch_granted(info):
                    # No verified app here either: only an exact host approval applies, as for a proxy client.
                    return Basis("domain", key, None) if key in policy.https_domains else None
                return Basis("localhost", app, (policy.apps[app], port)) if app and policy.localhost_https else None
            if app:
                return Basis("app", app, policy.apps[app])
            path = origin.get("path")
            identity = origin.get("grant")
            approved = policy.inspection_apps.get(identity)
            if approved and path and origin.get("team") == approved["binding"]:
                if path == approved.get("executable") or any(
                        path.startswith(root + "/") for root in approved.get("roots", ())):
                    return Basis("inspectionApp", identity, approved)
            if key in policy.https_domains:
                return Basis("domain", key, None)
            service = policy.services.get(key)
            destination = info.destination
            if service and path and not system_process(path) and canonical_endpoint(destination) == service["endpoint"]:
                return Basis("service", key, service)
            return None
        grant, team = origin.get("grant"), origin.get("team")
        if grant and team and policy.binding(grant) == team:
            return Basis("app", grant, team)
        if key and key in policy.https_domains:
            return Basis("domain", key, None)
        return None

    def tunnel_state(self, flow):
        state = self.tunnels.get(flow.id)
        if state is None:
            info = self.client_info(flow.client_conn.id)
            # Pause hides flows by when their connection started, the same boundary as every other event.
            state = self.tunnels[flow.id] = {"sent": 0, "received": 0, "last": 0.0, "hidden": bool(info.hidden)}
        return state

    def tunnel_event(self, flow, state, phase, **extra):
        if state["hidden"]:
            return
        info = self.client_info(flow.client_conn.id)
        address = flow.server_conn.address or ()
        fields = dict(flowID=info.tunnel_id if info.tunnel_id is not None else flow.id, state=phase,
                      protocol="tls" if info.kind == "tls" else "tcp",
                      key=info.key or (domain_key(str(address[0])) if address else None),
                      port=address[1] if len(address) > 1 else None, sni=info.sni, alpn=info.alpn,
                      started=flow.client_conn.timestamp_start or flow.timestamp_created,
                      sent=state["sent"], received=state["received"], **extra)
        fields.update(self.connection_fields(flow.client_conn, flow.server_conn))
        fields = {key: value for key, value in fields.items() if value is not None}
        if phase == "update":
            # Intermediate counters are optional: the closing event carries the totals, so a slow app never
            # holds up traffic for them.
            self.send_optional("tunnel", **fields)
        else:
            self.send("tunnel", **fields)

    def tcp_start(self, flow):
        state = self.tunnel_state(flow)
        if state is not None:
            state["last"] = time.monotonic()
            info = self.client_info(flow.client_conn.id)
            idle = info.take_idle_tunnel()
            if idle is None:
                self.tunnel_event(flow, state, "open")
            else:
                self.tunnels.pop(idle.id, None)
                info.tunnel_id = idle.id
                self.tunnel_event(flow, state, "classified")

    def tcp_message(self, flow):
        # Count and clear: the layer has already taken the message to send, and a counted relay that
        # keeps every message grows without bound.
        messages, flow.messages = flow.messages, []
        state = self.tunnel_state(flow)
        if state is None:
            return
        for message in messages:
            state["sent" if message.from_client else "received"] += len(message.content)
        now = time.monotonic()
        if now - state["last"] >= TUNNEL_UPDATE:
            state["last"] = now
            self.tunnel_event(flow, state, "update")

    def tcp_end(self, flow):
        state = self.tunnels.pop(flow.id, None)
        if state is not None:
            if failure := self.upstream_error(flow):
                self.tunnel_event(flow, state, "error", ended=time.time(), reason=safe_text(failure, 2048))
            else:
                self.tunnel_event(flow, state, "closed", ended=time.time())

    def tcp_error(self, flow):
        state = self.tunnels.pop(flow.id, None)
        if state is not None:
            error = flow.error
            self.tunnel_event(flow, state, "error", ended=getattr(error, "timestamp", None) or time.time(),
                              reason=safe_text(getattr(error, "msg", "") or "", 2048))

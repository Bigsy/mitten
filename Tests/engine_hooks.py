"""The engine side of the wire fixtures in Tests/.

A fixture writes a small hook script for the pinned mitmdump, and that script loads this file with
runpy (origin_helpers.ENGINE_HOOKS), so it may use only the standard library and mitmproxy.
make_bridge builds the shipped addon's AllAppsBridge as the fixtures use it, hooks names its methods as
mitmproxy's hooks, and serve_events connects the event socket through Bridge.connect_app, without
local mode or the redirector.
"""
import os
from pathlib import Path
import runpy
import socket

ADDON = str(Path(__file__).resolve().parents[1] / "Engine/mitten_events.py")


def make_bridge(session=None, root=None):
    """The addon's globals and an AllAppsBridge.

    With a root, the bridge keeps its rules socket path there and has an unconnected rules socket.
    """
    addon = runpy.run_path(ADDON)
    bridge = addon["AllAppsBridge"]()
    if session is not None:
        bridge.session = session
    if root is not None:
        bridge.rules_path = str(Path(root) / "rules")
        bridge.rules_socket = socket.socket(socket.AF_UNIX)
    return addon, bridge


def hooks(bridge, *names):
    """The bridge's methods under their hook names, for the hook script's globals()."""
    return {name: getattr(bridge, name) for name in names}


def serve_events(bridge, events):
    """Connect to the app's event socket as AllAppsBridge.load does, or exit the engine as it would."""
    bridge.parent = os.getppid()
    bridge.connect_app(str(events))


def listener_ports():
    """Each reverse mode's listening port on 127.0.0.1, read after the engine has bound them."""
    from mitmproxy import ctx

    return {
        server.mode.full_spec: next(address[1] for address in server.listen_addrs if address[0] == "127.0.0.1")
        for server in ctx.master.addons.get("proxyserver").servers
    }

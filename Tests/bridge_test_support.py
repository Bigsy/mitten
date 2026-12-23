"""Test doubles and loaders for the unit tests: the engine addon without mitmproxy, scripts that are
not importable by name, and recorders for what the addon sends."""

from contextlib import ExitStack, contextmanager
import importlib.util
from pathlib import Path
import sys
import threading
from types import ModuleType, SimpleNamespace
from unittest.mock import DEFAULT, MagicMock, patch

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "Engine"
# The sibling modules (Engine/mitten_*.py) each addon from load_bridge imported.
ENGINE_MODULES = {}


def load_script(name, path):
    """Load a file under the repository root as a module, such as a hyphenated script in Scripts/.

    Its own directory is on the import path while it loads, as when it runs.
    """
    path = ROOT / path
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    with patch.object(sys, "path", [str(path.parent), *sys.path]):
        spec.loader.exec_module(module)
    return module


def engine_siblings():
    """The names of the engine's sibling modules in sys.modules."""
    return [name for name, module in sys.modules.items()
            if name.startswith("mitten_") and Path(getattr(module, "__file__", None) or "").parent == ENGINE]


def load_bridge(name, **context_fields):
    """Give each test suite its own addon, its own copy of the engine's modules and a mutable mitmproxy stub."""
    stub = ModuleType("mitmproxy")
    stub.ctx = SimpleNamespace(**context_fields)
    stub.http = SimpleNamespace()
    with patch.dict(sys.modules, {"mitmproxy": stub}):
        for sibling in engine_siblings():
            del sys.modules[sibling]
        bridge = load_script(name, "Engine/mitten_events.py")
        ENGINE_MODULES[bridge] = [sys.modules[sibling] for sibling in engine_siblings()]
    return bridge, stub


@contextmanager
def patch_engine(bridge, name, new=DEFAULT, **kwargs):
    """patch.object for a name the engine reads, in every engine module that has it.

    The engine's modules import shared names from each other and the entry re-exports some, so a patch
    on one module would miss the code in the others. A name no engine module has fails here instead of
    patching nothing. Without new, the replacement is a MagicMock made with kwargs, as patch.object makes.
    """
    holders = [module for module in (bridge, *ENGINE_MODULES[bridge]) if name in vars(module)]
    if not holders:
        raise AttributeError(f"no engine module has {name}")
    if new is DEFAULT:
        new = MagicMock(**kwargs)
    with ExitStack() as stack:
        for module in holders:
            stack.enter_context(patch.object(module, name, new))
        yield new


def with_state(bridge, flow, **fields):
    """The flow, with decisions that an earlier hook would have made."""
    state = bridge.flow_state(flow)
    for name, value in fields.items():
        setattr(state, name, value)
    return flow


def record_sends(addon, optional=False):
    """Replace the addon's send with a recorder and return the list of (kind, fields) it appends to.

    With optional, send_optional records into the same list and reports every event as sent.
    """
    sent = []
    addon.send = lambda kind, **fields: sent.append((kind, fields))
    if optional:
        addon.send_optional = lambda kind, **fields: sent.append((kind, fields)) or True
    return sent


def drain_socket(connection, received):
    """Read a socket on a daemon thread until it closes or fails, appending its bytes to received."""
    def read():
        try:
            while chunk := connection.recv(1 << 20):
                received.extend(chunk)
        except OSError:
            pass

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    return reader


class Headers(dict):
    @property
    def fields(self):
        return [(name.encode(), value.encode()) for name, value in self.items()]

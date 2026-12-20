"""Shared fixtures for the control channel tests: the engine loaded once, a stand-in for a saved
breakpoint rule, and a flow that pauses, resumes and dies as mitmproxy's does."""
from pathlib import Path
import sys
from types import SimpleNamespace
from unittest.mock import patch


if __package__:
    from .bridge_test_support import load_bridge
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import load_bridge

bridge, module = load_bridge("mitten_events_control")


def hold(addon, *phases):
    """Hold flows in these phases, as a saved breakpoint rule under a development policy would, and
    none once the capture is ending. Rule selection, grants and the held message have their own
    tests (test_saved_rules.py, control_origin.py); these cover holding, releasing and the control
    channel. A flow whose metadata sets "held" to False is one the rule does not select."""
    def phases_for(flow):
        if addon.capture_ending() or flow.metadata.get("held") is False:
            return ()
        return frozenset(phases)

    addon.hold_phases = phases_for
    addon.hold_snapshot = lambda flow, phase, fields: None


class Flow:
    """The parts of mitmproxy's flow that pausing uses, with its resume and kill semantics."""

    def __init__(self, flow_id, client="a", stream=False):
        self.id = flow_id
        self.metadata = {}
        self.client_conn = SimpleNamespace(id=client)
        self.response = SimpleNamespace(stream=stream)
        self.intercepted = False
        self.live = True
        self.error = None
        self.log = []

    def intercept(self):
        self.intercepted = True
        self.log.append("intercept")

    def resume(self):
        if self.intercepted:
            self.intercepted = False
            self.log.append("resume")

    @property
    def killable(self):
        return self.live and self.error is None

    def kill(self):
        self.error = "Connection killed."
        self.intercepted = False
        self.live = False
        self.log.append("kill")

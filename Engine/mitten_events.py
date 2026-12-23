"""Mitten's capture engine: an addon for the pinned mitmdump.

Bridge reports captured traffic to the app over its event socket. AllAppsBridge applies the app's
rules (Map Local mocks, Map Remote and breakpoints) in All Apps capture.
LocalProjectBridge serves one opted-in project as an explicit, authenticated proxy instead.

The engine's code is in the mitten_*.py modules beside this file. This entry loads them, re-exports
the names that tests and fixtures read, and names the addons.
"""
# os and sys load the sibling modules; the tests reach the others through this module.
from dataclasses import replace
import importlib.metadata
import os
import select
import sys
import threading
import time

from mitmproxy import ctx

# mitmproxy's script loader puts this file's folder on the import path, but runpy does not. The
# sibling modules are imported by name from there, and they never import this entry, whose module
# name differs per loader. Keep their bytecode out of the app bundle and the source tree.
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# What the addons below, the tests and the wire fixtures read from this module.
from mitten_common import (BODY_LIMIT, COMMAND_LIMIT, DEFAULT_WEB_PORT, FRAME_LIMIT, HEADER_LIMIT, CommandError, CommandReader,
                           canonical_endpoint, dial_status, domain_key, encode_frame, format_address, original_url,
                           peer_uid, process_signature_calls, running_code_hash, system_process)
from mitten_flow_state import flow_state
from mitten_loopback import DIAL_LIMIT, DialingAsyncio, LoopbackFallback, UpstreamReader
from mitten_bodies import body, coding_list, decode_prefix, decode_whole
from mitten_policy import (CLASSIFY_BYTES, POLICY_DOMAINS, POLICY_IDENTITIES, POLICY_ROOTS, POLICY_WATCHED_PORTS, ROUTING_LIMIT, Classifier,
                           Policy, PolicyError, routing_actions)
from mitten_spool import (CHUNK_SIZE, FILE_LIMIT, HEADER_SIZE, NO_ENCODING, OWNER_LOCK, SPOOL_VERSION, TAG_SIZE,
                          WRITE_BUFFERS, WRITE_FAILURE_PAUSE, Spool, body_chunks, body_cipher, body_file, body_header,
                          chunk_nonce, disk_size, parse_spool_limits, plaintext_limit, read_body, read_spool_key)
from mitten_rules import (MOCK_EDITABLE_LIMIT, MOCK_FILE_LIMIT, RULE_JOINER_LABEL_LIMIT, RULE_LIMIT, RULE_ROUTE_LIMIT,
                          RuleMatch, RuleMock, SavedRule, select_saved_rule, valid_exact_rule_url)
from mitten_breakpoints import Pause, breakpoint_edits, breakpoint_snapshot
from mitten_bridge import (COMMAND_BATCH, PENDING_BYTES, PENDING_COMMANDS, PREVIEW_BUDGET, STORED_BATCH,
                           STORED_INTERVAL, Bridge, ClientState, follow_stream)
from mitten_rule_hooks import MOCK_DELAY_LIMIT, MOCK_REPLY_LIMIT, PAUSE_LIMIT, PAUSE_TIMEOUT, RESET_POLL
from mitten_all_apps import AllAppsBridge
from mitten_local_project import LocalProjectBridge

if "MITTEN_PROJECT_CONFIG" in os.environ:
    bridge = LocalProjectBridge()
    addons = [bridge]
else:
    bridge = AllAppsBridge()
    addons = [bridge, LoopbackFallback(bridge=bridge)]

"""Breakpoints: a paused message as the app sees it, the app's edits to it, and the flows held for a
breakpoint (Pause) or a mock delay (MockDelay).
"""
import asyncio
from dataclasses import dataclass
import re
from typing import Optional

from mitmproxy import http

from mitten_common import BODY_LIMIT, HEADER_LIMIT, CommandError, connection_tokens, headers, original_url, safe_text
from mitten_bodies import coding_list
from mitten_rules import (HTTP_METHOD, MOCK_MANAGED_HEADERS, RULE_URL, bodyless, header_pairs, rule_bytes,
                          utf8_matches_charset)

# The longest URL a breakpoint shows or accepts, in UTF-8 bytes.
BREAK_URL_LIMIT = 64 * 1024
BREAK_PATH = re.compile(r"/(?:[A-Za-z0-9._~!$&'()*+,;=:@/?-]|%[0-9A-Fa-f]{2})*")
BREAK_MANAGED_HEADERS = MOCK_MANAGED_HEADERS | {
    b"host", b"accept-encoding", b"expect", b"proxy-authorization", b"proxy-authenticate", b"x-mitten-allow-mock",
}
BREAK_BODY_BINDINGS = {b"content-md5", b"digest", b"content-digest", b"repr-digest", b"signature", b"signature-input"}


def breakpoint_managed(message):
    return BREAK_MANAGED_HEADERS | connection_tokens(message.headers.fields)


def breakpoint_body(message):
    raw = message.raw_content
    if raw is None:
        return {"bodyProblem": "The complete body is unavailable."}
    if len(raw) > BODY_LIMIT:
        return {"bodyProblem": "The body exceeds 64 KiB."}
    if any(name.lower() in BREAK_BODY_BINDINGS for name, _ in message.headers.fields):
        return {"bodyProblem": "A digest or signature covers the body."}
    if coding_list(message.headers.get("content-encoding", "")).lower() not in ("", "identity"):
        return {"bodyProblem": "The body has a content encoding."}
    if not raw:
        return {"body": ""}
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return {"bodyProblem": "The body is not UTF-8 text."}
    try:
        if all(utf8_matches_charset(value, raw) for value in message.headers.get_all("content-type")):
            return {"body": text}
    except CommandError:
        pass
    return {"bodyProblem": "The declared charset does not match editable UTF-8 text."}


def breakpoint_snapshot(flow, phase):
    message = flow.request if phase == "request" else flow.response
    method, url = flow.request.data.method.decode("latin-1"), original_url(flow.request)
    snapshot = {"method": safe_text(method, 128), "url": safe_text(url, BREAK_URL_LIMIT)}
    if phase == "response":
        snapshot["status"] = message.status_code
    header_snapshot = headers(message)
    if header_snapshot.get("headersTruncated") or snapshot["url"] != url or snapshot["method"] != method:
        return dict(snapshot, problem="The complete start line or headers exceed the editing limit.")
    managed = breakpoint_managed(message)
    pairs = [[key.decode("latin-1"), value.decode("latin-1")] for key, value in message.headers.fields
             if key.lower() not in managed]
    return dict(snapshot, headers=pairs, **breakpoint_body(message))


def breakpoint_edits(pause, edits):
    """Validate against the live hold and build a replacement before touching it."""
    snapshot = pause.snapshot
    flow, phase = pause.flow, pause.phase
    start = {"method", "url"} if phase == "request" else {"status"}
    if (not snapshot or "problem" in snapshot or type(edits) is not dict
            or edits.keys() - {"body", "headers"} != start or "headers" not in edits):
        raise CommandError("invalidEdits")
    original = flow.request if phase == "request" else flow.response
    updated = original.copy()
    raw = original.raw_content
    if "body" in edits:
        if "body" not in snapshot:
            raise CommandError("bodyLocked")
        raw = rule_bytes(edits["body"])
        if len(raw) > BODY_LIMIT:
            raise CommandError("tooLarge")
    if phase == "request":
        method = rule_bytes(edits["method"], "ascii")
        if not HTTP_METHOD.fullmatch(method) or method.upper() in (b"CONNECT", b"TRACE"):
            raise CommandError("invalidMethod")
        if raw and method.upper() in (b"GET", b"HEAD"):
            raise CommandError("bodyNotAllowed")
        url = edits["url"]
        if type(url) is not str or len(rule_bytes(url)) > BREAK_URL_LIMIT:
            raise CommandError("invalidURL")
        if url != snapshot["url"]:
            before, after = RULE_URL.fullmatch(snapshot["url"]), RULE_URL.fullmatch(url)
            if not before or not after or url[:after.end(1)] != snapshot["url"][:before.end(1)]:
                raise CommandError("destinationLocked")
            path = url[after.end(1):]
            if not BREAK_PATH.fullmatch(path):
                raise CommandError("invalidURL")
            updated.path = path
        updated.data.method = method
    else:
        status = edits["status"]
        if type(status) is not int or not 200 <= status <= 599:
            raise CommandError("invalidStatus")
        if raw and bodyless(status, flow.request.data.method):
            raise CommandError("bodyNotAllowed")
        if status != original.status_code:
            from mitmproxy.net.http.status_codes import RESPONSES
            updated.status_code = status
            updated.reason = RESPONSES.get(status, "")

    managed = breakpoint_managed(original)
    preserved = [(name, value) for name, value in original.headers.fields if name.lower() in managed]
    pairs = breakpoint_headers(edits["headers"], managed, raw if "body" in snapshot else b"")
    updated.headers = http.Headers([*preserved, *pairs])
    updated.raw_content = raw
    if phase == "response" and updated.status_code == 204:
        updated.headers.pop("content-length", None)
        updated.headers.pop("transfer-encoding", None)
    elif phase == "response" and (updated.status_code == 304 or flow.request.data.method.upper() == b"HEAD"):
        if updated.status_code != original.status_code:
            updated.headers.pop("content-length", None)
            updated.headers.pop("transfer-encoding", None)
    elif "transfer-encoding" not in updated.headers:
        if phase == "response" or ("body" in edits and (raw or "content-length" in updated.headers)):
            updated.headers["content-length"] = str(len(raw))
    return updated


def breakpoint_headers(headers, managed, body):
    if type(headers) is not list:
        raise CommandError("invalidHeaders")
    if len(headers) > 128:
        raise CommandError("tooLarge")
    return header_pairs(headers, managed, body, HEADER_LIMIT, invalid="invalidHeaders", charset="invalidCharset")


class Pause:
    __slots__ = ("flow", "phase", "timer", "snapshot", "decision")

    def __init__(self, flow, phase, timer, snapshot=None, decision=None):
        self.flow = flow
        self.phase = phase
        self.timer = timer
        self.snapshot = snapshot
        self.decision = decision


@dataclass
class MockDelay:
    flow: "http.HTTPFlow"
    app: Optional[str]
    port: Optional[int]
    grant: Optional[dict]
    action: tuple
    timer: asyncio.TimerHandle
    basis: object = None
    executable: Optional[str] = None
    routing_basis: object = None

"""Saved rules: matching, Map Local, Map Remote, breakpoints, rewrites and network simulation.

setRules parses each rule into a SavedRule with a RuleMatch and a single action. Map Local's
file replies use MockReply. RuleRewrite prepares one edit on a buffered message.
"""
import asyncio
from contextlib import closing
from copy import copy
from dataclasses import dataclass, replace
import hashlib
import ipaddress
import json
import re
import socket
from typing import Optional
from urllib.parse import quote_from_bytes, unquote, unquote_to_bytes

from mitmproxy import http

from mitten_common import (BODY_LIMIT, COMMAND_ID, DEFAULT_WEB_PORT, DOMAIN_NAME, HEADER_LIMIT, HOP_HEADERS, SHA256_HEX, SIDES,
                           CommandError, client_transport, connection_tokens, domain_key, format_address, patch_once, safe_text,
                           valid_path, valid_port)
from mitten_spool import CHUNK_SIZE, body_chunks, canonical_uuid, disk_size
from mitten_conditions import RuleConditions

RULE_LIMIT = 64
MOCK_EDITABLE_LIMIT = 4 << 20
MOCK_FILE_LIMIT = 16 << 20
MOCK_SET_LIMIT = 64 << 20
MOCK_REPLY_CHUNK = 16 << 10
MOCK_DELAY_MIN_MS = 100
MOCK_DELAY_MAX_MS = 5000
SIMULATION_MAX_MS = 30_000
SIMULATION_MAX_ATTEMPTS = 1000
SIMULATION_MIN_RATE = 1 << 10
SIMULATION_MAX_RATE = 100 << 20
HTTP_TOKEN_BYTES = rb"[!#$%&'*+.^_`|~0-9A-Za-z-]"
HTTP_METHOD = re.compile(HTTP_TOKEN_BYTES + rb"{1,128}")
HTTP_TOKEN = re.compile(HTTP_TOKEN_BYTES + rb"+")
RULE_URL = re.compile(r"https?://([^/?#]+)(?:[/?].*)?")
# RFC 3986 pchar and slash separators, with a single leading slash.
MAP_DESTINATION_PATH = re.compile(r"/(?!/)(?:[A-Za-z0-9._~!$&'()*+,;=:@/-]|%[0-9A-Fa-f]{2})*")
MAP_DESTINATION_PATH_LIMIT = 4096
MAP_SOURCE_PATH_LIMIT = 65_536
RULE_TARGET = re.compile(r"[^\x00-\x20\x7f#]+")
RULE_ENDPOINT = re.compile(r"(?:\[(?P<ipv6>[^\[\]]+)\]|(?P<host>[^\[\]:]+))(?::(?P<port>[0-9]+))?")
# URI reg-names can contain escapes. Keep Unicode names as captured, too.
RULE_URL_HOST = re.compile(r"(?:[A-Za-z0-9_.~!$&'()*+,;=-]|%[0-9A-Fa-f]{2}|[^\x00-\x7f\s])+")
RULE_HOST_JOINERS = frozenset("\u200c\u200d")
RULE_HOST_LABEL_SEPARATOR = re.compile(r"[.\u3002\uff0e\uff61]")
# Allow up to four scalars per normalized character for canonical Unicode decomposition.
RULE_DNS_LABEL_LIMIT = 63
RULE_JOINER_LABEL_LIMIT = 4 * RULE_DNS_LABEL_LIMIT
RULE_JOINER_HOST_LIMIT = 4 * 253
RULE_URL_ZONE = re.compile(r"(?:[A-Za-z0-9_.~-]|%[0-9A-Fa-f]{2})+")
RULE_ROUTE_ZONE = re.compile(r"[A-Za-z0-9_.~-]+")
RULE_ROUTE_LIMIT = 8
MOCK_MANAGED_HEADERS = HOP_HEADERS | {b"transfer-encoding", b"content-length", b"content-encoding"}
MOCK_HEADER_VALUE = re.compile(rb"[\t\x20-\x7e\x80-\xff]*")
# Swift's CharacterSet.whitespaces within the allowed Latin-1 header values.
MOCK_HEADER_WHITESPACE = " \t\u00a0"
MOCK_EMPTY_STATUSES = (204, 205, 304)
REWRITE_NAME_LIMIT = 128
REWRITE_VALUE_LIMIT = 4096
REWRITE_JSON_DEPTH = 64
REWRITE_UNSUPPORTED_STATUSES = (*MOCK_EMPTY_STATUSES, 206)
REWRITE_HEADER_PREFIXES = (b"x-mitten-", b"x-forwarded-", b"x-original-", b"x-rewrite-")
REWRITE_HEADER_NAMES = {b"x-real-ip", b"x-http-method-override", b"x-method-override", b"x-http-method"}
REWRITE_BODY_BINDINGS = {b"content-md5", b"digest", b"content-digest", b"repr-digest", b"signature",
                         b"signature-input", b"content-range"}
REWRITE_RESPONSE_VALIDATORS = {b"etag", b"last-modified"}
REWRITE_QUERY_NAME = re.compile(rb"[A-Za-z0-9._~-]{1,128}")
# Some servers treat a bare semicolon as a field delimiter. Only allow its escaped spelling.
REWRITE_INVALID_QUERY = re.compile(rb"%(?![0-9A-Fa-f]{2})|[^A-Za-z0-9._~!$&'()*+,=:@/?%-]")
REWRITE_JSON_TYPE = re.compile(rb"application/(?:json|" + HTTP_TOKEN_BYTES + rb"+\+json)", re.IGNORECASE)
REWRITE_JSON_STRING = re.compile(rb'"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*"')
REWRITE_JSON_SCALAR = re.compile(rb"(?:null|true|false|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)")
REWRITE_JSON_SPACE = b" \t\r\n"


class RewriteSkipped(ValueError):
    """A fixed reason why the original message must pass through unchanged."""


class RewriteJSON:
    """Validate JSON and find the member's byte ranges without converting numbers or re-encoding objects."""

    def __init__(self, data, pointer=()):
        self.data = data
        self.member = None
        if self.space(self.value(self.space(0), 0, pointer or None)) != len(data):
            raise ValueError("trailing JSON bytes")

    def space(self, start):
        while self.data[start:start + 1] in (b" ", b"\t", b"\r", b"\n"):
            start += 1
        return start

    def string(self, start):
        match = REWRITE_JSON_STRING.match(self.data, start)
        if match is None:
            raise ValueError("invalid JSON string")
        value = json.loads(match[0].decode("utf-8"))
        value.encode("utf-8")  # Reject escaped lone surrogates.
        return value, match.end()

    def value(self, start, depth, pointer):
        token = self.data[start:start + 1]
        if token in (b"{", b"["):
            if depth >= REWRITE_JSON_DEPTH:
                raise ValueError("JSON nesting limit")
            return (self.object(start, depth + 1, pointer) if token == b"{" else self.array(start, depth + 1))
        if token == b'"':
            return self.string(start)[1]
        match = REWRITE_JSON_SCALAR.match(self.data, start)
        if match is None:
            raise ValueError("invalid JSON value")
        return match.end()

    def object(self, start, depth, pointer):
        cursor = self.space(start + 1)
        if self.data[cursor:cursor + 1] == b"}":
            return cursor + 1
        keys = set()
        previous_comma = None
        while True:
            key_start = cursor
            key, key_end = self.string(cursor)
            if key in keys:
                raise ValueError("duplicate JSON member")
            keys.add(key)
            colon = self.space(key_end)
            if self.data[colon:colon + 1] != b":":
                raise ValueError("missing JSON colon")
            value_start = self.space(colon + 1)
            target = pointer is not None and key == pointer[0]
            rest = pointer[1:] if target else ()
            value_end = self.value(value_start, depth, rest or None)
            cursor = self.space(value_end)
            separator = self.data[cursor:cursor + 1]
            if target and len(pointer) == 1:
                self.member = (value_start, value_end, key_start, previous_comma, cursor if separator == b"," else None)
            if separator == b"}":
                return cursor + 1
            if separator != b",":
                raise ValueError("missing JSON object separator")
            previous_comma = cursor
            cursor = self.space(cursor + 1)

    def array(self, start, depth):
        cursor = self.space(start + 1)
        if self.data[cursor:cursor + 1] == b"]":
            return cursor + 1
        while True:
            cursor = self.space(self.value(cursor, depth, None))
            separator = self.data[cursor:cursor + 1]
            if separator == b"]":
                return cursor + 1
            if separator != b",":
                raise ValueError("missing JSON array separator")
            cursor = self.space(cursor + 1)


@dataclass(frozen=True)
class RuleRewrite:
    phase: str
    kind: str
    name: str
    value: bytes
    remove: bool
    pointer: tuple = ()

    @classmethod
    def parse(cls, fields):
        if type(fields) is not dict or fields.keys() != {"phase", "kind", "name", "value", "remove"}:
            raise CommandError("invalidRules")
        phase, kind, name, value, remove = (fields[key] for key in ("phase", "kind", "name", "value", "remove"))
        value = rule_bytes(value, "latin-1" if kind == "header" else "utf-8")
        name_bytes = rule_bytes(name)
        if type(phase) is not str or phase not in SIDES or type(remove) is not bool or remove and value:
            raise CommandError("invalidRules")
        if kind in ("header", "query") and len(value) > REWRITE_VALUE_LIMIT:
            raise CommandError("tooLarge")
        pointer = ()
        if kind == "header":
            key = name_bytes.lower()
            if (not key.startswith(b"x-") or not 2 < len(key) <= REWRITE_NAME_LIMIT or not HTTP_TOKEN.fullmatch(key)
                    or key in REWRITE_HEADER_NAMES or key.startswith(REWRITE_HEADER_PREFIXES)
                    or not MOCK_HEADER_VALUE.fullmatch(value) or value.strip(b" \t\xa0") != value):
                raise CommandError("invalidRules")
        elif kind == "query":
            if phase != "request" or not REWRITE_QUERY_NAME.fullmatch(name_bytes):
                raise CommandError("invalidRules")
            value = quote_from_bytes(value, safe="").encode("ascii")
        elif kind == "json":
            if (not name.startswith("/") or len(name_bytes) > REWRITE_VALUE_LIMIT
                    or re.search(r"~(?![01])", name)):
                raise CommandError("invalidRules")
            pointer = tuple(part.replace("~1", "/").replace("~0", "~") for part in name[1:].split("/"))
            if len(pointer) > REWRITE_JSON_DEPTH:
                raise CommandError("invalidRules")
            if len(value) > BODY_LIMIT:
                raise CommandError("tooLarge")
            if not remove:
                value = value.strip(REWRITE_JSON_SPACE)
                try:
                    RewriteJSON(value)
                except ValueError:
                    raise CommandError("invalidRules") from None
        elif kind == "status":
            if (phase != "response" or name or remove or not re.fullmatch(rb"[2-5][0-9]{2}", value)
                    or int(value) in REWRITE_UNSUPPORTED_STATUSES):
                raise CommandError("invalidRules")
        else:
            raise CommandError("invalidRules")
        return cls(phase, kind, name, value, remove, pointer)

    def prepare(self, message, method):
        if message.stream:
            raise RewriteSkipped("streamed")
        if message.raw_content is None:
            raise RewriteSkipped("incomplete")
        if message.trailers or "trailer" in message.headers:
            raise RewriteSkipped("trailers")
        if ("upgrade" in message.headers or b"upgrade" in connection_tokens(message.headers.fields)
                or self.phase == "response" and not 200 <= message.status_code <= 599):
            raise RewriteSkipped("unsupportedMessage")

        # Keep the runtime's buffered message and private request-target metadata on this copy.
        updated = copy(message)
        updated.data = replace(message.data)
        if self.kind == "header":
            before, after = self.header(updated)
        elif self.kind == "query":
            before, after = self.query(updated)
        elif self.kind == "json":
            before, after = self.json_body(updated)
        else:
            before, after = self.status(updated, method)
        if before == after:
            raise RewriteSkipped("unchanged")
        if any(value is not None and len(value.encode("utf-8")) > BODY_LIMIT for value in (before, after)):
            raise RewriteSkipped("tooLarge")
        evidence = dict(phase=self.phase, kind=self.kind, name=self.name)
        if before is not None:
            evidence["before"] = before
        if after is not None:
            evidence["after"] = after
        return updated, evidence

    def header(self, message):
        name = self.name.encode("ascii")
        key = name.lower()
        if key in connection_tokens(message.headers.fields):
            raise RewriteSkipped("connectionHeader")
        fields = list(message.headers.fields)
        matches = [index for index, (field, _) in enumerate(fields) if field.lower() == key]
        if len(matches) > 1:
            raise RewriteSkipped("ambiguousTarget")
        before = None
        if matches:
            index = matches[0]
            before = fields[index][1].decode("latin-1")
            if self.remove:
                del fields[index]
            else:
                fields[index] = (fields[index][0], self.value)
        elif self.remove:
            raise RewriteSkipped("missingTarget")
        else:
            fields.append((name, self.value))
        message.headers = http.Headers(fields)
        return before, None if self.remove else self.value.decode("latin-1")

    def query(self, message):
        path, delimiter, query = message.data.path.partition(b"?")
        if not delimiter:
            raise RewriteSkipped("missingTarget")
        if REWRITE_INVALID_QUERY.search(query):
            raise RewriteSkipped("invalidQuery")
        fields = query.split(b"&")
        name = self.name.encode("ascii")
        matches = []
        for index, field in enumerate(fields):
            key, equals, value = field.partition(b"=")
            if unquote_to_bytes(key) == name:
                matches.append((index, key, equals + value))
        if len(matches) != 1:
            raise RewriteSkipped("ambiguousTarget" if matches else "missingTarget")
        index, key, before = matches[0]
        after = None if self.remove else b"=" + self.value
        if after is None:
            del fields[index]
        else:
            fields[index] = key + after
        updated_path = path + b"?" + b"&".join(fields) if fields else path
        message.data.path = updated_path
        if target := getattr(message, "mitten_target", None):
            message.mitten_target = (*target[:2], updated_path)
        return before.decode("ascii"), after.decode("ascii") if after is not None else None

    def json_body(self, message):
        raw = message.raw_content
        if len(raw) > BODY_LIMIT:
            raise RewriteSkipped("tooLarge")
        fields = {name.lower() for name, _ in message.headers.fields}
        if (REWRITE_BODY_BINDINGS & fields or self.phase == "response"
                and (message.status_code == 206 or REWRITE_RESPONSE_VALIDATORS & fields)):
            raise RewriteSkipped("bodyBound")
        encoding = message.headers.get_all("content-encoding")
        transfer = message.headers.get_all("transfer-encoding")
        lengths = message.headers.get_all("content-length")
        if (encoding and (len(encoding) != 1 or encoding[0].strip(" \t").lower() != "identity")
                or transfer and (lengths or len(transfer) != 1 or transfer[0].strip(" \t").lower() != "chunked")):
            raise RewriteSkipped("unsupportedEncoding")
        if lengths and (len(lengths) != 1 or not re.fullmatch(r"[0-9]+", lengths[0])
                        or lengths[0].lstrip("0") != str(len(raw)).lstrip("0")):
            raise RewriteSkipped("incomplete")
        media = [value for name, value in message.headers.fields if name.lower() == b"content-type"]
        if len(media) != 1 or not REWRITE_JSON_TYPE.fullmatch(media[0].partition(b";")[0].strip(b" \t")):
            raise RewriteSkipped("unsupportedMediaType")
        try:
            charset = mock_charset(media[0].decode("latin-1"))
        except CommandError:
            raise RewriteSkipped("unsupportedMediaType") from None
        if charset not in (None, "utf-8", "utf8"):
            raise RewriteSkipped("unsupportedMediaType")
        try:
            member = RewriteJSON(raw, self.pointer).member
        except ValueError:
            raise RewriteSkipped("invalidJSON") from None
        if member is None:
            raise RewriteSkipped("missingTarget")
        start, end, key_start, previous_comma, next_comma = member
        before = raw[start:end].decode("utf-8")
        if self.remove:
            if next_comma is not None:
                content = raw[:key_start] + raw[next_comma + 1:]
            else:
                content = raw[:key_start if previous_comma is None else previous_comma] + raw[end:]
        else:
            content = raw[:start] + self.value + raw[end:]
            if len(content) > BODY_LIMIT:
                raise RewriteSkipped("tooLarge")
            try:
                # A replacement can nest deeper than the limit when inserted inside the original object.
                RewriteJSON(content)
            except ValueError:
                raise RewriteSkipped("invalidJSON") from None
        if lengths and len(raw) != len(content):
            message.headers = http.Headers([(name, str(len(content)).encode("ascii") if name.lower() == b"content-length"
                                             else value) for name, value in message.headers.fields])
        message.raw_content = content
        return before, None if self.remove else self.value.decode("utf-8")

    def status(self, message, method):
        from mitmproxy.net.http.status_codes import RESPONSES

        before = message.status_code
        if bodyless(before, method) or before == 206 or "content-range" in message.headers:
            raise RewriteSkipped("unsupportedMessage")
        message.status_code = int(self.value)
        message.reason = RESPONSES.get(message.status_code, "")
        return str(before), self.value.decode("ascii")


def bodyless(status, method):
    """Whether a reply with this status, to a request with this method, must have no body."""
    return status in MOCK_EMPTY_STATUSES or method.upper() == b"HEAD"


def mock_response(status, body, headers, *, head):
    """A local reply. A 204, a 304 or a reply to HEAD sends no Content-Length; a 205 keeps its 0."""
    response = http.Response.make(status, body, headers)
    if status in (204, 304) or head:
        response.headers.pop("content-length", None)
    return response


def plain_response(status, text):
    return http.Response.make(status, text, [(b"content-type", b"text/plain; charset=utf-8")])


def rule_bytes(value, encoding="utf-8"):
    if type(value) is not str:
        raise CommandError("invalidRules")
    try:
        return value.encode(encoding)
    except UnicodeEncodeError:
        raise CommandError("invalidRules") from None


def rule_endpoint(value):
    parts = RULE_ENDPOINT.fullmatch(value)
    if parts is not None and parts["port"] is not None:
        digits = parts["port"].lstrip("0")
        if not digits or len(digits) > 5 or int(digits) > 65535:
            return None
    return parts


def valid_rule_ipv6(value, *, url_authority):
    # Headerless captures can contain a raw scope, as route hints do. A URL can also
    # carry the URI spelling (%25 separator with optional percent escapes in the zone).
    address, marker, zone = value.partition("%")
    if (marker and not RULE_ROUTE_ZONE.fullmatch(zone)
            and not (url_authority and zone.startswith("25") and RULE_URL_ZONE.fullmatch(zone[2:]))):
        return False
    try:
        ipaddress.IPv6Address(address)
    except ValueError:
        return False
    return True


def valid_exact_rule_url(url):
    parts = RULE_URL.fullmatch(url)
    if not parts or not RULE_TARGET.fullmatch(url):
        return False
    authority = rule_endpoint(parts[1])
    if authority is None:
        return False
    if authority["ipv6"] is not None:
        return valid_rule_ipv6(authority["ipv6"], url_authority=True)
    host = authority["host"]
    if not RULE_URL_HOST.fullmatch(host):
        return False
    if host.isprintable():
        return True
    if any(not char.isprintable() and char not in RULE_HOST_JOINERS for char in host):
        return False
    # Interpret URI escapes only for contextual validation. The match keeps the captured spelling.
    # Only check labels containing joiners, so other URI reg-names may still use escapes.
    from idna import IDNAError, encode, uts46_remap
    decoded = unquote(host, errors="surrogateescape")
    if len(decoded) > RULE_JOINER_HOST_LIMIT:
        return False
    try:
        for label in RULE_HOST_LABEL_SEPARATOR.split(decoded):
            if not RULE_HOST_JOINERS.isdisjoint(label):
                if len(label) > RULE_JOINER_LABEL_LIMIT:
                    return False
                normalized = uts46_remap(label, std3_rules=True)
                if len(normalized) > RULE_DNS_LABEL_LIMIT:
                    return False
                encode(normalized)
    except IDNAError:
        return False
    return True


def wildcard_domain(host):
    if not host or not DOMAIN_NAME.fullmatch(host):
        return False
    try:
        ipaddress.IPv4Address(host)
    except ValueError:
        return True
    return False


def valid_rule_host(host):
    if type(host) is not str:
        return False
    if host.startswith("*."):
        suffix = host[2:]
        return wildcard_domain(suffix) and domain_key(suffix) == suffix
    return domain_key(host) == host


@dataclass(frozen=True)
class RuleMatch:
    method: Optional[bytes]
    url: Optional[bytes] = None
    scheme: Optional[str] = None
    host: Optional[str] = None
    port: Optional[int] = None
    path: bytes = b""
    prefix: bool = False

    @classmethod
    def parse(cls, fields):
        if type(fields) is not dict:
            raise CommandError("invalidRules")
        method = rule_bytes(fields["method"]) if "method" in fields else None
        if method is not None and not HTTP_METHOD.fullmatch(method):
            raise CommandError("invalidRules")

        if fields.get("kind") == "exact" and fields.keys() == {"kind", "method", "url"}:
            url = fields["url"]
            encoded = rule_bytes(url)
            if not valid_exact_rule_url(url):
                raise CommandError("invalidRules")
            return cls(method, url=encoded)

        required = {"kind", "host", "path"}
        if (fields.get("kind") != "pattern" or not required <= fields.keys()
                or fields.keys() - required - {"method", "scheme", "port"}):
            raise CommandError("invalidRules")
        host, scheme, port, path = fields["host"], fields.get("scheme"), fields.get("port"), fields["path"]
        literal = rule_bytes(path)
        if (not valid_rule_host(host)
                or ("scheme" in fields and (type(scheme) is not str or scheme not in DEFAULT_WEB_PORT))
                or ("port" in fields and (type(port) is not int or not 1 <= port <= 65535))
                or not path.startswith("/") or not RULE_TARGET.fullmatch(path) or "?" in path):
            raise CommandError("invalidRules")
        prefix = literal.endswith(b"*")
        if prefix:
            literal = literal[:-1]
        if b"*" in literal:
            raise CommandError("invalidRules")
        return cls(method, scheme=scheme, host=host, port=port, path=literal, prefix=prefix)

    @property
    def priority(self):
        wildcard = self.host is not None and self.host.startswith("*.")
        return (self.url is not None, not wildcard, len(self.host) if wildcard else 0,
                self.port is not None, len(self.path))

    def matches_origin(self, scheme, host, port):
        """Whether an origin is covered by a pattern, independently of method and path."""
        host_matches = (wildcard_domain(host) and host.endswith(self.host[1:])
                        if self.host.startswith("*.") else self.host == host)
        return ((self.scheme is None or self.scheme == scheme) and host_matches
                and port == (DEFAULT_WEB_PORT[scheme] if self.port is None else self.port))

    def matches(self, method, url, scheme, host, port, path):
        if self.method is not None and self.method != method:
            return False
        if self.url is not None:
            return self.url == url
        return (self.matches_origin(scheme, host, port)
                and (path.startswith(self.path) if self.prefix else path == self.path))


def mock_charset(value):
    """The explicit Content-Type charset, with the same quoted parameter rules as ResponseMock.reply."""
    ends = []
    quoted = escaped = False
    for index, char in enumerate(value):
        if escaped:
            escaped = False
        elif quoted and char == "\\":
            escaped = True
        elif char == '"':
            quoted = not quoted
        elif char == ";" and not quoted:
            ends.append(index)
    if quoted:
        raise CommandError("invalidRules")
    start, charset = ends[0] + 1 if ends else len(value), None
    for end in ends[1:] + [len(value)]:
        name, equals, parameter = value[start:end].partition("=")
        start = end + 1
        if name.strip(MOCK_HEADER_WHITESPACE).lower() == "charset":
            if not equals or charset is not None:
                raise CommandError("invalidRules")
            charset = parameter.strip(MOCK_HEADER_WHITESPACE).lower()
            if len(charset) >= 2 and charset.startswith('"') and charset.endswith('"'):
                charset = charset[1:-1]
    return charset


def utf8_matches_charset(content_type, data):
    charset = mock_charset(content_type)
    return charset in (None, "utf-8", "utf8") or (charset in ("ascii", "us-ascii") and data.isascii())


@dataclass(frozen=True)
class MockFile:
    name: str
    size: int
    sha256: str
    mode: str

    @classmethod
    def parse(cls, fields):
        if type(fields) is not dict or fields.keys() != {"name", "bytes", "sha256", "mode"}:
            raise CommandError("invalidRules")
        name, size, digest, mode = (fields[key] for key in ("name", "bytes", "sha256", "mode"))
        if (not canonical_uuid(name) or type(size) is not int or size <= 0
                or type(digest) is not str or not SHA256_HEX.fullmatch(digest)
                or mode not in ("editable", "readOnly")):
            raise CommandError("invalidRules")
        if size > (MOCK_EDITABLE_LIMIT if mode == "editable" else MOCK_FILE_LIMIT):
            raise CommandError("tooLarge")
        return cls(name, size, digest, mode)

    def read(self, directory, key, stopped):
        cipher_size = disk_size(self.size)
        digest = hashlib.sha256()
        body = bytearray(self.size)
        offset = 0
        with closing(body_chunks(directory, self.name, key, cipher_size, expected=cipher_size)) as chunks:
            for chunk in chunks:
                if stopped():
                    raise CommandError("captureEnding")
                end = offset + len(chunk)
                if end > self.size:
                    raise ValueError("length")
                body[offset:end] = chunk
                digest.update(chunk)
                offset = end
        if offset != self.size or digest.hexdigest() != self.sha256:
            raise ValueError("digest")
        return bytes(body)


@dataclass(frozen=True)
class RuleMock:
    status: int
    headers: tuple
    body: bytes
    file: Optional[MockFile] = None
    delay_ms: int = 0

    @classmethod
    def parse(cls, fields, method, *, allow_files=False):
        if type(fields) is not dict:
            raise CommandError("invalidRules")
        keys = fields.keys() - {"delayMs"}
        delay = fields.get("delayMs", 0)
        if type(delay) is not int or delay != 0 and not MOCK_DELAY_MIN_MS <= delay <= MOCK_DELAY_MAX_MS:
            raise CommandError("invalidRules")
        if keys == {"status", "headers", "body"}:
            file, body = None, rule_bytes(fields["body"])
        elif allow_files and keys == {"status", "headers", "bodyFile"}:
            file, body = MockFile.parse(fields["bodyFile"]), b""
        else:
            raise CommandError("invalidRules")
        status, headers = fields["status"], fields["headers"]
        if (type(status) is not int or not 200 <= status <= 599 or type(headers) is not list
                or ((body or file) and bodyless(status, method or b""))):
            raise CommandError("invalidRules")
        if len(body) > BODY_LIMIT or len(headers) >= 128:
            raise CommandError("tooLarge")
        pairs = header_pairs(headers, MOCK_MANAGED_HEADERS, body, HEADER_LIMIT - 32,
                             invalid="invalidRules", charset="invalidRules")
        return cls(status, tuple(pairs), body, file, delay)

    def materialize(self, directory, key, stopped):
        if self.file is None:
            return self
        try:
            body = self.file.read(directory, key, stopped)
        except (OSError, ValueError):
            raise CommandError("mockBodyUnavailable") from None
        if self.file.mode == "editable":
            # Validate UTF-8 without keeping a whole decoded string alongside the candidate.
            import codecs
            decoder = codecs.getincrementaldecoder("utf-8")()
            try:
                for offset in range(0, len(body), CHUNK_SIZE):
                    decoder.decode(body[offset:offset + CHUNK_SIZE])
                decoder.decode(b"", final=True)
            except UnicodeDecodeError:
                raise CommandError("invalidRules") from None
            if any(name.lower() == b"content-type" and not utf8_matches_charset(value.decode("latin-1"), body)
                   for name, value in self.headers):
                raise CommandError("invalidRules")
        return replace(self, body=body)


class MockReply:
    def __init__(self, bridge, flow, body, handler, h2, stream_id, charge):
        self.bridge = bridge
        self.flow = flow
        self.body = body
        self.handler = handler
        self.h2 = h2
        self.stream_id = stream_id
        self.charge = charge
        self.sending = False

    def release(self):
        if self.bridge.mock_replies.pop(self.flow.id, None) is None:
            return
        self.bridge.mock_reply_bytes -= self.charge
        del self.flow._mitten_mock_reply
        if self.flow.response is not None and self.flow.response.raw_content is self.body:
            self.flow.response.raw_content = None
        self.body = None

    async def drain(self, *, final=False):
        transport = client_transport(self.flow.client_conn, self.handler)
        writer = transport.writer if transport else None
        if writer is None:
            return False
        try:
            # The native stream's drain cannot have two simultaneous callers.
            # Its drain waits for the provider socket; asyncio's drain uses a low watermark.
            async with asyncio.timeout(30):
                while not writer.is_closing():
                    if self.h2 is not None and not final:
                        if not self.h2.is_open_for_us(self.stream_id):
                            return False
                        if self.h2.h2_conn.stream_buffers.get(self.stream_id):
                            # Leave the read path and its drain lock free to process WINDOW_UPDATE/RST.
                            await asyncio.sleep(0.01)
                            continue
                    async with self.handler._drain_lock:
                        await writer.drain()
                    if not isinstance(writer, asyncio.StreamWriter) or writer.transport.get_write_buffer_size() == 0:
                        return True
                    await asyncio.sleep(0.01)
        except TimeoutError:
            writer.close()
        except OSError:
            pass
        return False


def install_mock_reply_transport():
    """The pinned server sends a local response as one ResponseData event. Break that event
    into write/drain pairs without changing mitmproxy's normal hooks, headers or framing."""
    from mitmproxy.proxy.commands import StartHook
    from mitmproxy.proxy.layers.http import DropStream, ErrorCode, HttpStream, SendHttp
    from mitmproxy.proxy.layers.http._events import ResponseData, ResponseProtocolError
    from mitmproxy.proxy.mode_servers import ProxyConnectionHandler

    @dataclass(eq=False)
    class MockDrainHook(StartHook):
        reply: MockReply
        final: bool = False
        drained: bool = False

    handle_hook = ProxyConnectionHandler.handle_hook
    send_response = HttpStream.send_response

    async def drain_hook(handler, hook):
        if isinstance(hook, MockDrainHook):
            hook.drained = await hook.reply.drain(final=hook.final)
        else:
            await handle_hook(handler, hook)

    def send_chunks(stream, already_streamed=False):
        reply = getattr(stream.flow, "_mitten_mock_reply", None)
        if reply is None:
            yield from send_response(stream, already_streamed)
            return
        reply.sending = True
        try:
            for command in send_response(stream, already_streamed):
                if not isinstance(command, SendHttp) or not isinstance(command.event, ResponseData):
                    yield command
                    continue
                data = command.event.data
                for offset in range(0, len(data), MOCK_REPLY_CHUNK):
                    yield SendHttp(ResponseData(stream.stream_id, data[offset:offset + MOCK_REPLY_CHUNK]), command.connection)
                    drain = MockDrainHook(reply)
                    yield drain
                    if not drain.drained:
                        yield SendHttp(ResponseProtocolError(stream.stream_id, "Local response cancelled", ErrorCode.CANCEL),
                                       command.connection)
                        stream.flow.live = False
                        stream.client_state = stream.server_state = stream.state_errored
                        yield DropStream(stream.stream_id)
                        return
            yield MockDrainHook(reply, final=True)
        finally:
            reply.release()

    patch_once(ProxyConnectionHandler, "handle_hook", drain_hook)
    patch_once(HttpStream, "send_response", send_chunks)


def rule_addresses(route):
    if type(route) is not dict or route.keys() != {"addresses"} or type(route["addresses"]) is not list:
        raise CommandError("invalidRules")
    addresses = route["addresses"]
    if len(addresses) > RULE_ROUTE_LIMIT:
        raise CommandError("tooLarge")
    seen = set()
    for address in addresses:
        parts = rule_endpoint(address) if type(address) is str else None
        if parts is None or parts["port"] is None or address in seen:
            raise CommandError("invalidRules")
        if parts["ipv6"] is not None:
            if not valid_rule_ipv6(parts["ipv6"], url_authority=False):
                raise CommandError("invalidRules")
        else:
            try:
                ipaddress.IPv4Address(parts["host"])
            except ValueError:
                raise CommandError("invalidRules") from None
        seen.add(address)
    return tuple(addresses)


def rule_phases(phases):
    if (type(phases) is not list or not phases
            or not all(type(phase) is str and phase in SIDES for phase in phases)
            or len(set(phases)) != len(phases)):
        raise CommandError("invalidRules")
    return frozenset(phases)


@dataclass(frozen=True)
class MapOrigin:
    scheme: str
    host: str
    port: int

    @classmethod
    def parse(cls, value):
        if type(value) is not str or not value.isascii() or len(value) > 270:
            raise CommandError("invalidRules")
        parts = re.fullmatch(r"(https?)://([^/?#]+)/?", value)
        endpoint = rule_endpoint(parts[2]) if parts else None
        if endpoint is None or "%" in parts[2]:
            raise CommandError("invalidRules")
        host = domain_key("[" + endpoint["ipv6"] + "]" if endpoint["ipv6"] else endpoint["host"])
        if host is None or "_" in host or any(label.startswith("-") or label.endswith("-") for label in host.split(".")):
            raise CommandError("invalidRules")
        try:
            ipv4 = socket.inet_aton(host)
        except OSError:
            pass  # A DNS name or IPv6 literal.
        else:
            if socket.inet_ntoa(ipv4) != host:
                raise CommandError("invalidRules")
        scheme = parts[1]
        return cls(scheme, host.strip("[]"), int(endpoint["port"] or DEFAULT_WEB_PORT[scheme]))

    @property
    def authority(self):
        if self.port != DEFAULT_WEB_PORT[self.scheme]:
            return format_address((self.host, self.port))
        return f"[{self.host}]" if ":" in self.host else self.host

    @property
    def url(self):
        return f"{self.scheme}://{self.authority}"


def install_map_request_framing():
    from mitmproxy.proxy.layers.http import _http2

    format_headers = _http2.format_h2_request_headers

    def format_mapped_headers(context, event):
        fields = yield from format_headers(context, event)
        if getattr(event.request, "_mitten_map_chunked", False):
            return [(name, value) for name, value in fields if name.lower() != b"transfer-encoding"]
        return fields

    patch_once(_http2, "format_h2_request_headers", format_mapped_headers)


@dataclass(frozen=True)
class RuleSimulation:
    mode: str
    latency_ms: Optional[int] = None
    upload_bytes_per_second: Optional[int] = None
    download_bytes_per_second: Optional[int] = None
    timeout_ms: Optional[int] = None
    attempt_limit: Optional[int] = None

    @classmethod
    def parse(cls, fields):
        if type(fields) is not dict:
            raise CommandError("invalidRules")
        mode = fields.get("mode")
        attempt_limit = fields.get("attemptLimit")
        if "attemptLimit" in fields and (mode not in ("offline", "timeout", "drop")
                                        or not cls.valid_number(attempt_limit, 1, SIMULATION_MAX_ATTEMPTS)):
            raise CommandError("invalidRules")
        keys = fields.keys() - {"attemptLimit"}
        if mode == "shape":
            values = {"latencyMs": (1, SIMULATION_MAX_MS),
                      "uploadBytesPerSecond": (SIMULATION_MIN_RATE, SIMULATION_MAX_RATE),
                      "downloadBytesPerSecond": (SIMULATION_MIN_RATE, SIMULATION_MAX_RATE)}
            keys = fields.keys() - {"mode"}
            if keys and keys <= values.keys() and all(cls.valid_number(fields[key], *values[key]) for key in keys):
                return cls(mode, fields.get("latencyMs"), fields.get("uploadBytesPerSecond"),
                           fields.get("downloadBytesPerSecond"))
        elif mode == "timeout" and keys == {"mode", "timeoutMs"}:
            if cls.valid_number(fields["timeoutMs"], 1, SIMULATION_MAX_MS):
                return cls(mode, timeout_ms=fields["timeoutMs"], attempt_limit=attempt_limit)
        elif mode in ("offline", "drop") and keys == {"mode"}:
            return cls(mode, attempt_limit=attempt_limit)
        raise CommandError("invalidRules")

    @staticmethod
    def valid_number(value, lower, upper):
        return type(value) is int and lower <= value <= upper

    def evidence(self):
        fields = {"latencyMs": self.latency_ms, "uploadBytesPerSecond": self.upload_bytes_per_second,
                  "downloadBytesPerSecond": self.download_bytes_per_second, "timeoutMs": self.timeout_ms,
                  "attemptLimit": self.attempt_limit}
        return dict(mode=self.mode, **{key: value for key, value in fields.items() if value is not None})


@dataclass(frozen=True)
class SavedRule:
    id: str
    app: Optional[str]
    enabled: bool
    match: RuleMatch
    mock: Optional[RuleMock] = None
    phases: frozenset = frozenset()
    addresses: tuple = ()
    localhost_port: Optional[int] = None
    mapped_origin: Optional[MapOrigin] = None
    destination_path: Optional[bytes] = None
    executable_path: Optional[str] = None
    rewrite: Optional[RuleRewrite] = None
    simulation: Optional[RuleSimulation] = None
    attempt_series: Optional[str] = None
    conditions: Optional[RuleConditions] = None

    def condition_matches(self, evidence, *, allow_pending=False):
        if self.conditions is None:
            return True
        if evidence is None:
            return False
        if callable(evidence):
            evidence = evidence()
        # Active simulations keep only their admission-time predicate results. A new
        # condition might outrank the admitted winner and must conservatively retire it.
        result = (evidence.get(self.conditions, True) if isinstance(evidence, dict)
                  else self.conditions.evaluate(evidence))
        return result is True or allow_pending and result is None

    def pending_action(self):
        """Identify the published action without retaining a retired mock body or its transfer name."""
        if self.mock is None:
            return (self.id, self.match, self.phases, self.conditions)
        mock = self.mock
        digest = mock.file.sha256 if mock.file else hashlib.sha256(mock.body).hexdigest()
        return (self.id, self.match, mock.status, mock.headers, digest, mock.delay_ms, self.conditions)

    @classmethod
    def parse(cls, fields, policy, *, allow_files=False):
        if type(fields) is not dict:
            raise CommandError("invalidRules")
        required = {"id", "enabled", "match", "action"}
        scope = fields.get("scope")
        web_scope = scope in ("anyApp", "appPath")
        required.add("scope" if web_scope else "app")
        if scope == "appPath":
            required.add("executablePath")
        if not required <= fields.keys() or fields.keys() - required - {"route", "localhostPort", "attemptSeries", "conditions"}:
            raise CommandError("invalidRules")
        ident, app, enabled, action = fields["id"], fields.get("app"), fields["enabled"], fields["action"]
        if (type(ident) is not str or not COMMAND_ID.fullmatch(ident)
                or (not web_scope and (type(app) is not str or app not in policy.apps))
                or type(enabled) is not bool or type(action) is not dict):
            raise CommandError("invalidRules")
        if "attemptSeries" in fields and action.keys() != {"simulation"}:
            raise CommandError("invalidRules")
        conditions = RuleConditions.parse(fields["conditions"]) if "conditions" in fields else None
        match = RuleMatch.parse(fields["match"])
        path = fields.get("executablePath")
        if scope == "appPath" and (not valid_path(path) or safe_text(path, 4096) != path):
            raise CommandError("invalidRules")
        if web_scope and ("route" in fields or "localhostPort" in fields):
            raise CommandError("invalidRules")
        port = fields.get("localhostPort")
        if "localhostPort" in fields and (not policy.development or not valid_port(port)):
            raise CommandError("invalidRules")
        if action.keys() == {"mock"}:
            mock = RuleMock.parse(action["mock"], match.method, allow_files=allow_files)
            addresses = rule_addresses(fields["route"]) if "route" in fields else ()
            return cls(ident, app, enabled, match, mock=mock, addresses=addresses, localhost_port=port,
                       executable_path=path, conditions=conditions)
        if action.keys() == {"break"} and "route" not in fields:
            return cls(ident, app, enabled, match, phases=rule_phases(action["break"]), localhost_port=port,
                       executable_path=path, conditions=conditions)
        if action.keys() == {"rewrite"} and web_scope and canonical_uuid(ident.lower()):
            return cls(ident, app, enabled, match, executable_path=path, rewrite=RuleRewrite.parse(action["rewrite"]),
                       conditions=conditions)
        if action.keys() == {"simulation"} and web_scope and canonical_uuid(ident.lower()):
            simulation = RuleSimulation.parse(action["simulation"])
            if conditions is not None and conditions.requires_body and simulation.upload_bytes_per_second:
                raise CommandError("invalidRules")
            series = fields.get("attemptSeries")
            if "attemptSeries" in fields:
                if simulation.attempt_limit is None or type(series) is not str or not canonical_uuid(series.lower()):
                    raise CommandError("invalidRules")
                series = series.lower()
            return cls(ident, app, enabled, match, executable_path=path, simulation=simulation,
                       attempt_series=series, conditions=conditions)
        if (action.keys() in ({"mapRemote"}, {"mapRemote", "destinationPath"})
                and "route" not in fields and conditions is None and (web_scope or port is not None)):
            destination = MapOrigin.parse(action["mapRemote"])
            if (match.method is not None and match.method.upper() == b"CONNECT"
                    or action["mapRemote"] != destination.url):
                raise CommandError("invalidRules")
            if match.url is not None:
                url = match.url.decode("utf-8")
                source = RULE_URL.fullmatch(url)
                source_origin = MapOrigin.parse(url[:source.end(1)])
                if ((port is not None and source_origin.port != port) or not url[source.end(1):].startswith("/")
                        or destination == source_origin):
                    raise CommandError("invalidRules")
            elif (len(match.path) + int(match.prefix) > MAP_SOURCE_PATH_LIMIT
                    or (port is not None and match.port != port)
                    or match.matches_origin(destination.scheme, domain_key(destination.host), destination.port)):
                raise CommandError("invalidRules")
            override = None
            if "destinationPath" in action:
                value = action["destinationPath"]
                if (type(value) is not str or len(value) > MAP_DESTINATION_PATH_LIMIT
                        or not MAP_DESTINATION_PATH.fullmatch(value)):
                    raise CommandError("invalidRules")
                override = value.encode("ascii")
            return cls(ident, app, enabled, match, localhost_port=port, mapped_origin=destination,
                       destination_path=override, executable_path=path)
        raise CommandError("invalidRules")


def parse_saved_rules(revision, rules, committed_policy, *, allow_files=False):
    """Validate an entire replacement against the committed apps before installing any of it."""
    if type(revision) is not int or not 1 <= revision < 2 ** 63 or type(rules) is not list:
        raise CommandError("invalidRules")
    if committed_policy is None or revision > committed_policy.revision:
        raise CommandError("policyNotInstalled")
    if len(rules) > RULE_LIMIT:
        raise CommandError("tooLarge")
    parsed = tuple(SavedRule.parse(fields, committed_policy, allow_files=allow_files) for fields in rules)
    if len({rule.id for rule in parsed}) != len(parsed):
        raise CommandError("invalidRules")
    mocks = tuple(rule.mock for rule in parsed if rule.mock is not None)
    files = tuple(mock.file for mock in mocks if mock.file is not None)
    if len({file.name for file in files}) != len(files):
        raise CommandError("invalidRules")
    if sum(mock.file.size if mock.file else len(mock.body) for mock in mocks) > MOCK_SET_LIMIT:
        raise CommandError("tooLarge")
    return parsed


def select_saved_rule(rules, committed_policy, app, binding, *, method, url, scheme, host, port, path, localhost_port=None,
                      condition_evidence=None, allow_pending=False):
    """Pick one rule for an eligible request. The caller supplies verified app evidence, the captured
    URL string, raw method and path bytes, and the request's host and effective HTTP(S) port."""
    if (not binding or committed_policy is None or committed_policy.binding(app, localhost_port) != binding
            or scheme not in DEFAULT_WEB_PORT):
        return None
    try:
        original = url.encode("utf-8")
    except UnicodeEncodeError:
        original = None
    host = domain_key(host)
    port = DEFAULT_WEB_PORT[scheme] if port is None else port
    path = path.partition(b"?")[0]
    head = method.upper() == b"HEAD"
    candidates = (rule for rule in rules if rule.enabled and rule.app == app and rule.localhost_port == localhost_port
                  and not (head and rule.mock and rule.mock.body)
                  and rule.match.matches(method, original, scheme, host, port, path)
                  and rule.condition_matches(condition_evidence, allow_pending=allow_pending))
    # max returns the first candidate on ties, preserving the submitted list order.
    return max(candidates, key=lambda rule: rule.match.priority, default=None)


def header_pairs(headers, managed, body, limit, *, invalid, charset):
    """Name and value bytes for each ["name", "value"] the app sent. A pair that is malformed or names a
    managed field raises `invalid`, more than `limit` bytes of fields raise tooLarge, and a
    Content-Type whose charset does not fit a non-empty body raises `charset`."""
    pairs, size = [], 0
    for pair in headers:
        if type(pair) is not list or len(pair) != 2:
            raise CommandError(invalid)
        name, value = rule_bytes(pair[0], "ascii"), rule_bytes(pair[1], "latin-1")
        if not HTTP_TOKEN.fullmatch(name) or name.lower() in managed or not MOCK_HEADER_VALUE.fullmatch(value):
            raise CommandError(invalid)
        size += len(name) + len(value) + 8
        if size > limit:
            raise CommandError("tooLarge")
        if name.lower() == b"content-type" and body and not utf8_matches_charset(pair[1], body):
            raise CommandError(charset)
        pairs.append((name, value))
    return pairs

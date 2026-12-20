"""Validate request conditions and match original, bounded request evidence."""
from __future__ import annotations

from dataclasses import dataclass
from decimal import Decimal
import json
import re
from urllib.parse import unquote_to_bytes

from mitten_common import FRAME_LIMIT, CommandError

ITEM_LIMIT = 8
NAME_LIMIT = 256
VALUE_LIMIT = 512
NUMBER_LIMIT = 64
EXPONENT_LIMIT = 10_000
PATH_DEPTH = 32
JSON_DEPTH = 64
JSON_BODY_LIMIT = 256 * 1024
FIELD_LIMIT = 4096
HTTP_TOKEN = rb"[!#$%&'*+.^_`|~0-9A-Za-z-]+"
HEADER_NAME = re.compile(HTTP_TOKEN)
HEADER_VALUE = re.compile(rb"[\t\x20-\x7e\x80-\xff]*")
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f]")
JSON_NUMBER = re.compile(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE]([+-]?[0-9]+))?")
PATH_SEGMENT = re.compile(r"\.([A-Za-z_][A-Za-z0-9_]*)|\[(0|[1-9][0-9]{0,5})\]")
# A bare semicolon may be interpreted as an alternate parameter delimiter by an origin.
INVALID_QUERY = re.compile(rb"%(?![0-9A-Fa-f]{2})|[\x00-\x20\x7f#;]")
JSON_MEDIA = re.compile(rb"application/(?:json|" + HTTP_TOKEN + rb"\+json)", re.IGNORECASE)
MEDIA_PARAMETER = re.compile(rb"[ \t]*;[ \t]*(" + HTTP_TOKEN + rb")[ \t]*=[ \t]*(" + HTTP_TOKEN
                             + rb'|"(?:[\t\x20-\x21\x23-\x5b\x5d-\x7e\x80-\xff]|\\[\t\x20-\x7e\x80-\xff])*")')
TEXT_COMPARISONS = ("equals", "notEquals", "contains")
NUMBER_COMPARISONS = ("greaterThan", "lessThan")
PRESENCE_COMPARISONS = ("exists", "missing")
MISSING = object()
UNAVAILABLE = object()
PENDING = object()


def bounded_text(value, limit, *, nonempty=False):
    if type(value) is not str or nonempty and not value or CONTROL.search(value):
        raise CommandError("invalidRules")
    try:
        encoded = value.encode("utf-8")
    except UnicodeError:
        raise CommandError("invalidRules") from None
    if len(encoded) > limit:
        raise CommandError("invalidRules")
    return encoded


def decimal_number(value):
    if len(value) > NUMBER_LIMIT:
        return None
    match = JSON_NUMBER.fullmatch(value)
    if match is None or match[1] is not None and abs(int(match[1])) > EXPONENT_LIMIT:
        return None
    return Decimal(value)


def json_path(name):
    if not name.startswith("$"):
        raise CommandError("invalidRules")
    components = []
    cursor = 1
    while cursor < len(name):
        match = PATH_SEGMENT.match(name, cursor)
        if match is None or len(components) >= PATH_DEPTH:
            raise CommandError("invalidRules")
        components.append(match[1] if match[1] is not None else int(match[2]))
        cursor = match.end()
    return tuple(components)


@dataclass(frozen=True, repr=False)
class ConditionItem:
    source: str
    name: str
    comparison: str
    value: str | None
    key: bytes | str | tuple
    number: Decimal | None = None

    @classmethod
    def parse(cls, fields):
        if type(fields) is not dict:
            raise CommandError("invalidRules")
        source, name, comparison = (fields.get(key) for key in ("source", "name", "comparison"))
        required = {"source", "name", "comparison"}
        if comparison in PRESENCE_COMPARISONS:
            if fields.keys() != required:
                raise CommandError("invalidRules")
            value = None
        elif comparison in TEXT_COMPARISONS + NUMBER_COMPARISONS:
            if fields.keys() != required | {"value"}:
                raise CommandError("invalidRules")
            value = fields["value"]
            bounded_text(value, VALUE_LIMIT, nonempty=comparison == "contains")
        else:
            raise CommandError("invalidRules")
        encoded = bounded_text(name, NAME_LIMIT, nonempty=True)
        if source == "header" and HEADER_NAME.fullmatch(encoded):
            if value is not None and any(ord(char) > 255 for char in value):
                raise CommandError("invalidRules")
            key = encoded.lower()
        elif source == "query":
            key = name
        elif source == "json":
            key = json_path(name)
        else:
            raise CommandError("invalidRules")
        number = None
        if comparison in NUMBER_COMPARISONS:
            number = decimal_number(value)
            if number is None:
                raise CommandError("invalidRules")
        return cls(source, name, comparison, value, key, number)

    def evaluate(self, evidence):
        found = evidence.values(self)
        if found is PENDING:
            return None
        if found is UNAVAILABLE:
            return False
        if found is MISSING:
            return self.comparison == "missing"
        if self.comparison == "exists":
            return True
        if self.comparison == "missing":
            return False
        if self.comparison == "notEquals":
            return all(value != self.value for value in found)
        if self.comparison == "equals":
            return any(value == self.value for value in found)
        if self.comparison == "contains":
            return any(self.value in value for value in found)
        for value in found:
            if self.source == "json" and type(value) is not JSONNumber:
                continue
            number = decimal_number(value)
            if number is not None and (number > self.number if self.comparison == "greaterThan" else number < self.number):
                return True
        return False


@dataclass(frozen=True, repr=False)
class RuleConditions:
    mode: str
    items: tuple[ConditionItem, ...]

    @classmethod
    def parse(cls, fields):
        if (type(fields) is not dict or fields.keys() != {"mode", "items"}
                or fields["mode"] not in ("all", "any") or type(fields["items"]) is not list
                or not 1 <= len(fields["items"]) <= ITEM_LIMIT):
            raise CommandError("invalidRules")
        return cls(fields["mode"], tuple(ConditionItem.parse(item) for item in fields["items"]))

    @property
    def requires_body(self):
        return any(item.source == "json" for item in self.items)

    def evaluate(self, evidence):
        """True/False or None if a still-pending body could change the outcome."""
        if self in evidence.results:
            return evidence.results[self]
        decisive = self.mode == "any"
        pending = False
        for item in self.items:
            result = item.evaluate(evidence)
            if result is decisive:
                break
            pending |= result is None
        else:
            result = None if pending else not decisive
        evidence.results[self] = result
        return result


def header_values(fields):
    result = {}
    remaining = FRAME_LIMIT
    for index, (name, value) in enumerate(fields):
        if index >= FIELD_LIMIT or type(name) is not bytes or type(value) is not bytes:
            return UNAVAILABLE
        remaining -= len(name) + len(value) + 8
        if remaining < 0 or not HEADER_NAME.fullmatch(name) or not HEADER_VALUE.fullmatch(value):
            return UNAVAILABLE
        # The event wire and native header inspector use Latin-1 for the original bytes.
        result.setdefault(name.lower(), []).append(value.decode("latin-1"))
    return result


def query_values(path):
    if type(path) is not bytes or len(path) > FRAME_LIMIT:
        return UNAVAILABLE
    query = path.partition(b"?")[2]
    if query.count(b"&") >= FIELD_LIMIT or INVALID_QUERY.search(query):
        return UNAVAILABLE
    result = {}
    try:
        for field in query.split(b"&"):
            if not field:
                continue
            name, _, value = field.partition(b"=")
            name = unquote_to_bytes(name).decode("utf-8")
            value = unquote_to_bytes(value).decode("utf-8")
            result.setdefault(name, []).append(value)
    except UnicodeError:
        return UNAVAILABLE
    return result


def json_media_type(value):
    """Accept a single valid JSON media type with an absent or explicit UTF-8 charset."""
    encoded = value.encode("latin-1").strip(b" \t")
    media = encoded.partition(b";")[0]
    if not JSON_MEDIA.fullmatch(media.rstrip(b" \t")):
        return False
    cursor = len(media)
    parameters = set()
    while cursor < len(encoded):
        match = MEDIA_PARAMETER.match(encoded, cursor)
        if match is None:
            return False
        name = match[1].lower()
        if name in parameters:
            return False
        parameters.add(name)
        if name == b"charset":
            charset = match[2].lower()
            if charset not in (b"utf-8", b"utf8", b'"utf-8"', b'"utf8"'):
                return False
        cursor = match.end()
    return True


def json_length(headers):
    """Expected byte length if declared, None if unknown, or UNAVAILABLE if ineligible."""
    if headers is UNAVAILABLE or b"trailer" in headers:
        return UNAVAILABLE
    media = headers.get(b"content-type", ())
    if len(media) != 1 or not json_media_type(media[0]):
        return UNAVAILABLE
    encoding = headers.get(b"content-encoding", ())
    transfer = headers.get(b"transfer-encoding", ())
    lengths = headers.get(b"content-length", ())
    if (encoding and (len(encoding) != 1 or encoding[0].strip(" \t").lower() != "identity")
            or transfer and (lengths or len(transfer) != 1 or transfer[0].strip(" \t").lower() != "chunked")):
        return UNAVAILABLE
    if not lengths:
        return None
    if len(lengths) != 1 or not re.fullmatch(r"[0-9]+", lengths[0]):
        return UNAVAILABLE
    digits = lengths[0].lstrip("0")
    if not digits or len(digits) > len(str(JSON_BODY_LIMIT)):
        return UNAVAILABLE
    length = int(digits)
    return length if 2 <= length <= JSON_BODY_LIMIT else UNAVAILABLE


class JSONNumber(str):
    """Keep the literal number spelling, without interpreting it as a float or a string."""


def invalid_json_constant(_value):
    raise ValueError("invalid JSON number")


def object_pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        key.encode("utf-8")  # Reject unpaired escaped surrogates.
        result[key] = value
    return result


def validate_json_tree(value, depth=0):
    if type(value) in (dict, list):
        if depth >= JSON_DEPTH:
            raise ValueError("JSON nesting limit")
        children = value.values() if type(value) is dict else value
        for child in children:
            validate_json_tree(child, depth + 1)
    elif type(value) is str:
        value.encode("utf-8")  # Reject unpaired escaped surrogates anywhere in the document.


def json_document(raw):
    try:
        document = json.loads(raw.decode("utf-8"), parse_int=JSONNumber, parse_float=JSONNumber,
                              parse_constant=invalid_json_constant, object_pairs_hook=object_pairs)
        if type(document) not in (dict, list):
            return UNAVAILABLE
        validate_json_tree(document)
    except (ValueError, RecursionError):
        return UNAVAILABLE
    return document


def json_values(document, item):
    if document is UNAVAILABLE or document is PENDING:
        return document
    for part in item.key:
        if type(part) is str and type(document) is dict:
            if part not in document:
                return MISSING
            document = document[part]
        elif type(part) is int and type(document) is list:
            if part >= len(document):
                return MISSING
            document = document[part]
        else:
            return UNAVAILABLE
    if type(document) in (dict, list):
        # Presence comparisons care only that the location resolves.
        return () if item.comparison in PRESENCE_COMPARISONS else UNAVAILABLE
    if document is None:
        return ("null",)
    if type(document) is bool:
        return ("true" if document else "false",)
    return (document,)


class RequestEvidence:
    """One flow's unmodified headers and target, with its body attached at the request hook.

    Query parsing and JSON decoding are shared across all candidate conditions. The caller can
    release this object once it has made the request's rule decisions.
    """

    def __init__(self, request):
        self.results = {}
        self._headers = header_values(request.headers.fields)
        target = getattr(request, "mitten_target", None)
        self._path = target[2] if target else request.data.path
        self._query = PENDING
        self._length = json_length(self._headers)
        available = self._length is not UNAVAILABLE and not request.stream
        self._raw = self._document = PENDING if available else UNAVAILABLE

    def complete(self, request):
        if self._raw is not PENDING:
            return
        # Decisive header-time results stay correct; only a pending body outcome can change.
        for unresolved in [rule for rule, result in self.results.items() if result is None]:
            del self.results[unresolved]
        raw = request.raw_content
        if (request.stream or request.trailers or type(raw) is not bytes or len(raw) > JSON_BODY_LIMIT
                or self._length is not None and self._length != len(raw)):
            self._raw = self._document = UNAVAILABLE
        else:
            self._raw = raw

    def values(self, item):
        if item.source == "header":
            return self._headers if self._headers is UNAVAILABLE else self._headers.get(item.key, MISSING)
        if item.source == "query":
            if self._query is PENDING:
                self._query = query_values(self._path)
            return self._query if self._query is UNAVAILABLE else self._query.get(item.key, MISSING)
        if self._document is PENDING and self._raw is not PENDING:
            self._document = json_document(self._raw)
            self._raw = UNAVAILABLE
        return json_values(self._document, item)

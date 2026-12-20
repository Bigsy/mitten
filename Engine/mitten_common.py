"""Helpers the engine's modules share.

Limits, loopback addresses and ports, header fields, hosts and authorities, the process behind a
connection, and the event socket's frames and command lines.
"""
import ctypes
import errno
import functools
import ipaddress
import json
import re
import struct

from mitmproxy import ctx

BODY_LIMIT = 64 * 1024
HEADER_LIMIT = 16 * 1024
FRAME_LIMIT = 512 * 1024
# The cap remains unchanged for files, inline compatibility and breakpoint edits.
COMMAND_LIMIT = FRAME_LIMIT
# The two messages of a flow: the phases a breakpoint pauses and the sides a body is kept for.
SIDES = ("request", "response")
# <sys/un.h>: the PID of the process holding the other end of a Unix domain socket.
SOL_LOCAL = 0
LOCAL_PEERPID = 2
# <sys/ucred.h>: LOCAL_PEERCRED fills a struct xucred, whose cr_version is XUCRED_VERSION and cr_uid follows it.
LOCAL_PEERCRED = 1
XUCRED_VERSION = 0
XUCRED_SIZE = 76
COMMAND_ID = re.compile(r"[\x21-\x7e]{1,128}")
# 64 lowercase hex digits: a SHA-256 digest such as a rule key, or the project password's 32 bytes.
SHA256_HEX = re.compile(r"[0-9a-f]{64}")
DEFAULT_WEB_PORT = {"http": 80, "https": 443}
# Hop-by-hop fields.
HOP_HEADERS = frozenset((b"connection", b"keep-alive", b"proxy-connection", b"te", b"trailer", b"upgrade"))

# The two loopback addresses the redirector captures, each with the other family's address.
LOOPBACK_PAIRS = {"127.0.0.1": "::1", "::1": "127.0.0.1"}
def valid_port(port):
    return type(port) is int and 0 < port < 65536


def loopback_address(address):
    """The canonical 127.0.0.1 or ::1 and port of a (host, port, ...) address, or None."""
    if not address or len(address) < 2:
        return None
    host, port = address[0], address[1]
    if type(host) is not str or not valid_port(port):
        return None
    try:
        parsed = ipaddress.ip_address(host)
    except ValueError:
        return None
    if getattr(parsed, "scope_id", None):
        return None
    canonical = str(parsed)
    return (canonical, port) if canonical in LOOPBACK_PAIRS else None


def mode_name(client):
    """The proxy mode a client connection arrived through, such as local or reverse, or None."""
    return getattr(getattr(client, "proxy_mode", None), "type_name", None)


def flow_metadata(flow):
    return getattr(flow, "metadata", None) or {}


def proxy_handler(client_id):
    """The pinned proxy server's handler for a client connection, or None once it has gone."""
    proxy = ctx.master.addons.get("proxyserver")
    return proxy.connections.get(client_id) if proxy else None


def client_transport(client, handler):
    return handler.transports.get(client) if handler else None


def patch_once(owner, name, wrapper):
    """Set owner.name to wrapper, unless a patch_once wrapper is already there: patches never stack, even
    across copies of this module. Return a function that puts the replaced value back while wrapper is
    still in place, so a later wrapper by someone else stays, or None when nothing changed."""
    current = vars(owner).get(name)
    if getattr(current, "_mitten_patch", False) is True:
        return None
    own = name in vars(owner)
    # A bound method reads its attributes from its function.
    getattr(wrapper, "__func__", wrapper)._mitten_patch = True
    setattr(owner, name, wrapper)

    def restore():
        if vars(owner).get(name) is wrapper:
            if own:
                setattr(owner, name, current)
            else:
                delattr(owner, name)

    return restore


def safe_text(value, limit):
    return value.encode("utf-8", "replace")[:limit].decode("utf-8", "ignore")


def field_pairs(fields):
    """Name and value pairs for header or trailer fields, within HEADER_LIMIT and 128 fields, and whether
    any were left out."""
    pairs = []
    remaining = HEADER_LIMIT
    for name, value in fields:
        if len(name) + len(value) + 8 > remaining or len(pairs) == 128:
            return pairs, True
        remaining -= len(name) + len(value) + 8
        pairs.append([name.decode("latin-1"), value.decode("latin-1")])
    return pairs, False


def headers(message):
    pairs, truncated = field_pairs(message.headers.fields)
    return {"headers": pairs, "headersTruncated": True} if truncated else {"headers": pairs}


def trailers(message):
    """A message's trailer fields, such as grpc-status, bounded as its headers are; nothing without them."""
    fields = getattr(message, "trailers", None)
    if not fields:
        return {}
    pairs, truncated = field_pairs(fields.fields)
    return {"trailers": pairs, "trailersTruncated": True} if truncated else {"trailers": pairs}


def connection_tokens(fields):
    """The lowercased field names that a message's Connection fields nominate."""
    return {token.strip().lower() for name, value in fields if name.lower() == b"connection"
            for token in value.split(b",")}


def strip_map_headers(message, denied, *, forwarded=False):
    fields = message.headers.fields
    # These validated fields describe the message framing, including an upload
    # already streaming through the HTTP layer. They are independent of routing.
    nominated = connection_tokens(fields) - {b"content-length", b"transfer-encoding"}
    remove = denied | HOP_HEADERS | nominated
    message.headers.fields = tuple((name, value) for name, value in fields if name.lower() not in remove
                                   and not (forwarded and name.lower().startswith(b"x-forwarded-")))


def original_url(request):
    target = getattr(request, "mitten_target", None)
    if target and target[0] and target[1]:
        try:
            scheme, authority, path = (part.decode("ascii") for part in target)
            return f"{scheme}://{authority}{path}"
        except (UnicodeError, AttributeError):
            pass
    if request.first_line_format != "authority" and request.host_header:
        path = "" if request.path == "*" else request.path
        return f"{request.scheme}://{request.host_header}{path}"
    url, host = request.url, request.host
    # Without a Host header the URL names the address the client connected to, and the pinned engine
    # writes an IPv6 address there without brackets: http://::1:8080/ for [::1]:8080. Add them. An
    # authority-form target keeps its form.
    start = len(request.scheme) + 3
    if request.first_line_format != "authority" and ":" in host and url[start:start + len(host)] == host:
        return f"{url[:start]}[{host}]{url[start + len(host):]}"
    return url


DOMAIN_NAME = re.compile(r"[a-z0-9_-]{1,63}(?:\.[a-z0-9_-]{1,63})*")


def domain_key(host):
    """The one normalised key that names a domain everywhere: a lowercased IDNA (A-label) hostname without
    a trailing dot, a dotted-decimal IPv4 address, or a compressed IPv6 address in brackets. Ports are
    not part of it. None when host names no usable domain. Tests/Vectors/domain-keys.json is shared with
    the app's AppIdentity.domainKey."""
    if type(host) is not str or not host:
        return None
    text = host
    if text.startswith("[") or text.endswith("]"):
        if not (text.startswith("[") and text.endswith("]")):
            return None
        text = text[1:-1]
    try:
        address = ipaddress.ip_address(text.split("%", 1)[0] if ":" in text else text)
    except ValueError:
        address = None
    if address is not None:
        return f"[{ipv6_text(address)}]" if address.version == 6 else str(address)
    if host.startswith("["):
        return None
    name = text[:-1] if text.endswith(".") else text
    if not name or len(name) > 253:
        return None
    try:
        name = name.encode("idna").decode("ascii")
    except UnicodeError:
        return None
    name = name.lower()
    return name if DOMAIN_NAME.fullmatch(name) else None


def ipv6_text(address):
    """RFC 5952 text for an IPv6 address, as the app's AppIdentity.domainKey writes it: lowercase hextets with
    the first longest run of two or more zero hextets shortened to "::". Python 3.13 and later write an
    IPv4-mapped address in dotted form (::ffff:192.0.2.1), which would no longer match the app's keys."""
    hextets = [format(int.from_bytes(address.packed[index:index + 2], "big"), "x") for index in range(0, 16, 2)]
    best, length, start = None, 1, None
    for index, hextet in enumerate(hextets + ["end"]):
        if hextet == "0":
            start = index if start is None else start
        elif start is not None:
            if index - start > length:
                best, length = start, index - start
            start = None
    if best is None:
        return ":".join(hextets)
    return ":".join(hextets[:best]) + "::" + ":".join(hextets[best + length:])


def format_address(address):
    """host:port with IPv6 in brackets, or None. An IPv6 address is written as the app's keys write it."""
    if not address or len(address) < 2 or address[0] in (None, ""):
        return None
    host = str(address[0])
    if ":" not in host:
        return f"{host}:{address[1]}"
    bare, separator, zone = host.partition("%")
    try:
        host = ipv6_text(ipaddress.IPv6Address(bare)) + separator + zone
    except ValueError:
        pass
    return f"[{host}]:{address[1]}"


def valid_path(path):
    """An absolute path with no empty, '.' or '..' component and no trailing slash."""
    return (type(path) is str and path.startswith("/") and len(path) > 1 and not path.endswith("/")
            and len(path.encode("utf-8", "surrogatepass")) <= 4096 and "\0" not in path
            and all(part not in ("", ".", "..") for part in path.split("/")[1:]))


def sni_extension_sent(hello):
    """Whether a ClientHello carries a server_name extension at all, valid or not."""
    try:
        extensions = hello._client_hello.extensions.extensions
    except AttributeError:
        return False
    return any(getattr(extension, "type", None) == 0x00 for extension in extensions)


def request_authorities(request):
    """Every authority a request names and that serialization could forward: an absolute-form or HTTP/2
    :authority target, and every Host field."""
    found = []
    authority = getattr(request.data, "authority", b"") or b""
    if authority:
        found.append(authority.decode("utf-8", "surrogateescape") if isinstance(authority, bytes) else authority)
    found.extend(request.headers.get_all("host"))
    return found


AUTHORITY = re.compile(r"(?:\[(?P<v6>[0-9A-Fa-f:.]+)\]|(?P<host>[^\[\]:@/?#\s]+))(?::(?P<port>[0-9]{1,5}))?")


def authority_key(authority):
    """The domain key of a host[:port] or [IPv6][:port] authority, or None if it is not strictly one."""
    if type(authority) is not str:
        return None
    match = AUTHORITY.fullmatch(authority)
    if match is None or (match["port"] is not None and not valid_port(int(match["port"]))):
        return None
    if match["v6"] is not None:
        key = domain_key(match["v6"])
        return key if key and key.startswith("[") else None
    return domain_key(match["host"])


def canonical_endpoint(endpoint):
    """The numeric destination and port the provider saw before proxying the flow."""
    match = AUTHORITY.fullmatch(endpoint) if isinstance(endpoint, str) else None
    if not match or not match["port"] or not valid_port(int(match["port"])):
        return None
    try:
        address = ipaddress.ip_address(match["v6"] or match["host"])
    except ValueError:
        return None
    return format_address((str(address), int(match["port"])))


def peer_uid(connection):
    """The user ID of the process at the other end of a Unix domain socket, or None."""
    try:
        version, uid = struct.unpack_from("=II", connection.getsockopt(SOL_LOCAL, LOCAL_PEERCRED, XUCRED_SIZE))
    except (OSError, struct.error):
        return None
    return uid if version == XUCRED_VERSION else None


def system_process(path):
    if path.startswith("/System/Cryptexes/"):
        outer = path.split("/", 4)
        if len(outer) < 5:
            return True
        path = "/" + outer[4]
    return path.startswith(("/System/Library/", "/System/Cryptexes/", "/usr/libexec/",
                            "/usr/sbin/", "/sbin/", "/Library/Apple/"))


@functools.lru_cache(maxsize=1)
def process_signature_calls():
    try:
        lib = ctypes.CDLL(None)
        lib.proc_pidinfo.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int)
        lib.csops.argtypes = (ctypes.c_int, ctypes.c_uint, ctypes.c_void_p, ctypes.c_size_t)
        return lib.proc_pidinfo, lib.csops
    except (OSError, AttributeError):
        return None


def running_code_hash(pid, pid_version):
    """Read the kernel's CDHash for the provider's process generation, never from the bundle on disk."""
    calls = process_signature_calls()
    if calls is None or type(pid) is not int or not 0 < pid < 2**31 or type(pid_version) is not int:
        return None
    pidinfo, csops = calls
    words = (ctypes.c_uint64 * 7)()
    digest = ctypes.create_string_buffer(20)

    def same_process():
        # XNU proc_uniqidentifierinfo, also used by ProcessCatalog and ProcessVerifier.
        return (pidinfo(pid, 17, 0, words, ctypes.sizeof(words)) == ctypes.sizeof(words)
                and ctypes.c_uint32.from_buffer(words, 32).value == pid_version)

    # XNU codesign.h: CS_OPS_CDHASH = 5, CS_CDHASH_LEN = 20.
    if same_process() and csops(pid, 5, digest, len(digest)) == 0 and same_process():
        return digest.raw.hex()
    return None


def could_be_tls(data):
    """Whether these first client bytes could start a TLS record: 0x16, then 0x03, then 0x00 to 0x04."""
    return (len(data) > 0 and data[0] == 0x16 and (len(data) < 2 or data[1] == 0x03)
            and (len(data) < 3 or data[2] <= 0x04))


def dial_status(message):
    """The FlowStatus for a failed upstream dial, from its error message."""
    found = re.search(r"\[Errno (\d+)\]", message or "")
    code = int(found.group(1)) if found else None
    if code == errno.ECONNREFUSED:
        return "refused"
    if code in (errno.EHOSTUNREACH, errno.ENETUNREACH, errno.EHOSTDOWN, errno.ENETDOWN, errno.EADDRNOTAVAIL):
        return "unreachable"
    if code == errno.ETIMEDOUT:
        return "timedOut"
    if message and ("nodename nor servname" in message or "not known" in message):
        return "unreachable"
    return "error"


def encode_frame(event):
    def encode():
        return json.dumps(event, separators=(",", ":"), ensure_ascii=False).encode("utf-8")

    frame = encode()
    if len(frame) <= FRAME_LIMIT:
        return frame
    # Timing is optional capture evidence. It must not cost a complete URL or message snapshot.
    if "timing" in event:
        del event["timing"]
        frame = encode()
        if len(frame) <= FRAME_LIMIT:
            return frame
    for direction in ("request", "response"):
        snapshot = event.get(direction)
        preview = snapshot.get("body") if snapshot else None
        if preview and preview["kind"] == "text":
            snapshot["body"] = {key: value for key, value in preview.items() if key in ("mime", "byteCount")}
            snapshot["body"]["kind"] = "unavailable"
    frame = encode()
    if len(frame) <= FRAME_LIMIT:
        return frame
    # Keep a complete URL ahead of optional headers when it fits on its own.
    url = event.pop("url", None)
    if url is None:
        return None
    for direction in ("request", "response"):
        snapshot = event.get(direction)
        if snapshot is not None and "headers" in snapshot:
            snapshot["headers"] = []
            snapshot["headersTruncated"] = True
    event["url"] = url
    frame = encode()
    if len(frame) <= FRAME_LIMIT:
        return frame
    event["urlTruncated"] = True
    event["url"] = ""
    budget = FRAME_LIMIT - len(encode())
    # Each JSON string character is escaped independently. Find the longest complete
    # prefix that fits, accounting for both escapes and UTF-8.
    left, right = 0, len(url)
    while left < right:
        middle = (left + right + 1) // 2
        size = len(json.dumps(url[:middle], ensure_ascii=False).encode("utf-8")) - 2
        if size <= budget:
            left = middle
        else:
            right = middle - 1
    event["url"] = url[:left]
    frame = encode()
    return frame if len(frame) <= FRAME_LIMIT else None


class CommandReader:
    """Split the app's command stream into lines, bounded by COMMAND_LIMIT."""

    def __init__(self, limit=COMMAND_LIMIT):
        self.limit = limit
        self.partial = bytearray()
        self.discarding = False

    def feed(self, data):
        """Return each complete line, with None once for each line over the limit."""
        lines = []
        start = 0
        while start < len(data):
            newline = data.find(b"\n", start)
            end = len(data) if newline < 0 else newline
            if not self.discarding:
                if len(self.partial) + end - start > self.limit:
                    # Report the oversized line now and skip the rest of it.
                    self.partial.clear()
                    self.discarding = True
                    lines.append(None)
                else:
                    self.partial += data[start:end]
            if newline < 0:
                break
            if not self.discarding:
                lines.append(bytes(self.partial))
                self.partial.clear()
            self.discarding = False
            start = newline + 1
        return lines


class CommandError(Exception):
    pass

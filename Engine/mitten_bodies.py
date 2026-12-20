"""Message bodies as the events report them: content codings, decoded previews and describe_body."""
from email.message import Message
import zlib

from mitten_common import BODY_LIMIT, safe_text

# The most one content coding of a stacked pair may produce on the way to a preview.
PREVIEW_STAGE = 1024 * 1024
# A preview follows at most this many gzip members.
GZIP_MEMBERS = 256
# RFC 9659: the zstd content coding uses a window of at most 8 MiB.
ZSTD_WINDOW = 8 * 1024 * 1024


def body(message):
    return describe_body(message.headers, message.raw_content)


def body_content_types(headers):
    if hasattr(headers, "get_all"):
        return headers.get_all("content-type")
    return [headers["content-type"]] if "content-type" in headers else []


def body_content_type(headers):
    """Use the last Content-Type field, as the app's complete-body reader does."""
    values = body_content_types(headers)
    return values[-1] if values else ""


def response_stream_format(headers):
    """A live stream uses raw UTF-8 bytes. Other content codings and charsets keep their normal preview."""
    encoding = coding_list(headers.get("content-encoding", "")).lower()
    if encoding not in ("", "identity"):
        return None
    content_type = media_type(body_content_type(headers))
    mime = content_type.split(";", 1)[0].strip().lower()
    if mime == "text/event-stream":
        format_ = "sse"
    elif mime in ("application/x-ndjson", "application/ndjson", "application/jsonl"):
        format_ = "ndjson"
    else:
        return None
    media = Message()
    media["Content-Type"] = content_type
    return format_ if media.get_content_charset("utf-8") in ("utf-8", "utf8") else None


def body_encoding(message):
    """The content codings and media type the spool records with a message's body."""
    return (coding_list(message.headers.get("content-encoding", "")),
            media_type(body_content_type(message.headers)))


def _decode_zstd(data, limit, out):
    """Append bounded output and report whether all frames ended. A preview can keep earlier
    frames if a later one is damaged, while a whole-body caller rejects the decoding error."""
    from compression import zstd
    options = {zstd.DecompressionParameter.window_log_max: ZSTD_WINDOW.bit_length() - 1}
    frames = 0
    while data:
        if frames == GZIP_MEMBERS or len(out) >= limit:
            return False
        decoder = zstd.ZstdDecompressor(options=options)
        out += decoder.decompress(data, max_length=limit - len(out))
        if not decoder.eof:
            return False
        data = decoder.unused_data
        frames += 1
    return True


def decode_prefix(coding, data, limit):
    """The start of `data` with one content coding undone, at most `limit` bytes. A stream cut short, or
    damaged after some output, keeps the output so far; an unknown coding gives nothing."""
    out = bytearray()
    try:
        if coding in ("gzip", "x-gzip"):
            # Members follow one another; a member cut short ends the preview where it stops. Input goes in
            # small pieces, so each member's leftover input is small however many members there are.
            view, offset, members, decoder = memoryview(data), 0, 0, None
            while offset < len(view) and len(out) < limit:
                if decoder is None:
                    if bytes(view[offset:offset + 2]) != b"\x1f\x8b" or members == GZIP_MEMBERS:
                        break
                    decoder, members = zlib.decompressobj(31), members + 1
                piece = view[offset:offset + 4096]
                out += decoder.decompress(piece, limit - len(out))
                if decoder.unconsumed_tail:
                    break
                if decoder.eof:
                    offset += len(piece) - len(decoder.unused_data)
                    decoder = None
                else:
                    offset += len(piece)
        elif coding == "deflate":
            # HTTP says zlib; some servers send raw deflate. A valid zlib header decides, as in the app.
            wrapped = (len(data) >= 2 and data[0] & 0x0F == 8 and data[0] >> 4 <= 7
                       and (data[0] << 8 | data[1]) % 31 == 0)
            out += zlib.decompressobj(zlib.MAX_WBITS if wrapped else -zlib.MAX_WBITS).decompress(data, limit)
        elif coding == "br":
            # output_buffer_limit stops at the next of the library's output blocks past the limit, so a
            # call can overshoot by one block; the result is cut to the limit.
            import brotli
            decoder = brotli.Decompressor()
            piece = decoder.process(data, output_buffer_limit=limit)
            while piece and len(out) < limit:
                out += piece
                if decoder.is_finished():
                    break
                piece = decoder.process(b"", output_buffer_limit=limit - len(out))
        elif coding == "zstd":
            _decode_zstd(data, limit, out)
    except Exception:
        pass
    return bytes(out[:limit])


def decode_whole(coding, data, limit):
    """A complete message's br or zstd coding undone: at most `limit` bytes, and whether they are the whole
    decoded body. None when the bytes do not decode, including bytes after the coded data, as for gzip."""
    out = bytearray()
    try:
        if coding == "br":
            import brotli
            decoder = brotli.Decompressor()
            # is_finished() can be true while decoded output is still held, so drain it before asking.
            # A call can overshoot output_buffer_limit by one block; the result is cut to the limit.
            piece = decoder.process(data, output_buffer_limit=limit)
            while piece:
                out += piece
                if len(out) >= limit:
                    break
                piece = decoder.process(b"", output_buffer_limit=limit - len(out))
            complete = len(out) < limit and decoder.is_finished()
        elif coding == "zstd":
            complete = _decode_zstd(data, limit, out)
        else:
            return None
    except Exception:
        return None
    return bytes(out[:limit]), complete


def media_type(value):
    """A Content-Type for a stored record: printable ASCII, at most 256 characters, or nothing."""
    # Tabs are legal whitespace around parameters; send them as spaces so the record stays printable.
    value = value.replace("\t", " ").strip()
    return value if value.isascii() and value.isprintable() and len(value) <= 256 else ""


def coding_list(value):
    """A Content-Encoding value for the spool, checked whole before any conversion: an over-long or
    non-ASCII value is never cut down to a valid list of its first codings."""
    # ASCII first: Unicode whitespace such as a no-break space must not disappear before the check.
    if not value.isascii():
        return "unrecognized"
    value = value.strip(" \t")
    return value if len(value) <= 128 else "unrecognized"


def preview_decode(sample, encoding):
    """The start of a streamed body with up to two content codings undone, at most BODY_LIMIT + 1 bytes,
    or None when nothing usable decodes. Every step is bounded (PREVIEW_STAGE between two codings), so a
    preview costs the same however far the body expands."""
    codings = [token.strip() for token in encoding.split(",") if token.strip() not in ("", "identity")]
    if len(codings) > 2:
        return None
    data = sample
    for index, coding in enumerate(reversed(codings)):
        data = decode_prefix(coding, data, BODY_LIMIT + 1 if index == len(codings) - 1 else PREVIEW_STAGE)
        if not data:
            return None
    return data


def describe_body(headers, raw, streaming=False):
    """A preview of at most BODY_LIMIT bytes of text. `streaming`: `raw` is the start of a body still
    arriving, so the preview is truncated, its size is the declared length if any, it carries the full
    Content-Type (the response event that would carry it may never come), its codings are undone as far
    as they go, and it never attests the body for replay."""
    types = body_content_types(headers)
    content_type = safe_text(types[-1], 384) if types else ""
    mime = content_type.split(";", 1)[0].strip().lower()
    result = {"mime": mime} if mime else {}
    # Header capture keeps a bounded prefix and can leave out the last declaration.
    if len(types) > 1 or (streaming and content_type):
        result["contentType"] = content_type
    length = headers.get("content-length", "")
    declared = int(length) if length.isascii() and length.isdecimal() and len(length) <= 18 else None
    if raw is None:
        if declared is not None:
            result["byteCount"] = declared
        return dict(result, kind="unavailable")
    if not raw:
        return dict(result, kind="empty", byteCount=0)
    size = {"byteCount": declared} if declared is not None else {}
    if not streaming:
        size = {"byteCount": len(raw)}

    encoding = headers.get("content-encoding", "identity").lower().strip()
    sample = raw[:BODY_LIMIT + 1]
    truncated = streaming or len(raw) > BODY_LIMIT
    if streaming:
        sample = preview_decode(sample, encoding)
        if sample is None:
            return dict(result, kind="unavailable", **size)
    elif encoding in ("gzip", "x-gzip", "deflate"):
        try:
            decoder = zlib.decompressobj(zlib.MAX_WBITS if encoding == "deflate" else 31)
            sample = decoder.decompress(sample, BODY_LIMIT + 1)
        except zlib.error:
            return dict(result, kind="unavailable", **size)
        if decoder.unused_data:
            return dict(result, kind="unavailable", **size)
        truncated = truncated or not decoder.eof or len(sample) > BODY_LIMIT
    elif encoding in ("br", "zstd"):
        decoded = decode_whole(encoding, sample, BODY_LIMIT + 1)
        if decoded is None or not (decoded[0] or decoded[1]):
            return dict(result, kind="unavailable", **size)
        sample, complete = decoded
        truncated = truncated or not complete or len(sample) > BODY_LIMIT
    elif encoding not in ("", "identity"):
        return dict(result, kind="unavailable", **size)

    is_text = (not mime or mime.startswith("text/") or mime.endswith(("+json", "+xml"))
               or mime in ("application/json", "application/graphql", "application/edn", "application/xml", "application/javascript",
                           "application/x-www-form-urlencoded")
               # Streams of JSON lines are text too, as the app reads complete bodies.
               or (streaming and mime == "application/x-ndjson"))
    if is_text:
        media = Message()
        media["Content-Type"] = content_type
        codec = media.get_content_charset("utf-8")
        if codec not in ("utf-8", "utf8", "ascii", "us-ascii", "iso-8859-1", "latin-1", "windows-1252", "utf-16"):
            return dict(result, kind="unavailable", **size)
        try:
            text = sample[:BODY_LIMIT].decode(codec)
        except UnicodeDecodeError as error:
            if not truncated or error.end != min(len(sample), BODY_LIMIT):
                return dict(result, kind="binary", **size)
            text = sample[:error.start].decode(codec)
        encoded = text.encode("utf-8")
        if len(encoded) > BODY_LIMIT:
            text = encoded[:BODY_LIMIT].decode("utf-8", "ignore")
            truncated = True
        if mime or not any(ord(c) < 32 and c not in "\r\n\t" for c in text):
            return dict(result, kind="text", text=text, truncated=truncated, **size,
                        replayUTF8=(not truncated and encoding in ("", "identity")
                                    and codec in ("utf-8", "utf8", "ascii", "us-ascii")
                                    and text.encode("utf-8") == raw))
    return dict(result, kind="binary", **size)

#!/usr/bin/env python3
"""Generate or check the Map Local response fixtures in a scratch directory."""

import argparse
import base64
import gzip
import hashlib
import json
from pathlib import Path
import zlib


MIB = 1 << 20
EDIT_LIMIT = 4 * MIB
BODY_LIMIT = 16 * MIB
TEXT = "Parcel café 📦\n".encode()
BINARY = b"\x00\xffParcel\x80\r\n"
UNDECODABLE = {"corrupt", "truncated", "unsupported"}


def repeated(pattern, size):
    count, tail = divmod(size, len(pattern))
    return pattern * count + pattern[:tail]


def noise(label, size):
    return hashlib.shake_256(f"mitten-large-mock-v1/{label}".encode("ascii")).digest(size)


def cases():
    copies, padding = divmod(EDIT_LIMIT, len(TEXT))
    text = TEXT * copies + b" " * padding
    yield "empty", None, "editable", b""
    yield "text-below-edit-limit", "gzip", "editable", base64.b85encode(
        noise("text", (EDIT_LIMIT * 4 + 4) // 5))[:EDIT_LIMIT - 1]
    yield "text-at-edit-limit", "gzip", "editable", text
    yield "text-over-edit-limit", "gzip", "readOnly", text + b"!"
    yield "binary-below-body-limit", None, "readOnly", noise("binary-below", BODY_LIMIT - 1)
    yield "binary-at-body-limit", "gzip", "readOnly", noise("binary-at", BODY_LIMIT)
    yield "binary-over-body-limit", "gzip", "tooLarge", repeated(BINARY, BODY_LIMIT + 1)
    yield "stacked-text", "gzip, deflate", "editable", TEXT * 64
    yield "bad-gzip-crc", "gzip", "corrupt", TEXT * 64
    yield "truncated-gzip", "gzip", "truncated", TEXT * 64
    yield "unsupported-coding", "fixture-unknown", "unsupported", BINARY


def encoded(decoded, coding, outcome):
    if coding in (None, "fixture-unknown"):
        return decoded
    # mtime=0 and the fixed gzip OS byte keep file metadata out of the fixture.
    # zlib determines the choice of DEFLATE blocks.
    wire = gzip.compress(decoded, compresslevel=6, mtime=0)
    wire = wire[:9] + b"\xff" + wire[10:]
    if outcome == "corrupt":
        return wire[:-8] + bytes([wire[-8] ^ 1]) + wire[-7:]
    if outcome == "truncated":
        return wire[:-4]
    return zlib.compress(wire, level=6) if coding == "gzip, deflate" else wire


def decoded_outcome(wire, coding):
    for token in reversed(coding.split(", ") if coding else []):
        if token not in ("gzip", "deflate"):
            return "unsupported", None
        inflater = zlib.decompressobj(31 if token == "gzip" else 15)
        try:
            wire = inflater.decompress(wire, BODY_LIMIT + 2)
        except zlib.error:
            return "corrupt", None
        if inflater.unconsumed_tail or inflater.unused_data:
            return "corrupt", None
        if not inflater.eof:
            return "truncated", None
    if len(wire) > BODY_LIMIT:
        return "tooLarge", wire
    try:
        if len(wire) <= EDIT_LIMIT:
            wire.decode("utf-8")
            return "editable", wire
    except UnicodeDecodeError:
        pass
    return "readOnly", wire


def digest(data):
    return {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}


def metadata(name, coding, outcome, wire, decoded):
    return {
        "file": f"{name}.body",
        "marker": f"mitten-large-mock-v1-{name}",
        "contentEncoding": coding,
        "contentType": "application/octet-stream" if name.startswith("binary-") or outcome == "unsupported"
        else "text/plain; charset=utf-8",
        "expected": outcome,
        "wire": digest(wire),
        "decoded": digest(decoded) if decoded is not None else None,
    }


def generate(root):
    root.mkdir()
    records = {}
    for name, coding, outcome, decoded in cases():
        wire = encoded(decoded, coding, outcome)
        expected = None if outcome in UNDECODABLE else decoded
        record = metadata(name, coding, outcome, wire, expected)
        (root / record["file"]).write_bytes(wire)
        records[name] = record
    (root / "manifest.json").write_text(json.dumps({"version": 1, "cases": records}, indent=2) + "\n",
                                        encoding="utf-8")


def check(root):
    manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
    if not isinstance(manifest, dict) or not isinstance(manifest.get("cases"), dict):
        raise ValueError("manifest must contain a cases object")
    records = {}
    for name, coding, outcome, expected in cases():
        wire = (root / f"{name}.body").read_bytes()
        actual_outcome, decoded = decoded_outcome(wire, coding)
        if outcome in UNDECODABLE:
            if wire != encoded(expected, coding, outcome):
                raise ValueError(f"{name}: wire bytes do not match the fixture catalog")
            expected = None
        if actual_outcome != outcome or decoded != expected:
            raise ValueError(f"{name}: expected {outcome} and matching bytes, got {actual_outcome}")
        records[name] = metadata(name, coding, outcome, wire, decoded)
        if manifest["cases"].get(name) != records[name]:
            raise ValueError(f"{name}: manifest does not match the file or fixture catalog")
    if manifest != {"version": 1, "cases": records}:
        raise ValueError("manifest schema or case list does not match the fixture catalog")
    print(f"Verified hashes, lengths, markers and outcomes for {len(records)} fixtures")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("generate", "check"))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "generate":
            generate(args.directory)
        check(args.directory)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()

"""The engine-side half of the large mock body checks.

Tests/mock_origin.py's hook script loads this file with runpy inside the pinned mitmdump, so it
imports only the standard library.
"""
import json
import os


def mock_test_run(bridge, addon, root, directory):
    """Prepare private publication files in the pinned engine's Python. Only the harness
    writes these files. setRules still uses the production admission and transport."""
    bridge.open_mock_bodies(str(directory), directory.name, bytes(32))
    assert bridge.mock_body_input is not None
    for record in json.loads((root / "file-plan.json").read_text()):
        reference = record["bodyFile"]
        salt = os.urandom(32)
        header = addon["body_header"](salt)
        cipher = addon["body_cipher"](bridge.mock_body_input.key, salt, reference["name"])
        path = directory / reference["name"]
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_EXCL | os.O_CREAT, 0o600), "wb") as destination:
            destination.write(header)
            with (root / (record["case"] + ".decoded")).open("rb") as source:
                for offset in range(0, reference["bytes"], addon["CHUNK_SIZE"]):
                    chunk = source.read(addon["CHUNK_SIZE"])
                    nonce = addon["chunk_nonce"](offset // addon["CHUNK_SIZE"],
                                                 offset + len(chunk) == reference["bytes"])
                    destination.write(cipher.encrypt(nonce, chunk, header))

    def commands():
        path = root / "file-command"
        if path.exists():
            line = path.read_bytes()
            path.unlink()
            request = json.loads(line)
            if request["type"] == "probe":
                with bridge.spool.lock:
                    queued = bridge.spool.queued
                bridge.send("budget", id=request["id"], bytes=bridge.mock_reply_bytes, queued=queued)
            else:
                bridge.handle_command(line)
        bridge.loop.call_later(.01, commands)

    commands()

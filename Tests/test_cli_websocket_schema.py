"""The ws commands use a different record shape from HTTP inspection."""
import json
from pathlib import Path
import unittest

try:
    from jsonschema import Draft202012Validator
except ImportError:
    Draft202012Validator = None


@unittest.skipUnless(Draft202012Validator, "optional JSON Schema dependencies")
class WebSocketSchemaTests(unittest.TestCase):
    def test_reply_watch_array_and_line(self):
        path = Path(__file__).resolve().parents[1] / "docs/cli-websocket-output-v1.schema.json"
        schema = json.loads(path.read_text())
        Draft202012Validator.check_schema(schema)
        validator = Draft202012Validator(schema)
        scope = dict(host="api_gateway", saved=False, expiresIn=269,
                     permissions=dict(payloads=True, send=True, breakpoints=True))
        connection = dict(id="72DF30EB-0067-450D-AC09-AFFB709C81A0", state="open", opened=42,
                          secure=False, retained=0, omitted=0)
        ready = dict(version=1, scope=scope, connections=[connection], messages=[], cursor=0, more=False, gap=False)
        message = dict(sequence=1, timestamp=43, direction="received", kind="text",
                       byteCount=7, truncated=False, text="\ufeffping")
        page = dict(ready, connections=[dict(connection, retained=1)], messages=[message], cursor=1)
        validator.validate(ready)
        validator.validate(page)
        validator.validate([ready, page])
        validator.validate(dict(ready, connections=[dict(connection, breakpoint="held", held=message, expires=73)]))
        validator.validate(dict(ready, connections=[], result="sent"))
        for invalid in [dict(page, messages=[dict(message, base64="AAAA")]),
                        dict(page, messages=[dict(message, direction="both")]),
                        dict(ready, result="unknown"), [ready, {}],
                        dict(version=1, scope=scope, rows=[], truncated=False)]:
            self.assertFalse(validator.is_valid(invalid))

#!/usr/bin/env python3
"""Write only a scratch copy of the Local Project addon and the engine modules beside it."""

import argparse
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def stage(source, destination, native_limit=None, trace=None, small_send_buffer=False):
    source = source.resolve(strict=True)
    destination = destination.resolve()
    if destination == source or not destination.is_relative_to(Path("/private/tmp")):
        raise ValueError("stage the addon in a disposable directory under /private/tmp")
    # The entry imports its sibling modules from its own folder, so they are staged beside it.
    files = {destination: source.read_text()}
    for sibling in sorted(source.parent.glob("mitten_*.py")):
        if sibling != source:
            files[destination.parent / sibling.name] = sibling.read_text()
    # The fragment runs in the entry, which no longer imports everything the fixture bridge uses.
    fragment = "import json\nimport socket\nimport time\n\n" + (HERE / "fixture_addon.py").read_text()
    if native_limit is not None:
        if trace is None or not trace.resolve().is_relative_to(Path("/private/tmp")):
            raise ValueError("a native fixture needs a disposable trace path under /private/tmp")
        fragment = (f'os.environ["MITTEN_FIXTURE_UPLOAD_LIMIT"] = {str(native_limit)!r}\n'
                    f'os.environ["MITTEN_FIXTURE_UPLOAD_TRACE"] = {str(trace.resolve())!r}\n\n' + fragment)
        if small_send_buffer:
            fragment = 'os.environ["MITTEN_FIXTURE_SMALL_SEND_BUFFER"] = "1"\n' + fragment
    substitutions = {
        'or streaming_threshold is not None and streaming_threshold < self.REQUEST_BODY_LIMIT':
            'or streaming_threshold != 64 * 1024',
        'r"[1-9][0-9]{0,4}"': 'r"[1-9][0-9]{0,6}"',
        'if "MITTEN_PROJECT_CONFIG" in os.environ:\n    bridge = LocalProjectBridge()':
            fragment +
            '\n\nif "MITTEN_PROJECT_CONFIG" in os.environ:\n'
            '    bridge = UploadSizeFixtureBridge() if os.environ.get("MITTEN_FIXTURE_UPLOAD_TRACE") else LocalProjectBridge()',
    }
    for before, after in substitutions.items():
        holders = [path for path, text in files.items() if before in text]
        if len(holders) != 1 or files[holders[0]].count(before) != 1:
            raise ValueError(f"pinned bridge source changed at {before!r}")
        files[holders[0]] = files[holders[0]].replace(before, after)
    for path, text in files.items():
        path.write_text(text)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--source", type=Path, default=ROOT / "Engine" / "mitten_events.py")
    parser.add_argument("--native-limit", type=int)
    parser.add_argument("--trace", type=Path)
    parser.add_argument("--small-send-buffer", action="store_true")
    args = parser.parse_args()
    stage(args.source, args.destination, args.native_limit, args.trace, args.small_send_buffer)

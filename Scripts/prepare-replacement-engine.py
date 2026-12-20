#!/usr/bin/env python3
"""Equip an explicitly chosen rebuilt mitmproxy.app with Mitten's host launcher."""
import argparse
import hashlib
import json
from pathlib import Path
import shlex
import shutil
import subprocess

# The host launcher must speak the flow handshake and recognize Mitten's signed provider.
LAUNCHER_PROTOCOL = 2
EXTENSION = 'com.hedworth.Mitten.NetworkExtension'


def prepare(host, engine):
    host, engine = host.resolve(), engine.resolve()
    if host == engine or host in engine.parents:
        raise ValueError('Choose a separate rebuilt engine app, not the installed runtime')
    subprocess.run(['codesign', '--verify', '--deep', '--strict', '-R',
                    '=identifier "com.hedworth.Mitten" and anchor apple generic and certificate leaf[subject.OU] = "HD342US4ZN"'
                    ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists',
                    str(host)], check=True)
    relative = 'Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so'
    source = host / 'Contents/Helpers/mitmproxy.app' / relative
    target = engine / relative
    if not target.is_file() or not (engine / 'Contents/MacOS/mitmdump').is_file():
        raise ValueError('Expected a rebuilt macOS mitmproxy.app with mitmproxy_rs 0.12.16')
    # The receipt vouches for the host's own recorded module: check its protocol and digest before copying.
    try:
        recorded = json.loads((host / 'Contents/Resources/CaptureRuntime/single-app.json').read_text())
    except (OSError, ValueError):
        raise ValueError('The Mitten app does not record its launcher module (single-app.json)') from None
    module = source.read_bytes()
    if (not isinstance(recorded, dict) or recorded.get('launcher_protocol') != LAUNCHER_PROTOCOL
            or recorded.get('extension_identifier') != EXTENSION
            or recorded.get('module_sha256') != hashlib.sha256(module).hexdigest()):
        raise ValueError('This Mitten app does not carry a compatible launcher module for ' + EXTENSION)
    shutil.copyfile(source, target)
    subprocess.run(['codesign', '--force', '--sign', '-', str(target)], check=True)
    receipt = engine / 'Contents/Resources/mitten-launcher.json'
    receipt.parent.mkdir(parents=True, exist_ok=True)
    receipt.write_text(json.dumps(dict(launcher_protocol=LAUNCHER_PROTOCOL,
                                      extension_identifier=EXTENSION,
                                      module_sha256=hashlib.sha256(target.read_bytes()).hexdigest())) + '\n')
    subprocess.run(['codesign', '--force', '--sign', '-', '--preserve-metadata=entitlements', str(engine)], check=True)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(engine)], check=True)
    # Mitten reads MITTEN_MITMDUMP when it opens. It has no menu command for choosing an engine.
    print('Quit Mitten, then open it with this engine:')
    print(shlex.join(['open', '--env', f'MITTEN_MITMDUMP={engine / "Contents/MacOS/mitmdump"}', str(host)]))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('engine_app', type=Path)
    parser.add_argument('--host-app', type=Path, default=Path('/Applications/Mitten.app'))
    args = parser.parse_args()
    prepare(args.host_app, args.engine_app)

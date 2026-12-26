"""Identities, the launcher protocol and the runtime pin that the release scripts share.

The scripts run from a checkout, where Python puts Scripts/ on the import path. The copy of
prepare-replacement-engine.py that ships inside the app stands alone and keeps its own values;
Tests/test_release_common.py checks that they agree with these.
"""
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent
TEAM = 'HD342US4ZN'
HOST = 'com.hedworth.Mitten'
EXTENSION = HOST + '.NetworkExtension'
PROVIDER = f'Contents/Library/SystemExtensions/{EXTENSION}.systemextension'
ENGINE = 'Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump'
EXTENSION_VERSION = '3.1'
# Never reuse a provider build number when the provider changes.
EXTENSION_BUILD = 15
EXTENSION_DISPLAY_NAME = 'Mitten Network Extension'
APP_PROXY_CLASS = EXTENSION.replace('.', '_') + '.TransparentProxyProvider'
DEVELOPER_ID_LEAF = 'certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
# The launcher module's flow handshake. The provider identity is checked separately.
LAUNCHER_PROTOCOL = 2
# Where the launcher module sits inside a mitmproxy.app.
LAUNCHER_MODULE = 'Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so'
RUNTIME_LOCK = json.loads((ROOT / 'Engine/Runtime/runtime.lock.json').read_text())


def host_requirement(identifier=HOST):
    """The code requirement for one of Mitten's bundles, signed by its team."""
    return f'identifier "{identifier}" and anchor apple generic and certificate leaf[subject.OU] = "{TEAM}"'


def developer_id_requirement(identifier=HOST):
    return host_requirement(identifier) + ' and ' + DEVELOPER_ID_LEAF


def run(*args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, **kwargs)

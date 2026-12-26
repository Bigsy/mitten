"""Offline app fixture: checked-in materials with synthetic module and provider bytes.

The provider hash substitution is explicit and local to the context. Real reviewed
hashes are checked separately against assembled resources in verification.
"""
from contextlib import contextmanager
import hashlib
import json
import plistlib
import shutil
from unittest.mock import patch


@contextmanager
def assembled_app(signer, root):
    app = root / 'Mitten.app'
    runtime = app / 'Contents/Resources/CaptureRuntime'
    runtime.mkdir(parents=True)
    for name, relative in signer.RUNTIME_MATERIALS.items():
        shutil.copyfile(signer.ROOT / relative, runtime / name)
    for name, source in signer.NOTICES.items():
        shutil.copyfile(source, runtime.parent / name)
    module = app / 'Contents/Helpers/mitmproxy.app' / signer.LAUNCHER_MODULE
    module.parent.mkdir(parents=True)
    module.write_bytes(b'synthetic launcher module')
    lock = json.loads((runtime / 'runtime.lock.json').read_bytes())
    (runtime / 'single-app.json').write_text(json.dumps(dict(
        launcher_protocol=signer.LAUNCHER_PROTOCOL, architecture='arm64',
        extension_identifier=signer.EXTENSION, extension_build=signer.EXTENSION_BUILD,
        mitmproxy_rs_commit=lock['mitmproxy_rs_commit'],
        module_sha256=hashlib.sha256(module.read_bytes()).hexdigest())))
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier=signer.HOST, CFBundleShortVersionString='0.1.1', CFBundleVersion='4')))
    sparkle = app / 'Contents/Frameworks/Sparkle.framework/Versions/B'
    for bundle in ('XPCServices/Installer.xpc', 'XPCServices/Downloader.xpc', 'Updater.app'):
        (sparkle / bundle).mkdir(parents=True)
    for binary in ('Sparkle', 'Autoupdate'):
        (sparkle / binary).touch(mode=0o755)
    extension = app / signer.PROVIDER / 'Contents'
    executable = extension / 'MacOS' / signer.EXTENSION
    executable.parent.mkdir(parents=True)
    executable.touch(mode=0o755)
    (extension / 'Info.plist').write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier=signer.EXTENSION, CFBundleExecutable=signer.EXTENSION,
        CFBundleDisplayName=signer.EXTENSION_DISPLAY_NAME, CFBundleVersion=str(signer.EXTENSION_BUILD),
        CFBundleShortVersionString=signer.EXTENSION_VERSION,
        NetworkExtension={'NEProviderClasses': {'com.apple.networkextension.app-proxy': signer.APP_PROXY_CLASS}})))
    engine = app / 'Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump'
    engine.parent.mkdir()
    engine.write_bytes(b'synthetic mitmdump')
    engine.chmod(0o755)
    (runtime / 'embedded-engine.json').write_text(json.dumps(dict(
        mitmproxy=lock['mitmproxy'], sha256=hashlib.sha256(engine.read_bytes()).hexdigest())))
    fixtures = {
        'mitmproxy_rs-Cargo.lock': b'version = 4\n# Synthetic Cargo lock; not an upstream source fixture.\n',
        'SwiftProtobuf-Package.resolved': b'{"pins": [], "version": 2}\n',
        'mitmproxy_rs-LICENSE.txt': b'Synthetic provider license fixture\n',
    }
    for name, contents in fixtures.items():
        (runtime / name).write_bytes(contents)
    for name in signer.RUST_COMPILER_NOTICES:
        path = runtime / name
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(b'Synthetic compiler notice fixture\n')
    with patch.object(signer, 'REVIEWED_PROVIDER_FILES', {
            name: hashlib.sha256(contents).hexdigest() for name, contents in fixtures.items()}):
        yield app

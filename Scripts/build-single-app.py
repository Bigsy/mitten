#!/usr/bin/env python3
"""Build the Apple Silicon host, guarded extension and pinned host launcher."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import platform
import shutil
import subprocess

from release_common import (
    EXTENSION, EXTENSION_BUILD, EXTENSION_DISPLAY_NAME, EXTENSION_VERSION, LAUNCHER_MODULE,
    LAUNCHER_PROTOCOL, ROOT, RUNTIME_LOCK, run,
)

PIN = RUNTIME_LOCK['mitmproxy_rs_commit']
UPSTREAM_URL = 'https://github.com/mitmproxy/mitmproxy_rs.git'
# Applied in this order. flow-status.patch carries the IPC sources the guarded provider uses.
PATCHES = ('guarded-capture.patch', 'host-launcher.patch', 'flow-status.patch')
def build(upstream, output):
    if platform.machine() != 'arm64':
        raise ValueError('The single-app installer currently builds on Apple Silicon only.')
    output.mkdir(parents=True, exist_ok=False)
    if upstream is None:
        upstream = output / 'upstream.git'
        run('git', 'init', '--bare', '-q', upstream)
        run('git', '-C', upstream, 'fetch', '--depth=1', '--no-tags', UPSTREAM_URL, PIN)
    source = output / 'source'
    source.mkdir()
    archive = output / 'source.tar'
    run('git', '-C', upstream, 'archive', PIN, '-o', archive)
    run('tar', '-xf', archive, '-C', source)
    # Isolate git apply from a surrounding workspace repository. Otherwise Git
    # can silently skip patches beneath an ignored build directory.
    run('git', 'init', '-q', source)
    for name in PATCHES:
        run('git', '-C', source, 'apply', ROOT / 'Engine/Redirector' / name)
    extension_project = source / 'mitmproxy-macos/redirector/macos-redirector.xcodeproj'
    scheme = extension_project / 'xcshareddata/xcschemes/macos-redirector.xcscheme'
    if 'PostActions' in scheme.read_text() or 'shellScript =' in (extension_project / 'project.pbxproj').read_text():
        raise ValueError('Refusing an upstream build with installation scripts.')
    run('xcodebuild', '-project', extension_project, '-scheme', 'macos-redirector',
        '-configuration', 'Release', '-derivedDataPath', output / 'ExtensionBuild',
        '-destination', 'generic/platform=macOS', '-disableAutomaticPackageResolution',
        'ARCHS=arm64', 'CODE_SIGNING_ALLOWED=NO', 'build')
    environment = dict(os.environ, MACOSX_DEPLOYMENT_TARGET='15.0', PYO3_NO_PYTHON='1')
    run('cargo', 'build', '--manifest-path', source / 'Cargo.toml', '--locked', '--release',
        '-p', 'mitmproxy_rs', '--features', 'pyo3/extension-module', env=environment, cwd=source)
    test(source, output, environment)
    run('xcodebuild', '-project', ROOT / 'Mitten.xcodeproj', '-scheme', 'Mitten',
        '-configuration', 'Release', '-derivedDataPath', output / 'HostBuild',
        '-destination', 'generic/platform=macOS', 'ARCHS=arm64', 'CODE_SIGNING_ALLOWED=NO',
        'build')
    app = output / 'Mitten.app'
    run('ditto', output / 'HostBuild/Build/Products/Release/Mitten.app', app)
    assemble(app, source, output / 'ExtensionBuild/Build/Products/Release')
    print(app)


def test(source, output, environment):
    """Run the patched layers' own tests, which the Debug runtime used by make test cannot."""
    tests = source / 'mitmproxy-macos/redirector'
    products = output / 'ExtensionBuild/Build/Products/Release'
    ipc_test = output / 'IpcReceiveTests'
    sdk = subprocess.check_output(['xcodebuild', '-version', '-sdk', 'macosx', 'Path'], text=True).strip()
    run('swiftc', '-sdk', sdk, '-swift-version', '5', '-target', 'arm64-apple-macos15.0', '-I', products,
        tests / 'network-extension-tests/IpcReceiveTests.swift', tests / 'ipc/utils.swift',
        tests / 'ipc/mitmproxy_ipc.pb.swift', products / 'SwiftProtobuf.o', '-o', ipc_test)
    # Run the connection task over Unix sockets, including the production Swift reader.
    run('cargo', 'test', '--manifest-path', source / 'Cargo.toml', '--locked', '-p', 'mitmproxy', '--lib',
        'packet_sources::macos', env=dict(environment, MITTEN_IPC_RECEIVE_TESTS=str(ipc_test)), cwd=source)
    # The provider's policy and status types, with Mitten's shared identity vectors.
    binary = output / 'CapturePolicyTests'
    run('swiftc', '-swift-version', '5', '-O', tests / 'network-extension/CapturePolicy.swift',
        tests / 'network-extension-tests/CapturePolicyTests.swift', '-o', binary)
    run(binary, ROOT / 'Tests/Vectors/identity.json')


def assemble(app, source, extension_products):
    extension = app / f'Contents/Library/SystemExtensions/{EXTENSION}.systemextension'
    extension.parent.mkdir(parents=True, exist_ok=True)
    run('ditto', extension_products / extension.name, extension)
    info_path = extension / 'Contents/Info.plist'
    info = plistlib.loads(info_path.read_bytes())
    info.update(CFBundleVersion=str(EXTENSION_BUILD), CFBundleShortVersionString=EXTENSION_VERSION,
                CFBundleDisplayName=EXTENSION_DISPLAY_NAME,
                NSSystemExtensionUsageDescription="Show your apps' web traffic in Mitten.")
    info_path.write_bytes(plistlib.dumps(info))
    runtime = app / 'Contents/Helpers/mitmproxy.app'
    module = runtime / LAUNCHER_MODULE
    shutil.copyfile(source / 'target/release/libmitmproxy_rs.dylib', module)
    # Keep the upstream engine and dependency signatures. Only the changed module
    # and enclosing runtime resource seal need signing again at release time.
    notices = app / 'Contents/Resources/CaptureRuntime'
    shutil.copyfile(ROOT / 'Scripts/prepare-replacement-engine.py', notices / 'prepare-replacement-engine.py')
    shutil.copyfile(source / 'LICENSE', notices / 'mitmproxy_rs-LICENSE.txt')
    for name in PATCHES:
        shutil.copyfile(ROOT / 'Engine/Redirector' / name, notices / name)
    shutil.copyfile(source / 'Cargo.lock', notices / 'mitmproxy_rs-Cargo.lock')
    shutil.copyfile(source / 'mitmproxy-macos/redirector/macos-redirector.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved',
                    notices / 'SwiftProtobuf-Package.resolved')
    sysroot = Path(subprocess.check_output(['rustc', '--print', 'sysroot'], text=True).strip())
    rust_notices = notices / 'RustCompiler'
    rust_notices.mkdir(exist_ok=True)
    for name in ('COPYRIGHT', 'LICENSE-MIT', 'LICENSE-APACHE'):
        candidates = (sysroot / name, sysroot / 'share/doc/rust' / name)
        license_path = next((path for path in candidates if path.is_file()), None)
        if license_path is None:
            raise ValueError('Install Rust compiler license notices before distributing: ' + name)
        shutil.copyfile(license_path, rust_notices / name)
    manifest = dict(mitmproxy_rs_commit=PIN, architecture='arm64', deployment_target='15.0',
                    launcher_protocol=LAUNCHER_PROTOCOL, extension_identifier=EXTENSION, extension_build=EXTENSION_BUILD,
                    module_sha256=hashlib.sha256(module.read_bytes()).hexdigest(),
                    rustc=subprocess.check_output(['rustc', '--version'], text=True).strip())
    (notices / 'single-app.json').write_text(json.dumps(manifest, indent=2) + '\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream', type=Path, help='Local mitmproxy_rs checkout containing the pinned commit')
    parser.add_argument('--output', required=True, type=Path, help='New build directory')
    args = parser.parse_args()
    build(args.upstream.resolve() if args.upstream else None, args.output.resolve())

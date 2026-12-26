#!/usr/bin/env python3
"""Sign a built Mitten app and prepare an Xcode archive for notarization."""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile

from release_common import (
    APP_PROXY_CLASS, ENGINE, EXTENSION, EXTENSION_BUILD, EXTENSION_DISPLAY_NAME, EXTENSION_VERSION, HOST,
    LAUNCHER_MODULE, LAUNCHER_PROTOCOL, PROVIDER, ROOT, RUNTIME_LOCK, TEAM, developer_id_requirement, run,
)

APP_PROXY_ENTITLEMENT = 'app-proxy-provider-systemextension'
SPARKLE_FRAMEWORK = 'Contents/Frameworks/Sparkle.framework'
SPARKLE_HELPERS = (
    'Versions/B/XPCServices/Installer.xpc',
    'Versions/B/XPCServices/Downloader.xpc',
    'Versions/B/Autoupdate',
    'Versions/B/Updater.app',
)

# Third-party notices the app ships beside the runtime's (Contents/Resources/CaptureRuntime).
NOTICES = {
    'zstd-LICENSE.txt': ROOT / 'Mitten/Vendor/zstd/zstd-LICENSE.txt',
    'Sparkle-LICENSE.txt': ROOT / 'Mitten/Vendor/Sparkle-LICENSE.txt',
}
# These are distributed instructions and sources for replacing the engine, not
# merely labels. flow-status.patch includes the provider's IPC and test sources.
RUNTIME_MATERIALS = {
    **{name: 'Engine/Runtime/' + name for name in (
        'README.md', 'runtime.lock.json', 'notice-sources.json', 'THIRD-PARTY-NOTICES.txt')},
    **{name: 'Engine/Redirector/' + name for name in (
        'guarded-capture.patch', 'host-launcher.patch', 'flow-status.patch')},
    'prepare-replacement-engine.py': 'Scripts/prepare-replacement-engine.py',
}

# Reviewed against this provider source pin, including *all* Git dependencies in
# Cargo.lock and Package.resolved. Python 3.9 has no TOML parser: fail closed on
# any lock/pin change rather than attempting a partial Cargo parser. On updates,
# review both complete locks and the provider license, update these hashes AND
# the Git notice identities, and regenerate the inventory/notices.
REVIEWED_PROVIDER_PIN = '029c0b30bcd4d27875eeaa6c08f54dc1c919fc01'
REVIEWED_PROVIDER_FILES = {
    'mitmproxy_rs-Cargo.lock': '95765339f00b17f476ab087be6bbe898a7ba961f7357d50cdea70d098ff7bd14',
    'SwiftProtobuf-Package.resolved': '256ba848144ec15a5f5372662a08b42d4448e887d52c21c7e996e2f959725949',
    'mitmproxy_rs-LICENSE.txt': 'fb21d4527ce8b8bb01ece568a4b446cb3b547ae61e24764adb2be9a3d18bb5c7',
}
# Compiler notice text varies with the build's toolchain. Require the packaged
# files without claiming provenance or pinning one compiler's notice contents.
RUST_COMPILER_NOTICES = tuple('RustCompiler/' + name for name in ('COPYRIGHT', 'LICENSE-MIT', 'LICENSE-APACHE'))
REVIEWED_GIT_NOTICES = (
    ('swift-protobuf', '1.22.1',
     'https://codeload.github.com/apple/swift-protobuf/tar.gz/ce20dc083ee485524b802669890291c0d8090170',
     'swift-protobuf-ce20dc083ee485524b802669890291c0d8090170/LICENSE.txt'),
)


def utc_now():
    """The current UTC time without a zone, as plistlib reads and writes dates."""
    return datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)


def verified_profile(profile_bytes):
    # Use only Apple's roots from the immutable system keychain. The CMS's own
    # embedded root and self-asserted TeamIdentifier cannot grant authorization.
    with tempfile.TemporaryDirectory(prefix='mitten-profile-') as temporary:
        root = Path(temporary)
        source, anchors, signer = (root / name for name in ('profile', 'roots.pem', 'signer.pem'))
        source.write_bytes(profile_bytes)
        anchors.write_bytes(subprocess.check_output([
            'security', 'find-certificate', '-a', '-c', 'Apple Root CA', '-p',
            '/System/Library/Keychains/SystemRootCertificates.keychain']))
        decoded = run('openssl', 'cms', '-verify', '-inform', 'DER', '-in', source,
                      '-CAfile', anchors, '-no-CApath', '-no-CAstore', '-purpose', 'any', '-binary',
                      '-signer', signer, capture_output=True).stdout
        if signer.read_bytes().count(b'-----BEGIN CERTIFICATE-----') != 1:
            raise ValueError('Profile must have one Apple provisioning signer')
        certificate = run('openssl', 'x509', '-in', signer, '-text', '-noout',
                          capture_output=True, text=True).stdout
        if not re.search(r'^\s+1\.2\.840\.113635\.100\.4\.11:\s*$', certificate, re.MULTILINE):
            raise ValueError('Profile signer is not authorized for Mac provisioning')
        return plistlib.loads(decoded)


def check_notices(app):
    """Validate distributed notices and their reviewed dependency inputs offline."""
    for name, source in NOTICES.items():
        path = app / 'Contents/Resources' / name
        if not path.is_file() or path.read_bytes() != source.read_bytes():
            raise ValueError('The app is missing the third-party notice ' + name +
                             ' or it differs from source. Rebuild the app before signing.')
    runtime = app / 'Contents/Resources/CaptureRuntime'
    for name, relative in RUNTIME_MATERIALS.items():
        path, source = runtime / name, ROOT / relative
        if not path.is_file() or path.read_bytes() != source.read_bytes():
            raise ValueError('CaptureRuntime/' + name + ' is missing or differs from ' + relative +
                             '. Rebuild the app before signing.')
    lock = json.loads((runtime / 'runtime.lock.json').read_bytes())
    if lock.get('mitmproxy_rs_commit') != REVIEWED_PROVIDER_PIN:
        raise ValueError('Provider pin has no reviewed Git dependency notices. Review Cargo.lock and '
                         'Package.resolved, update the signing notice guard and regenerate notices.')
    for name, expected in REVIEWED_PROVIDER_FILES.items():
        path = runtime / name
        if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError('CaptureRuntime/' + name + ' is missing or changed from the reviewed provider pin. '
                             'Rebuild the app; for a pin update, review Git dependencies and the provider license '
                             'and update the signing notice guard.')
    for name in RUST_COMPILER_NOTICES:
        path = runtime / name
        if not path.is_file() or not path.read_bytes().strip():
            raise ValueError('CaptureRuntime/' + name + ' is missing or empty. '
                             'Rebuild the app with the compiler notices before signing.')
    inventory = json.loads((runtime / 'notice-sources.json').read_bytes())
    required = (*REVIEWED_GIT_NOTICES,
                ('mitmproxy_rs-source', lock['mitmproxy_rs'],
                 'https://codeload.github.com/mitmproxy/mitmproxy_rs/tar.gz/' + REVIEWED_PROVIDER_PIN,
                 'mitmproxy_rs-' + REVIEWED_PROVIDER_PIN + '/LICENSE'))
    for name, version, url, notice in required:
        matches = [row for row in inventory if row.get('name') == name and row.get('version') == version
                   and row.get('url') == url and notice in row.get('notice_files', [])]
        if len(matches) != 1:
            raise ValueError('Notice inventory must contain one reviewed source and license for ' + name +
                             ' ' + version + ' at ' + url + '. Restore the source inventory and regenerate notices.')


def check_engine(app):
    """Match the executable and receipt that CaptureRuntime verifies before capture."""
    engine = app.resolve() / ENGINE
    receipt = app / 'Contents/Resources/CaptureRuntime/embedded-engine.json'
    try:
        record = json.loads(receipt.read_bytes())
        valid = (isinstance(record, dict) and record.get('mitmproxy') == RUNTIME_LOCK['mitmproxy']
                 and engine.is_file() and engine.resolve() == engine
                 and os.access(engine, os.X_OK)
                 and record.get('sha256') == hashlib.sha256(engine.read_bytes()).hexdigest())
    except (OSError, ValueError):
        valid = False
    if not valid:
        raise ValueError('CaptureRuntime/embedded-engine.json is missing, invalid or stale, '
                         'or mitmdump is missing or changed. Rebuild the app before signing.')


def set_provider_permissions(bundle):
    """The system installs this bundle as root. The user's engine must still verify its code."""
    executable = bundle / 'Contents/MacOS' / EXTENSION
    for path in (bundle, *bundle.rglob('*')):
        info = path.lstat()
        if stat.S_ISDIR(info.st_mode):
            path.chmod(0o755)
        elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
            path.chmod(0o755 if path == executable else 0o644)
        else:
            raise ValueError('Unexpected entry in provider bundle: ' + str(path))


def check_bundle_identities(app):
    host = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    provider = app / PROVIDER
    info = plistlib.loads((provider / 'Contents/Info.plist').read_bytes())
    if host.get('CFBundleIdentifier') != HOST or info.get('CFBundleIdentifier') != EXTENSION:
        raise ValueError('Unexpected host or provider bundle identity. Rebuild the release app before signing.')
    if (info.get('CFBundleExecutable') != EXTENSION
            or not (provider / 'Contents/MacOS' / EXTENSION).is_file()
            or info.get('CFBundleDisplayName') != EXTENSION_DISPLAY_NAME
            or info.get('CFBundleVersion') != str(EXTENSION_BUILD)
            or info.get('CFBundleShortVersionString') != EXTENSION_VERSION
            or info.get('NetworkExtension', {}).get('NEProviderClasses') != {
                'com.apple.networkextension.app-proxy': APP_PROXY_CLASS}):
        raise ValueError('The Network Extension has unexpected release metadata. Rebuild the release app before signing.')


def sign(app, output, host_profile, extension_profile):
    module = app / 'Contents/Helpers/mitmproxy.app' / LAUNCHER_MODULE
    try:
        manifest = json.loads((app / 'Contents/Resources/CaptureRuntime/single-app.json').read_bytes())
        valid = (isinstance(manifest, dict) and manifest.get('launcher_protocol') == LAUNCHER_PROTOCOL
                 and manifest.get('extension_identifier') == EXTENSION
                 and manifest.get('extension_build') == EXTENSION_BUILD
                 and manifest.get('architecture') == 'arm64'
                 and manifest.get('module_sha256') == hashlib.sha256(module.read_bytes()).hexdigest())
    except (OSError, ValueError):
        valid = False
    if not valid:
        raise ValueError('The app does not contain the recorded single-app launcher module '
                         '(single-app.json or module missing, invalid or changed). Rebuild before signing.')
    check_notices(app)
    if manifest.get('mitmproxy_rs_commit') != RUNTIME_LOCK['mitmproxy_rs_commit']:
        raise ValueError('CaptureRuntime/single-app.json is missing, invalid or stale (mitmproxy_rs_commit). '
                         'Rebuild the app from the current runtime pin before signing.')
    sparkle = app / SPARKLE_FRAMEWORK
    if sparkle.is_symlink() or not sparkle.is_dir():
        raise ValueError('Sparkle.framework must be a directory. Rebuild the app before signing.')
    framework = sparkle.resolve()
    for component in ('Versions/B/Sparkle', *SPARKLE_HELPERS):
        path = sparkle / component
        valid = path.is_dir() if component.endswith(('.app', '.xpc')) else path.is_file()
        if not valid or path.resolve() != framework / component:
            raise ValueError('Sparkle.framework is missing or has invalid ' + component +
                             '. Rebuild the app before signing.')
    check_engine(app)
    check_bundle_identities(app)
    identities = subprocess.check_output(['security', 'find-identity', '-v', '-p', 'codesigning'], text=True)
    developer_ids = set(re.findall(r'\b([0-9A-F]{40}) "Developer ID Application:', identities))
    profiles = {}
    signing = None
    for identifier, profile_path in ((HOST, host_profile), (EXTENSION, extension_profile)):
        profile_bytes = profile_path.read_bytes()
        profile = verified_profile(profile_bytes)
        allowed = profile['Entitlements']
        capabilities = allowed.get('com.apple.developer.networking.networkextension')
        if (profile['ExpirationDate'] <= utc_now()
                or profile['TeamIdentifier'] != [TEAM]
                or allowed.get('com.apple.developer.team-identifier') != TEAM
                or allowed.get('com.apple.application-identifier') != TEAM + '.' + identifier
                or not isinstance(capabilities, list) or APP_PROXY_ENTITLEMENT not in capabilities):
            raise ValueError(f'Profile does not authorize {identifier}: {profile_path}')
        if identifier == HOST and allowed.get('com.apple.developer.system-extension.install') is not True:
            raise ValueError('Host profile must permit extension installation')
        matches = {hashlib.sha1(cert).hexdigest().upper() for cert in profile['DeveloperCertificates']} & developer_ids
        if len(matches) != 1 or (signing is not None and signing not in matches):
            raise ValueError('Host and extension require the same installed Developer ID identity')
        signing = matches.pop()
        profiles[identifier] = (profile, profile_bytes)
    output.mkdir(parents=True, exist_ok=False)
    archive = output / 'Mitten.xcarchive'
    product = archive / 'Products/Applications/Mitten.app'
    product.parent.mkdir(parents=True)
    run('ditto', app, product)
    runtime = product / 'Contents/Helpers/mitmproxy.app'
    module = runtime / LAUNCHER_MODULE
    run('codesign', '--force', '--timestamp', '--options', 'runtime', '--sign', signing, module)
    # Keep the original runtime entitlements needed by the frozen Python engine.
    run('codesign', '--force', '--timestamp', '--options', 'runtime', '--preserve-metadata=entitlements',
        '--sign', signing, runtime)
    check_engine(product)
    # Signing changes the module bytes. Record their shipped digest before sealing the host's resources.
    receipt = product / 'Contents/Resources/CaptureRuntime/single-app.json'
    manifest['module_sha256'] = hashlib.sha256(module.read_bytes()).hexdigest()
    receipt.write_text(json.dumps(manifest, indent=2) + '\n')
    # Sign the updater's nested code before sealing the framework and host app.
    sparkle = product / SPARKLE_FRAMEWORK
    for component in SPARKLE_HELPERS:
        run('codesign', '--force', '--timestamp', '--options', 'runtime', '--preserve-metadata=entitlements',
            '--sign', signing, sparkle / component)
    run('codesign', '--force', '--timestamp', '--options', 'runtime', '--sign', signing, sparkle)
    for identifier, bundle in ((EXTENSION, product / PROVIDER), (HOST, product)):
        info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
        if info['CFBundleIdentifier'] != identifier:
            raise ValueError('Unexpected bundle identity: ' + str(bundle))
        profile, profile_bytes = profiles[identifier]
        entitlements = {'com.apple.application-identifier': TEAM + '.' + identifier,
                        'com.apple.developer.team-identifier': TEAM,
                        'com.apple.developer.networking.networkextension': [APP_PROXY_ENTITLEMENT]}
        if identifier == HOST:
            entitlements['com.apple.developer.system-extension.install'] = True
        path = output / (identifier + '.entitlements')
        path.write_bytes(plistlib.dumps(entitlements))
        (bundle / 'Contents/embedded.provisionprofile').write_bytes(profile_bytes)
        run('codesign', '--force', '--timestamp', '--options', 'runtime', '--sign', signing,
            '--entitlements', path, bundle)
        if identifier == EXTENSION:
            # Include the profile and signature files created under the caller's umask.
            set_provider_permissions(bundle)
    run('codesign', '--verify', '--deep', '--strict', '-R', '=' + developer_id_requirement(HOST), product)
    run('codesign', '--verify', '--strict', '-R', '=' + developer_id_requirement(EXTENSION), product / PROVIDER)
    details = run('codesign', '-dvv', product, capture_output=True, text=True).stderr
    identity = next(line.split('=', 1)[1] for line in details.splitlines() if line.startswith('Authority=Developer ID Application:'))
    app_info = plistlib.loads((product / "Contents/Info.plist").read_bytes())
    info = dict(ArchiveVersion=2, CreationDate=utc_now(), Name='Mitten', SchemeName='Mitten',
                ApplicationProperties=dict(ApplicationPath='Applications/Mitten.app', CFBundleIdentifier=HOST,
                                           CFBundleShortVersionString=app_info["CFBundleShortVersionString"],
                                           CFBundleVersion=app_info["CFBundleVersion"],
                                           SigningIdentity=identity, Team=TEAM))
    (archive / 'Info.plist').write_bytes(plistlib.dumps(info))
    options = dict(method='developer-id', destination='upload', teamID=TEAM, signingStyle='manual',
                   signingCertificate='Developer ID Application',
                   provisioningProfiles={identifier: profile['UUID'] for identifier, (profile, _) in profiles.items()})
    (output / 'ExportOptions.plist').write_bytes(plistlib.dumps(options))
    print('Signed archive ready:', archive)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--host-profile', required=True, type=Path)
    parser.add_argument('--extension-profile', required=True, type=Path)
    args = parser.parse_args()
    sign(args.app.resolve(), args.output.resolve(), args.host_profile.resolve(), args.extension_profile.resolve())

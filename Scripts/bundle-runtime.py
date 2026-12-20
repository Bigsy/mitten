#!/usr/bin/env python3
"""Embed the exact upstream runtime before Xcode signs the enclosing app."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def sha256_file(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def verify_archive(path, expected):
    if sha256_file(path) != expected:
        raise ValueError('Runtime archive SHA-256 mismatch: ' + str(path))


def bundle_runtime(environment):
    spec = json.loads((ROOT / 'Engine/Runtime/runtime.lock.json').read_text())
    architectures = environment['ARCHS'].split()
    if len(architectures) != 1 or architectures[0] not in spec['archives']:
        raise ValueError('Mitten requires Apple silicon (ARCHS=arm64).')
    archive_spec = spec['archives'][architectures[0]]
    cache = Path(environment['PROJECT_TEMP_DIR']) / 'CaptureRuntime'
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / (archive_spec['sha256'] + '.tar.gz')
    if not archive.exists():
        # Download and verify before publishing the cache entry. Interrupted or
        # concurrent builds cannot leave a partial archive under its final name.
        with tempfile.TemporaryDirectory(dir=cache) as temporary:
            download = Path(temporary) / 'runtime.tar.gz'
            subprocess.run(['/usr/bin/curl', '--fail', '--location', '--retry', '3',
                            '--silent', '--show-error', archive_spec['url'], '-o', str(download)], check=True)
            verify_archive(download, archive_spec['sha256'])
            os.replace(download, archive)
    verify_archive(archive, archive_spec['sha256'])
    app = Path(environment['TARGET_BUILD_DIR']) / environment['WRAPPER_NAME']
    helpers = app / 'Contents/Helpers'
    helpers.mkdir(parents=True, exist_ok=True)
    # A fresh extraction also discards stale files after a pin change. The
    # verified archive is trusted build input; preserve its internal symlinks,
    # executable modes, framework layout and upstream nested signatures.
    with tempfile.TemporaryDirectory(dir=cache) as temporary:
        subprocess.run(['/usr/bin/tar', '-xzf', str(archive), '-C', temporary], check=True)
        runtime = Path(temporary) / 'mitmproxy.app'
        executable = runtime / 'Contents/MacOS/mitmdump'
        if not os.access(executable, os.X_OK):
            raise ValueError('Pinned archive is missing mitmdump')
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(runtime)], check=True)
        receipt = {'mitmproxy': spec['mitmproxy'], 'sha256': sha256_file(executable)}
        destination = helpers / 'mitmproxy.app'
        if destination.exists():
            shutil.rmtree(destination)
        subprocess.run(['/usr/bin/ditto', str(runtime), str(destination)], check=True)
    notices = app / 'Contents/Resources/CaptureRuntime'
    if notices.exists():
        shutil.rmtree(notices)
    notices.mkdir(parents=True)
    for name in ('README.md', 'runtime.lock.json', 'notice-sources.json', 'THIRD-PARTY-NOTICES.txt'):
        shutil.copyfile(ROOT / 'Engine/Runtime' / name, notices / name)
    (notices / 'embedded-engine.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print('Bundled mitmdump {} / mitmproxy_rs {}: {}'.format(
        spec['mitmproxy'], spec['mitmproxy_rs'], helpers / 'mitmproxy.app/Contents/MacOS/mitmdump'))


if __name__ == '__main__':
    bundle_runtime(os.environ)

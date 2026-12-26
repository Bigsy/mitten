#!/usr/bin/env python3
"""Build, notarize and install Mitten from the current checkout."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from release_common import ROOT, run

SCRIPTS = ROOT / 'Scripts'
BUILD_INPUTS = (
    'Mitten', 'Mitten.xcodeproj', 'Engine', 'Fixtures/Parcel Sample.mitten',
    'Scripts/build-single-app.py', 'Scripts/release_common.py',
    'Scripts/sign-single-app.py', 'Scripts/bundle-runtime.py', 'Scripts/prepare-replacement-engine.py',
    'Scripts/mitten', 'Scripts/bundle-cli.py',
    'skills/mitten/SKILL.md', 'docs/cli.md', 'docs/cli-output-v1.schema.json', 'docs/cli-saved-output-v1.schema.json',
    'docs/cli-websocket-output-v1.schema.json',
    'docs/local-project-session.md', 'docs/proxy-listener.md',
)


def build_key(args):
    paths = subprocess.check_output(
        ['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', *BUILD_INPUTS], cwd=ROOT)
    inputs = []
    for name in sorted(set(paths.split(b'\0')) - {b''}):
        path = ROOT / os.fsdecode(name)
        if path.is_file():
            # Reading through symlinks also covers the linked artwork in the asset catalog.
            inputs.append((os.fsdecode(name), path.stat().st_mode, hashlib.sha256(path.read_bytes()).hexdigest()))
    for path, variable in ((args.host_profile, 'HOST_PROFILE'), (args.extension_profile, 'EXTENSION_PROFILE')):
        if not path.is_file():
            raise ValueError(f'Signing profile is missing at {path}. Set {variable} to its path.')
        inputs.append((variable, hashlib.sha256(path.read_bytes()).hexdigest()))
    for command in (('xcodebuild', '-version'), ('rustc', '--version')):
        inputs.append(subprocess.check_output(command, text=True))
    return hashlib.sha256(json.dumps(inputs).encode()).hexdigest()


def build_notarized_app(args, key, destination):
    with tempfile.TemporaryDirectory(prefix='Build-', dir=destination.parent) as temporary:
        work = Path(temporary)
        build = work / 'Build'
        signed = work / 'Signed'
        upstream = ['--upstream', args.upstream] if args.upstream else []
        run(sys.executable, SCRIPTS / 'build-single-app.py', '--output', build, *upstream)
        run(sys.executable, SCRIPTS / 'sign-single-app.py', build / 'Mitten.app', '--output', signed,
            '--host-profile', args.host_profile, '--extension-profile', args.extension_profile)

        if build_key(args) != key:
            raise ValueError('Build inputs changed during compilation. Run make install again.')
        app = signed / 'Mitten.xcarchive/Products/Applications/Mitten.app'
        archive = work / 'Mitten-notary.zip'
        run('/usr/bin/ditto', '-c', '-k', '--keepParent', app, archive)
        print('Submitting Mitten to Apple for notarization.', flush=True)
        result = run('xcrun', 'notarytool', 'submit', archive, '--keychain-profile', args.notary_profile,
                     '--wait', '--output-format', 'json', stdout=subprocess.PIPE, text=True)
        submission = json.loads(result.stdout)
        print(f'Apple notarization {submission["id"]} returned {submission["status"]}.', flush=True)
        if submission['status'] != 'Accepted':
            raise ValueError('Apple did not accept the build. Check the notary log for the submission above.')
        run('xcrun', 'stapler', 'staple', app)
        run('xcrun', 'stapler', 'validate', app)
        app.rename(destination)


def valid_cached_app(app):
    return app.is_dir() and all(
        subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        for command in (('/usr/bin/codesign', '--verify', '--deep', '--strict', app),
                        ('xcrun', 'stapler', 'validate', app)))


def build_and_install(args):
    key = build_key(args)
    cache = args.derived_data.resolve() / 'InstallCache' / key
    cache.mkdir(parents=True, exist_ok=True)
    app = cache / 'Mitten.app'
    with (cache / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if valid_cached_app(app):
            print(f'Reusing notarized {app}', flush=True)
        else:
            # Keep an invalid entry out of the final path so publication stays atomic.
            if os.path.lexists(app):
                with tempfile.TemporaryDirectory(dir=cache) as discarded:
                    app.rename(Path(discarded) / app.name)
            build_notarized_app(args, key, app)
        if build_key(args) != key:
            raise ValueError('Build inputs changed before installation. Run make install again.')
        run(sys.executable, SCRIPTS / 'install-app.py', app, args.applications)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--derived-data', required=True, type=Path)
    parser.add_argument('--applications', required=True, type=Path)
    parser.add_argument('--upstream')
    parser.add_argument('--host-profile', required=True, type=Path)
    parser.add_argument('--extension-profile', required=True, type=Path)
    parser.add_argument('--notary-profile', required=True)
    try:
        build_and_install(parser.parse_args())
    except (OSError, ValueError) as error:
        raise SystemExit(str(error))
    except subprocess.CalledProcessError as error:
        raise SystemExit(f'Mitten release failed in {Path(error.cmd[0]).name} (exit {error.returncode}).')

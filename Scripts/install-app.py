#!/usr/bin/env python3
"""Verify and install the packaged macOS capture app."""
import argparse
import ctypes
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

from release_common import EXTENSION, HOST, host_requirement

PROVIDER = f'Contents/Library/SystemExtensions/{EXTENSION}.systemextension'
ENGINE = 'Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump'
ENGINE_PREFLIGHT_TIMEOUT = 30
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004


def verify_identity(app, *, developer_id):
    for bundle, identifier in ((app, HOST), (app / PROVIDER, EXTENSION)):
        requirement = host_requirement(identifier)
        if developer_id:
            requirement += ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', '-R', '=' + requirement, bundle],
                       check=True)


def verify_release(app):
    # A Developer ID Application certificate, as notarization requires.
    verify_identity(app, developer_id=True)
    subprocess.run(['/usr/sbin/spctl', '--assess', '--type', 'execute', app], check=True)


def preflight_engine(staged):
    directory = staged.parent.resolve()
    engine = directory / staged.name / ENGINE
    if not engine.is_file() or not os.access(engine, os.X_OK) or engine.resolve() != engine:
        raise ValueError('The verified Mitten.app is missing its bundled capture engine or its path is invalid.')
    if os.geteuid() == 0:
        print('Skipping capture engine preflight for a root install.', flush=True)
        return

    # Let macOS validate the engine's native libraries before the first capture.
    # A private home and working directory isolate Python and mitmproxy from user settings.
    print('Preparing the bundled capture engine…', flush=True)
    try:
        with tempfile.TemporaryDirectory(prefix='engine-preflight-', dir=directory) as scratch:
            subprocess.run([engine, '--version'], check=True, timeout=ENGINE_PREFLIGHT_TIMEOUT,
                           cwd=scratch, env={'HOME': scratch, 'TMPDIR': scratch, 'PATH': '/usr/bin:/bin',
                                             'PYTHONNOUSERSITE': '1'},
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as error:
        print(f'Capture engine preflight failed ({error}). First capture may take longer.',
              file=sys.stderr, flush=True)


def is_mitten_installation(app):
    try:
        with (app / 'Contents/Info.plist').open('rb') as source:
            info = plistlib.load(source)
    except (OSError, plistlib.InvalidFileException):
        return False
    if (not isinstance(info, dict) or info.get('CFBundleIdentifier') != HOST
            or not (app / PROVIDER).is_dir()):
        return False
    try:
        verify_identity(app, developer_id=False)
    except (OSError, subprocess.CalledProcessError):
        return False
    return True


def install(app, applications, *, require_absent=False):
    if not (app / PROVIDER).is_dir() or not os.access(app / ENGINE, os.X_OK):
        raise ValueError(f'{app} must be a complete notarized Mitten.app. See docs/single-app-installation.md.')
    destination = applications / 'Mitten.app'
    with tempfile.TemporaryDirectory(prefix='.mitten-install-', dir=applications) as directory:
        staged = Path(directory) / 'Mitten.app'
        subprocess.run(['/usr/bin/ditto', app, staged], check=True)
        verify_release(staged)
        preflight_engine(staged)

        replacing = not require_absent and os.path.lexists(destination)
        if replacing:
            if not is_mitten_installation(destination):
                raise ValueError(
                    f'{destination} is not a complete installation of Mitten. Stop capture and quit Mitten. '
                    'Review the installed app and move it to the Trash in Finder and approve system extension removal if prompted. '
                    'See docs/single-app-installation.md#remove-a-remaining-extension.'
                )
            executable = re.escape(str(destination / 'Contents/MacOS/Mitten'))
            running = subprocess.run(['/usr/bin/pgrep', '-f', f'^{executable}([[:space:]]|$)'], stdout=subprocess.DEVNULL)
            if running.returncode == 0:
                raise ValueError('Quit Mitten before installing the new build.')
            if running.returncode != 1:
                running.check_returncode()

        # Swap verified updates in place. An exclusive install must fail if a
        # destination appears during staging or preflight.
        rename = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True).renamex_np
        rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        rename.restype = ctypes.c_int
        if rename(os.fsencode(staged), os.fsencode(destination), RENAME_SWAP if replacing else RENAME_EXCL) != 0:
            errno = ctypes.get_errno()
            raise OSError(errno, os.strerror(errno), destination)
    print(f'Installed {destination}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('applications', type=Path)
    args = parser.parse_args()
    try:
        install(args.app.resolve(), args.applications.resolve())
    except (OSError, ValueError) as error:
        raise SystemExit(str(error))
    except subprocess.CalledProcessError:
        raise SystemExit('Mitten installation failed. Check the output above and use the complete notarized build.')

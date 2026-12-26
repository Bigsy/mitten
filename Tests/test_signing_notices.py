"""Signing preflight fails before output or identity access, using offline fixtures."""
from argparse import Namespace
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from bridge_test_support import ROOT, load_script
from signing_notices_support import assembled_app

signer = load_script('signing_notices', 'Scripts/sign-single-app.py')
installer = load_script('notices_build_key', 'Scripts/build-and-install.py')


class SigningNoticesTests(unittest.TestCase):
    def rejected(self, app, message):
        output = app.parent / 'signed'
        with patch.object(signer.subprocess, 'run') as run, patch.object(
                signer.subprocess, 'check_output') as read, patch.object(signer, 'verified_profile') as profile:
            with self.assertRaisesRegex(ValueError, re.escape(message)):
                signer.sign(app, output, app.parent / 'host', app.parent / 'extension')
            run.assert_not_called()
            read.assert_not_called()
            profile.assert_not_called()
        self.assertFalse(output.exists())

    def test_exact_materials_pass_preflight_and_reach_identity_lookup(self):
        with tempfile.TemporaryDirectory() as temporary, assembled_app(signer, Path(temporary)) as app:
            signer.check_notices(app)
            with patch.object(signer.subprocess, 'check_output', side_effect=RuntimeError('identity sentinel')):
                with self.assertRaisesRegex(RuntimeError, 'identity sentinel'):
                    signer.sign(app, app.parent / 'signed', app.parent / 'host', app.parent / 'extension')

    def test_sparkle_notice_must_be_present_and_byte_exact(self):
        for contents in (None, b'', b'changed'):
            with self.subTest(contents=contents), tempfile.TemporaryDirectory() as temporary:
                with assembled_app(signer, Path(temporary)) as app:
                    path = app / 'Contents/Resources/Sparkle-LICENSE.txt'
                    if contents is None:
                        path.unlink()
                    else:
                        path.write_bytes(contents)
                    self.rejected(app, 'third-party notice Sparkle-LICENSE.txt')

    def test_invalid_sparkle_framework_entry_is_rejected_before_identity_lookup(self):
        for entry in ('missing', 'file', 'dangling symlink'):
            with self.subTest(entry=entry), tempfile.TemporaryDirectory() as temporary:
                with assembled_app(signer, Path(temporary)) as app:
                    path = app / 'Contents/Frameworks/Sparkle.framework'
                    shutil.rmtree(path)
                    if entry == 'file':
                        path.touch()
                    elif entry == 'dangling symlink':
                        path.symlink_to('missing.framework')
                    self.rejected(app, 'Sparkle.framework must be a directory')

    def test_invalid_sparkle_code_is_rejected_before_identity_lookup(self):
        for component in ('Sparkle', 'XPCServices/Installer.xpc', 'XPCServices/Downloader.xpc',
                          'Autoupdate', 'Updater.app'):
            for change in ('missing', 'wrong type', 'symlink'):
                with self.subTest(component=component, change=change), tempfile.TemporaryDirectory() as temporary:
                    with assembled_app(signer, Path(temporary)) as app:
                        relative = 'Versions/B/' + component
                        path = app / 'Contents/Frameworks/Sparkle.framework' / relative
                        is_bundle = path.is_dir()
                        if change == 'symlink':
                            target = Path(temporary) / 'outside-framework'
                            path.rename(target)
                            path.symlink_to(target)
                        else:
                            if is_bundle:
                                shutil.rmtree(path)
                            else:
                                path.unlink()
                            if change == 'wrong type':
                                if is_bundle:
                                    path.touch()
                                else:
                                    path.mkdir()
                        self.rejected(app, 'Sparkle.framework is missing or has invalid ' + relative)

    def test_each_runtime_material_must_be_present_and_byte_exact(self):
        for name in signer.RUNTIME_MATERIALS:
            for change in ('missing', 'empty', 'altered'):
                with self.subTest(name=name, change=change), tempfile.TemporaryDirectory() as temporary:
                    with assembled_app(signer, Path(temporary)) as app:
                        path = app / 'Contents/Resources/CaptureRuntime' / name
                        if change == 'missing':
                            path.unlink()
                        else:
                            path.write_bytes(b'' if change == 'empty' else path.read_bytes() + b'\nchanged')
                        self.rejected(app, 'CaptureRuntime/' + name)

    def test_changed_or_missing_provider_files_require_review(self):
        for name in signer.REVIEWED_PROVIDER_FILES:
            for contents in (None, b'', b'earlier version', b'new Git dependency'):
                with self.subTest(name=name, contents=contents), tempfile.TemporaryDirectory() as temporary:
                    with assembled_app(signer, Path(temporary)) as app:
                        path = app / 'Contents/Resources/CaptureRuntime' / name
                        if contents is None:
                            path.unlink()
                        else:
                            path.write_bytes(contents)
                        self.rejected(app, name + ' is missing or changed')

    def test_compiler_notices_must_be_present_and_nonempty(self):
        for name in signer.RUST_COMPILER_NOTICES:
            for contents in (None, b'', b' \n\t'):
                with self.subTest(name=name, contents=contents), tempfile.TemporaryDirectory() as temporary:
                    with assembled_app(signer, Path(temporary)) as app:
                        path = app / 'Contents/Resources/CaptureRuntime' / name
                        if contents is None:
                            path.unlink()
                        else:
                            path.write_bytes(contents)
                        self.rejected(app, name + ' is missing or empty')

    def test_changed_nonempty_compiler_notices_do_not_pin_a_toolchain(self):
        with tempfile.TemporaryDirectory() as temporary, assembled_app(signer, Path(temporary)) as app:
            for name in signer.RUST_COMPILER_NOTICES:
                with self.subTest(name=name):
                    (app / 'Contents/Resources/CaptureRuntime' / name).write_bytes(
                        b'Different nonempty compiler notice\n')
                    signer.check_notices(app)

    def test_stale_or_missing_metadata_fails_with_matching_module(self):
        for name, key in (('single-app.json', 'mitmproxy_rs_commit'), ('embedded-engine.json', 'mitmproxy'),
                          ('embedded-engine.json', 'sha256')):
            # single-app.json itself is read by sign() for the launcher check;
            # keep that manifest valid and only remove/change the provider pin.
            for value in (None, 'earlier', '0' * 40):
                with self.subTest(name=name, value=value), tempfile.TemporaryDirectory() as temporary:
                    with assembled_app(signer, Path(temporary)) as app:
                        path = app / 'Contents/Resources/CaptureRuntime' / name
                        data = json.loads(path.read_bytes())
                        if value is None:
                            del data[key]
                        else:
                            data[key] = value
                        path.write_text(json.dumps(data))
                        self.rejected(app, name + ' is missing, invalid or stale')

    def test_engine_must_match_the_recorded_executable_before_identity_lookup(self):
        for change in ('missing', 'changed', 'not executable', 'symlink'):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as temporary:
                with assembled_app(signer, Path(temporary)) as app:
                    engine = app / 'Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump'
                    if change == 'missing':
                        engine.unlink()
                    elif change == 'changed':
                        engine.write_bytes(b'other mitmdump')
                    elif change == 'not executable':
                        engine.chmod(0o644)
                    else:
                        target = engine.rename(app.parent / 'outside')
                        engine.symlink_to(target)
                    self.rejected(app, 'embedded-engine.json')

    def test_missing_or_invalid_engine_receipt_is_actionable(self):
        for contents in (None, b'invalid JSON', b'[]'):
            with self.subTest(contents=contents), tempfile.TemporaryDirectory() as temporary:
                with assembled_app(signer, Path(temporary)) as app:
                    path = app / 'Contents/Resources/CaptureRuntime/embedded-engine.json'
                    if contents is None:
                        path.unlink()
                    else:
                        path.write_bytes(contents)
                    self.rejected(app, 'embedded-engine.json is missing, invalid or stale')

    def test_missing_or_invalid_launcher_manifest_is_actionable(self):
        for contents in (None, b'invalid JSON', b'[]'):
            with self.subTest(contents=contents), tempfile.TemporaryDirectory() as temporary:
                with assembled_app(signer, Path(temporary)) as app:
                    path = app / 'Contents/Resources/CaptureRuntime/single-app.json'
                    if contents is None:
                        path.unlink()
                    else:
                        path.write_bytes(contents)
                    self.rejected(app, 'single-app.json or module missing, invalid or changed')

    def test_future_provider_pin_requires_new_dependency_review_even_when_bundle_matches(self):
        with tempfile.TemporaryDirectory() as temporary, assembled_app(signer, Path(temporary)) as app:
            # Simulate a coordinated pin update to both source and app. A stale
            # reviewed allowlist must still stop it before identity discovery.
            source = Path(temporary) / 'source'
            source.mkdir()
            runtime = app / 'Contents/Resources/CaptureRuntime'
            for name, relative in signer.RUNTIME_MATERIALS.items():
                destination = source / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes((runtime / name).read_bytes())
            lock_path = source / 'Engine/Runtime/runtime.lock.json'
            lock = json.loads(lock_path.read_bytes())
            lock['mitmproxy_rs_commit'] = 'a' * 40
            lock_path.write_text(json.dumps(lock))
            (runtime / 'runtime.lock.json').write_bytes(lock_path.read_bytes())
            with patch.object(signer, 'ROOT', source):
                self.rejected(app, 'Provider pin has no reviewed Git dependency notices')

    def test_git_dependency_inventory_cannot_omit_or_substitute_reviewed_sources(self):
        for dependency in ('swift-protobuf', 'mitmproxy_rs-source'):
            for change in ('missing', 'version', 'revision', 'license', 'duplicate'):
                with self.subTest(dependency=dependency, change=change), tempfile.TemporaryDirectory() as temporary:
                    with assembled_app(signer, Path(temporary)) as app:
                        runtime = app / 'Contents/Resources/CaptureRuntime'
                        inventory = json.loads((runtime / 'notice-sources.json').read_bytes())
                        row = next(row for row in inventory if row['name'] == dependency)
                        if change == 'missing':
                            inventory.remove(row)
                        elif change == 'version':
                            row['version'] = '0.0.0'
                        elif change == 'revision':
                            row['url'] = row['url'].rsplit('/', 1)[0] + '/' + '0' * 40
                        elif change == 'license':
                            row['notice_files'] = []
                        else:
                            inventory.append(row.copy())
                        contents = json.dumps(inventory).encode()
                        # Both checked-in inventory and bundle agree: this must
                        # fail the dependency guard, not just the copy check.
                        source = Path(temporary) / 'inventory.json'
                        source.write_bytes(contents)
                        (runtime / 'notice-sources.json').write_bytes(contents)
                        materials = dict(signer.RUNTIME_MATERIALS, **{'notice-sources.json': str(source)})
                        with patch.object(signer, 'RUNTIME_MATERIALS', materials):
                            self.rejected(app, 'reviewed source and license for ' + dependency)

    def test_incremental_build_key_tracks_all_preflight_sources(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            # Explicit allowlist: no inherited credentials, tool overrides or Git configuration.
            environment = {'PATH': '/usr/bin:/bin', 'HOME': str(root), 'TMPDIR': str(root),
                           'GIT_CONFIG_NOSYSTEM': '1'}
            subprocess.run(['/usr/bin/git', 'init', '-q', str(root)], check=True, env=environment)
            notices = {str(path.relative_to(signer.ROOT)) for path in signer.NOTICES.values()}
            files = {*signer.RUNTIME_MATERIALS.values(), *notices, 'Scripts/sign-single-app.py'}
            for relative in files:
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b'original')
            profile = root / 'synthetic-profile'
            profile.write_bytes(b'synthetic profile')
            args = Namespace(host_profile=profile, extension_profile=profile)
            original_output = subprocess.check_output

            def output(command, **kwargs):
                if command[0] == 'git':
                    return original_output(command, env=environment, **kwargs)
                return 'Synthetic toolchain'

            with patch.object(installer, 'ROOT', root), patch.object(
                    installer.subprocess, 'check_output', side_effect=output):
                for relative in sorted(files):
                    with self.subTest(relative=relative):
                        before = installer.build_key(args)
                        (root / relative).write_bytes(b'changed')
                        self.assertNotEqual(before, installer.build_key(args))


if __name__ == '__main__':
    unittest.main()

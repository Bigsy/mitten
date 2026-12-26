from argparse import Namespace
import datetime
import errno
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import tempfile
import unittest
import subprocess
import sys
from unittest.mock import patch


from bridge_test_support import ROOT, load_script
from signing_notices_support import assembled_app

signer = load_script('sign_single_app', 'Scripts/sign-single-app.py')
installer = load_script('build_and_install', 'Scripts/build-and-install.py')
app_installer = load_script('install_app', 'Scripts/install-app.py')


class SingleAppInstallTests(unittest.TestCase):
    def test_build_key_tracks_shipped_sample_cli_and_agent_skill_sources_and_modes(self):
        sources = ('Fixtures/Parcel Sample.mitten', 'Scripts/mitten', 'Scripts/bundle-cli.py', 'skills/mitten/SKILL.md',
                   'docs/cli.md', 'docs/cli-output-v1.schema.json', 'docs/cli-saved-output-v1.schema.json',
                   'docs/cli-websocket-output-v1.schema.json',
                   'docs/local-project-session.md', 'docs/proxy-listener.md')
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            subprocess.run(['git', 'init', '-q', str(root)], check=True)
            for name in sources:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('original ' + name)
            profile = root / 'profile'
            profile.write_bytes(b'synthetic profile')
            args = Namespace(host_profile=profile, extension_profile=profile)
            original_output = subprocess.check_output

            def output(command, **kwargs):
                if command[0] == 'git':
                    return original_output(command, **kwargs)
                return 'Synthetic toolchain version'

            with patch.object(installer, 'ROOT', root), patch.object(
                    installer.subprocess, 'check_output', side_effect=output):
                for name in sources:
                    with self.subTest(name=name):
                        before = installer.build_key(args)
                        path = root / name
                        path.write_text('edited ' + name)
                        after = installer.build_key(args)
                        self.assertNotEqual(before, after)
                        path.chmod(0o755)
                        self.assertNotEqual(after, installer.build_key(args))

    def test_build_key_tracks_working_files_artwork_and_signing_profiles(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'Mitten.swift'
            artwork = root / 'kitten.svg'
            link = root / 'icon.svg'
            source.write_text('original')
            artwork.write_text('original artwork')
            link.symlink_to(artwork)
            profile = root / 'profile'
            profile.write_bytes(b'original profile')
            args = Namespace(host_profile=profile, extension_profile=profile)

            def output(command, **kwargs):
                return b'Mitten.swift\0icon.svg\0' if command[0] == 'git' else 'Toolchain version'

            with patch.object(installer, 'ROOT', root), patch.object(installer.subprocess, 'check_output', side_effect=output):
                original = installer.build_key(args)
                self.assertEqual(original, installer.build_key(args))
                source.write_text('working tree edit')
                edited = installer.build_key(args)
                self.assertNotEqual(original, edited)
                artwork.write_text('edited artwork')
                with_artwork = installer.build_key(args)
                self.assertNotEqual(edited, with_artwork)
                profile.write_bytes(b'new profile')
                self.assertNotEqual(with_artwork, installer.build_key(args))

    def test_install_retry_reuses_the_notarized_build(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            args = Namespace(derived_data=root, applications=root / 'Applications')
            failure = subprocess.CalledProcessError(1, 'install-app.py')

            def notarize(args, key, app):
                app.mkdir()

            with (patch.object(installer, 'build_key', return_value='source-key'),
                  patch.object(installer, 'valid_cached_app', side_effect=Path.is_dir),
                  patch.object(installer, 'build_notarized_app', side_effect=notarize) as build,
                  patch.object(installer, 'run', side_effect=[failure, None]) as install):
                with self.assertRaises(subprocess.CalledProcessError):
                    installer.build_and_install(args)
                installer.build_and_install(args)
                self.assertEqual(build.call_count, 1)
                self.assertEqual(install.call_count, 2)


class StagedAppInstallTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        self.app = root / 'Source.app'
        self.engine = self.app / app_installer.ENGINE
        self.engine.parent.mkdir(parents=True)
        self.engine.touch(mode=0o755)
        (self.app / app_installer.PROVIDER).mkdir(parents=True)
        self.applications = root / 'Applications'
        self.destination = self.applications / 'Mitten.app'
        self.destination.mkdir(parents=True)

    def test_preflight_runs_after_verification_and_before_final_process_check_and_swap(self):
        extensions = self.destination / 'Contents/Library/SystemExtensions'
        (extensions / 'com.hedworth.Mitten.NetworkExtension.systemextension').mkdir(parents=True)
        (self.destination / 'Contents/Info.plist').write_bytes(
            plistlib.dumps({'CFBundleIdentifier': 'com.hedworth.Mitten'})
        )
        for failure in (None, subprocess.TimeoutExpired('mitmdump', 30),
                        subprocess.CalledProcessError(1, 'mitmdump'), OSError('launch failed')):
            with self.subTest(failure=failure):
                order = []
                staged = None

                def run(command, **kwargs):
                    nonlocal staged
                    program = command[0]
                    order.append(program.name if isinstance(program, Path) else program)
                    if program == '/usr/bin/ditto':
                        _, source, staged = command
                        shutil.copytree(source, staged)
                    elif isinstance(program, Path):
                        self.assertEqual(program, staged / app_installer.ENGINE)
                        self.assertNotEqual(staged, self.destination)
                        self.assertEqual(command[1:], ['--version'])
                        scratch = Path(kwargs['cwd'])
                        self.assertEqual(scratch.parent, staged.parent)
                        self.assertEqual(list(scratch.iterdir()), [])
                        self.assertEqual(scratch.stat().st_mode & 0o777, 0o700)
                        self.assertEqual(kwargs['env'], {'HOME': str(scratch), 'TMPDIR': str(scratch),
                                                         'PATH': '/usr/bin:/bin', 'PYTHONNOUSERSITE': '1'})
                        self.assertEqual(kwargs['timeout'], 30)
                        self.assertTrue(kwargs['check'])
                        if failure:
                            raise failure
                    return subprocess.CompletedProcess(command, int(program == '/usr/bin/pgrep'))

                def swap(source, destination, flags):
                    order.append('swap')
                    self.assertEqual(Path(source.decode()), staged)
                    self.assertEqual(Path(destination.decode()), self.destination)
                    self.assertEqual(flags, app_installer.RENAME_SWAP)
                    return 0

                with (patch.object(app_installer.os, 'geteuid', return_value=501),
                      patch.object(app_installer.subprocess, 'run', side_effect=run),
                      patch.object(app_installer.ctypes, 'CDLL') as library,
                      patch('builtins.print') as output):
                    library.return_value.renamex_np.side_effect = swap
                    app_installer.install(self.app, self.applications)
                self.assertEqual(order, ['/usr/bin/ditto', '/usr/bin/codesign', '/usr/bin/codesign',
                                         '/usr/sbin/spctl', 'mitmdump', '/usr/bin/codesign', '/usr/bin/codesign', '/usr/bin/pgrep', 'swap'])
                self.assertEqual(any('preflight failed' in call.args[0] for call in output.call_args_list),
                                 failure is not None)

    def test_different_app_with_embedded_provider_requires_removal_in_finder(self):
        extensions = self.destination / 'Contents/Library/SystemExtensions'
        provider = extensions / 'com.example.OtherApp.NetworkExtension.systemextension'
        provider.mkdir(parents=True)
        info = self.destination / 'Contents/Info.plist'
        other_info = plistlib.dumps({'CFBundleIdentifier': 'com.example.OtherApp'})
        info.write_bytes(other_info)

        with (patch.object(app_installer.subprocess, 'run') as run,
              patch.object(app_installer, 'verify_release'),
              patch.object(app_installer, 'preflight_engine'),
              patch.object(app_installer.ctypes, 'CDLL') as library):
            with self.assertRaises(ValueError) as failure:
                app_installer.install(self.app, self.applications)

        message = str(failure.exception)
        self.assertIn('Stop capture and quit Mitten.', message)
        self.assertIn('Review the installed app and move it to the Trash in Finder', message)
        self.assertIn('docs/single-app-installation.md#remove-a-remaining-extension', message)
        self.assertEqual([call.args[0][0] for call in run.call_args_list], ['/usr/bin/ditto'])
        library.assert_not_called()
        self.assertEqual(info.read_bytes(), other_info)
        self.assertTrue(provider.is_dir())
        self.assertEqual(list(self.applications.iterdir()), [self.destination])

    def test_forged_installation_with_matching_bundle_id_is_preserved(self):
        (self.destination / app_installer.PROVIDER).mkdir(parents=True)
        info = self.destination / 'Contents/Info.plist'
        info.write_bytes(plistlib.dumps({'CFBundleIdentifier': app_installer.HOST}))

        def run(command, **kwargs):
            if command[0] == '/usr/bin/codesign':
                self.assertEqual(command[-1], self.destination)
                raise subprocess.CalledProcessError(1, command)
            self.assertEqual(command[0], '/usr/bin/ditto')

        with (patch.object(app_installer.subprocess, 'run', side_effect=run),
              patch.object(app_installer, 'verify_release'),
              patch.object(app_installer, 'preflight_engine'),
              patch.object(app_installer.ctypes, 'CDLL') as library):
            with self.assertRaisesRegex(ValueError, 'not a complete installation'):
                app_installer.install(self.app, self.applications)
        library.assert_not_called()
        self.assertTrue(info.is_file())

    @unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS exclusive rename')
    def test_exclusive_install_preserves_destination_created_during_preflight(self):
        self.destination.rmdir()
        marker = self.destination / 'concurrent-copy'

        def stage(command, **kwargs):
            self.assertEqual(command[0], '/usr/bin/ditto')
            shutil.copytree(command[1], command[2])

        def preflight(staged):
            self.assertFalse(self.destination.exists())
            self.destination.mkdir()
            marker.write_text('keep this app')

        with (patch.object(app_installer.subprocess, 'run', side_effect=stage),
              patch.object(app_installer, 'verify_release'),
              patch.object(app_installer, 'preflight_engine', side_effect=preflight)):
            with self.assertRaises(OSError) as failure:
                app_installer.install(self.app, self.applications, require_absent=True)
        self.assertEqual(failure.exception.errno, errno.EEXIST)
        self.assertEqual(marker.read_text(), 'keep this app')
        self.assertEqual(list(self.applications.iterdir()), [self.destination])

    def test_failed_verification_stops_before_preflight_and_swap(self):
        denied = subprocess.CalledProcessError(1, '/usr/sbin/spctl')
        with (patch.object(app_installer.subprocess, 'run', side_effect=[None, None, None, denied]) as run,
              patch.object(app_installer.ctypes, 'CDLL') as library):
            with self.assertRaises(subprocess.CalledProcessError):
                app_installer.install(self.app, self.applications)
        self.assertEqual(run.call_count, 4)
        library.assert_not_called()

    def test_skips_preflight_when_installing_as_root(self):
        with (patch.object(app_installer.os, 'geteuid', return_value=0),
              patch.object(app_installer.subprocess, 'run') as run,
              patch('builtins.print')):
            app_installer.preflight_engine(self.app)
        run.assert_not_called()

    def test_rejects_external_engine_symlink(self):
        outside = self.app.parent / 'external-engine'
        self.engine.rename(outside)
        self.engine.symlink_to(outside)
        with patch.object(app_installer.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'path is invalid'):
                app_installer.preflight_engine(self.app)
        run.assert_not_called()


class SingleAppSigningTests(unittest.TestCase):
    def test_root_installed_provider_remains_readable_to_the_engine(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / 'test.systemextension'
            binary = bundle / 'Contents/MacOS' / signer.EXTENSION
            resources = bundle / 'Contents/_CodeSignature/CodeResources'
            for path in (binary, resources, bundle / 'Contents/Info.plist', bundle / 'Contents/embedded.provisionprofile'):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b'fixture')
                path.chmod(0o700 if path == binary else 0o600)
            for directory in (bundle, binary.parent, resources.parent, bundle / 'Contents'):
                directory.chmod(0o700)
            signer.set_provider_permissions(bundle)
            self.assertEqual(root.stat().st_mode & 0o777, 0o700)
            for path in (bundle, *bundle.rglob('*')):
                expected = 0o755 if path.is_dir() or path == binary else 0o644
                self.assertEqual(path.stat().st_mode & 0o777, expected, path)

    def test_provider_permissions_do_not_follow_links(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / 'test.systemextension'
            bundle.mkdir()
            outside = root / 'private'
            outside.touch(mode=0o600)
            (bundle / 'alias').symlink_to(outside)
            with self.assertRaises(ValueError):
                signer.set_provider_permissions(bundle)
            self.assertEqual(outside.stat().st_mode & 0o777, 0o600)

    def test_untrusted_cms_with_matching_profile_fields_is_rejected(self):
        # Sign a copy of the expected fields with our own untrusted certificate.
        # No Developer ID identity or private signing key is needed for this check.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            payload = root / 'payload'
            payload.write_bytes(plistlib.dumps(dict(TeamIdentifier=[signer.TEAM],
                ExpirationDate=datetime.datetime(2040, 1, 1), DeveloperCertificates=[b'public certificate'],
                Entitlements={'com.apple.application-identifier': signer.TEAM + '.' + signer.HOST,
                    'com.apple.developer.team-identifier': signer.TEAM,
                    'com.apple.developer.system-extension.install': True,
                    'com.apple.developer.networking.networkextension': ['app-proxy-provider-systemextension']})))
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                '-subj', '/CN=Mac OS X Provisioning Profile Signing', '-addext', '1.2.840.113635.100.4.11=DER:05:00',
                '-keyout', str(root / 'key'), '-out', str(root / 'cert')], check=True, capture_output=True)
            subprocess.run(['openssl', 'cms', '-sign', '-binary', '-nodetach', '-outform', 'DER',
                '-in', str(payload), '-signer', str(root / 'cert'), '-inkey', str(root / 'key'),
                '-out', str(root / 'profile')], check=True, capture_output=True)
            with self.assertRaises(subprocess.CalledProcessError):
                signer.verified_profile((root / 'profile').read_bytes())

    def test_changed_native_module_is_rejected_before_signing_or_creating_output(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / 'Mitten.app'
            module = app / 'Contents/Helpers/mitmproxy.app/Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so'
            module.parent.mkdir(parents=True)
            module.write_bytes(b'changed module')
            manifest = app / 'Contents/Resources/CaptureRuntime/single-app.json'
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps(dict(launcher_protocol=signer.LAUNCHER_PROTOCOL, architecture='arm64',
                                                extension_identifier=signer.EXTENSION,
                                                extension_build=signer.EXTENSION_BUILD, module_sha256='0' * 64)))
            output = root / 'signed'
            with patch.object(signer.subprocess, 'run') as run, patch.object(signer.subprocess, 'check_output') as read:
                with self.assertRaisesRegex(ValueError, 'recorded single-app launcher'):
                    signer.sign(app, output, root / 'host', root / 'extension')
                run.assert_not_called()
                read.assert_not_called()
            self.assertFalse(output.exists())

    def test_protocol_1_launcher_is_rejected_before_signing(self):
        # A module recorded for provider 3.0/3 lacks the flow handshake that provider 3.1/5 waits for.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / 'Mitten.app'
            module = app / 'Contents/Helpers/mitmproxy.app/Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so'
            module.parent.mkdir(parents=True)
            module.write_bytes(b'protocol 1 module')
            manifest = app / 'Contents/Resources/CaptureRuntime/single-app.json'
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps(dict(launcher_protocol=1, architecture='arm64',
                                                extension_identifier=signer.EXTENSION,
                                                extension_build=signer.EXTENSION_BUILD,
                                                module_sha256=hashlib.sha256(b'protocol 1 module').hexdigest())))
            output = root / 'signed'
            with patch.object(signer.subprocess, 'run') as run, patch.object(signer.subprocess, 'check_output') as read:
                with self.assertRaisesRegex(ValueError, 'recorded single-app launcher'):
                    signer.sign(app, output, root / 'host', root / 'extension')
                run.assert_not_called()
                read.assert_not_called()
            self.assertFalse(output.exists())

    def built_app(self, root, notice):
        app = root / 'Mitten.app'
        module = app / 'Contents/Helpers/mitmproxy.app/Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so'
        module.parent.mkdir(parents=True)
        module.write_bytes(b'module')
        manifest = app / 'Contents/Resources/CaptureRuntime/single-app.json'
        manifest.parent.mkdir(parents=True)
        manifest.write_text(json.dumps(dict(launcher_protocol=signer.LAUNCHER_PROTOCOL, architecture='arm64',
                                            extension_identifier=signer.EXTENSION, extension_build=signer.EXTENSION_BUILD,
                                            module_sha256=hashlib.sha256(b'module').hexdigest())))
        if notice is not None:
            (app / 'Contents/Resources/zstd-LICENSE.txt').write_text(notice)
        return app

    def test_an_app_without_the_zstd_notice_is_refused_before_signing(self):
        shipped = (ROOT / 'Mitten/Vendor/zstd/zstd-LICENSE.txt').read_text()
        for notice in (None, '', 'BSD License\n', 'BSD License\n\nFor Zstandard software\n', shipped + 'extra\n'):
            with self.subTest(notice=notice), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                app = self.built_app(root, notice)
                output = root / 'signed'
                with patch.object(signer.subprocess, 'run') as run, patch.object(signer.subprocess, 'check_output') as read:
                    with self.assertRaisesRegex(ValueError, 'third-party notice zstd-LICENSE.txt'):
                        signer.sign(app, output, root / 'host', root / 'extension')
                    run.assert_not_called()
                    read.assert_not_called()
                self.assertFalse(output.exists())
        # With the shipped notice the check passes and signing goes on to look for an identity.
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with assembled_app(signer, root) as app, patch.object(
                    signer.subprocess, 'check_output', side_effect=RuntimeError('identity lookup')) as read:
                with self.assertRaisesRegex(RuntimeError, 'identity lookup'):
                    signer.sign(app, root / 'signed', root / 'host', root / 'extension')
                read.assert_called_once()

    def test_different_provider_receipt_is_rejected_before_signing(self):
        for changes in ({'extension_identifier': 'com.hedworth.ProxyVM.PacketTunnel'},
                        {'extension_build': 13}):
            with self.subTest(changes=changes), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                app = self.built_app(root, None)
                manifest = app / 'Contents/Resources/CaptureRuntime/single-app.json'
                record = json.loads(manifest.read_bytes())
                record.update(changes)
                manifest.write_text(json.dumps(record))
                with patch.object(signer.subprocess, 'check_output') as read:
                    with self.assertRaisesRegex(ValueError, 'recorded single-app launcher'):
                        signer.sign(app, root / 'signed', root / 'host', root / 'extension')
                    read.assert_not_called()

    def test_invalid_provider_class_or_build_is_rejected_before_signing(self):
        for changes in ({'CFBundleVersion': '13'}, {'NetworkExtension': {'NEProviderClasses': {
                'com.apple.networkextension.app-proxy': 'com_hedworth_ProxyVM_PacketTunnel.TransparentProxyProvider'}}}):
            with self.subTest(changes=changes), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                with assembled_app(signer, root) as app, patch.object(signer.subprocess, 'check_output') as read:
                    info = app / signer.PROVIDER / 'Contents/Info.plist'
                    data = plistlib.loads(info.read_bytes())
                    data.update(changes)
                    info.write_bytes(plistlib.dumps(data))
                    with self.assertRaisesRegex(ValueError, 'unexpected release metadata'):
                        signer.sign(app, root / 'signed', root / 'host', root / 'extension')
                    read.assert_not_called()
                    self.assertFalse((root / 'signed').exists())

    def profile(self, identifier, certificate):
        return dict(TeamIdentifier=[signer.TEAM], ExpirationDate=datetime.datetime(2040, 1, 1),
                    DeveloperCertificates=[certificate], UUID=identifier,
                    Entitlements={'com.apple.application-identifier': signer.TEAM + '.' + identifier,
                        'com.apple.developer.team-identifier': signer.TEAM,
                        'com.apple.developer.system-extension.install': identifier == signer.HOST,
                        'com.apple.developer.networking.networkextension': [signer.APP_PROXY_ENTITLEMENT]})

    def test_signer_refuses_swapped_legacy_or_different_certificate_profiles(self):
        for host_id, extension_id, extension_certificate, error in (
                (signer.EXTENSION, signer.HOST, b'primary', 'does not authorize com.hedworth.Mitten:'),
                (signer.HOST, 'com.hedworth.ProxyVM.PacketTunnel', b'primary',
                 'does not authorize com.hedworth.Mitten.NetworkExtension:'),
                (signer.HOST, signer.EXTENSION, b'other', 'require the same installed Developer ID identity')):
            with self.subTest(host_id=host_id, extension_id=extension_id, certificate=extension_certificate), \
                    tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                host, extension = root / 'host', root / 'extension'
                host.touch()
                extension.touch()
                profiles = (self.profile(host_id, b'primary'), self.profile(extension_id, extension_certificate))
                identities = '\n'.join(hashlib.sha1(cert).hexdigest().upper() + ' "Developer ID Application: Fixture"'
                                       for cert in (b'primary', b'other'))
                with (assembled_app(signer, root) as app,
                      patch.object(signer, 'verified_profile', side_effect=profiles),
                      patch.object(signer.subprocess, 'check_output', return_value=identities),
                      patch.object(signer, 'run') as run):
                    with self.assertRaisesRegex(ValueError, error):
                        signer.sign(app, root / 'signed', host, extension)
                    run.assert_not_called()
                    self.assertFalse((root / 'signed').exists())

    def test_archive_signs_bundled_code_and_records_the_launcher_before_host_signing(self):
        self.verify_archive_signing()

    def test_archive_rechecks_mitmdump_after_runtime_signing(self):
        self.verify_archive_signing(change_engine=True)

    def verify_archive_signing(self, *, change_engine=False):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            output = root / 'signed'
            host, extension = root / 'host', root / 'extension'
            host.write_bytes(b'host profile')
            extension.write_bytes(b'extension profile')
            profiles = [self.profile(identifier, b'primary') for identifier in (signer.HOST, signer.EXTENSION)]
            identity = hashlib.sha1(b'primary').hexdigest().upper()
            identities = identity + ' "Developer ID Application: Fixture"'
            archive = output / 'Mitten.xcarchive'
            product = archive / 'Products/Applications/Mitten.app'
            runtime = product / 'Contents/Helpers/mitmproxy.app'
            module = runtime / signer.LAUNCHER_MODULE
            receipt = Path('Contents/Resources/CaptureRuntime/single-app.json')
            sparkle = product / 'Contents/Frameworks/Sparkle.framework'
            host_signed = False
            signing_commands = []

            def run(*args, **kwargs):
                nonlocal host_signed
                if args[0] == 'ditto':
                    shutil.copytree(args[1], args[2])
                elif '--sign' in args:
                    signing_commands.append(args)
                    if args[-1] == module:
                        module.write_bytes(b'launcher after module signing')
                    elif args[-1] == runtime:
                        module.write_bytes(b'launcher after enclosing runtime signing')
                        if change_engine:
                            (runtime / 'Contents/MacOS/mitmdump').write_bytes(b'changed during signing')
                    elif args[-1] == product:
                        expected = hashlib.sha256(module.read_bytes()).hexdigest()
                        self.assertEqual(json.loads((product / receipt).read_bytes())['module_sha256'], expected)
                        host_signed = True
                return subprocess.CompletedProcess(args, 0, stderr='Authority=Developer ID Application: Fixture\n')

            with (assembled_app(signer, root) as app,
                  patch.object(signer, 'verified_profile', side_effect=profiles),
                  patch.object(signer.subprocess, 'check_output', return_value=identities),
                  patch.object(signer, 'run', side_effect=run),
                  patch('builtins.print')):
                if change_engine:
                    with self.assertRaisesRegex(ValueError, 'embedded-engine.json'):
                        signer.sign(app, output, host, extension)
                    self.assertFalse(host_signed)
                    return
                source_receipt = (app / receipt).read_bytes()
                signer.sign(app, output, host, extension)
                self.assertTrue(host_signed)
                self.assertEqual((app / receipt).read_bytes(), source_receipt)
                archived = json.loads((product / receipt).read_bytes())
                self.assertEqual(archived['module_sha256'], hashlib.sha256(module.read_bytes()).hexdigest())
                source = json.loads(source_receipt)
                source['module_sha256'] = archived['module_sha256']
                self.assertEqual(source, archived)
                targets = [command[-1] for command in signing_commands]
                helpers = [sparkle / 'Versions/B' / component for component in (
                    'XPCServices/Installer.xpc', 'XPCServices/Downloader.xpc', 'Autoupdate', 'Updater.app')]
                self.assertEqual([target for target in targets if sparkle in target.parents], helpers)
                self.assertLess(targets.index(sparkle), targets.index(product))
                for helper in helpers:
                    self.assertLess(targets.index(helper), targets.index(sparkle))
                    self.assertIn('--preserve-metadata=entitlements', signing_commands[targets.index(helper)])
                for target in [*helpers, sparkle]:
                    command = signing_commands[targets.index(target)]
                    self.assertIn('--timestamp', command)
                    self.assertEqual(command[command.index('--options') + 1], 'runtime')
                    self.assertEqual(command[command.index('--sign') + 1], identity)


if __name__ == '__main__':
    unittest.main()

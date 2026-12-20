import os
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import urlsplit

from bridge_test_support import load_script


WRAPPER = Path(__file__).resolve().parents[1] / 'Scripts/mitten'
SKILL_FILES = {
    'skills/mitten/SKILL.md': 'SKILL.md',
    'docs/cli.md': 'references/cli.md',
    'docs/cli-output-v1.schema.json': 'references/cli-output-v1.schema.json',
    'docs/cli-saved-output-v1.schema.json': 'references/cli-saved-output-v1.schema.json',
    'docs/cli-websocket-output-v1.schema.json': 'references/cli-websocket-output-v1.schema.json',
    'docs/local-project-session.md': 'references/local-project-session.md',
    'docs/proxy-listener.md': 'references/proxy-listener.md',
}
PROTOCOL_KEY = 'MittenCLIProtocolVersion'
bundler = load_script('bundle_cli', 'Scripts/bundle-cli.py')


@unittest.skipUnless(sys.platform == 'darwin', 'requires macOS plutil')
class CLIWrapperTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='mitten-cli-wrapper-')
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.wrapper = WRAPPER
        self.app = self.root / '-Mitten Fixture.app'
        self.plist = self.app / 'Contents/Info.plist'
        self.executable = self.app / 'Contents/MacOS/Mitten'
        self.executable.parent.mkdir(parents=True)
        self.executable.write_text(
            '#!/bin/sh\n'
            'printf "%s\\n" launched >> "$LAUNCH_LOG"\n'
            'printf "%s\\n" "$MITTEN_GRANT" "$@"\n'
            'exit 23\n'
        )
        self.executable.chmod(0o755)
        self.launch_log = self.root / 'launch.log'
        self.grant = str(self.root / 'synthetic grant')
        # A PATH substitute would accept any marker. The wrapper must use macOS plutil.
        impostor = self.root / 'plutil'
        impostor.write_text('#!/bin/sh\nprintf "%s\\n" 1\n')
        impostor.chmod(0o755)

    def run_wrapper(self, *arguments, relative=False):
        return subprocess.run(
            [self.wrapper, *arguments], cwd=self.root, capture_output=True, text=True, timeout=5,
            env={'HOME': str(self.root), 'PATH': str(self.root), 'MITTEN_GRANT': self.grant,
                 'MITTEN_APP': self.app.name if relative else str(self.app),
                 'LAUNCH_LOG': str(self.launch_log)},
        )

    def assert_refused(self, result, code=7):
        self.assertEqual(result.returncode, code)
        self.assertEqual(result.stdout, '')
        self.assertFalse(self.launch_log.exists())
        self.assertEqual(len(result.stderr.splitlines()), 1)
        self.assertTrue(result.stderr.startswith('mitten: Mitten.app '))
        self.assertIn('MITTEN_APP', result.stderr)
        self.assertNotIn(str(self.app), result.stderr)
        self.assertNotIn(self.grant, result.stderr)
        if code == 7:
            self.assertIn('incompatible', result.stderr)

    def test_compatible_app_receives_arguments_environment_and_exit_status(self):
        arguments = ['--grant', 'synthetic path with spaces', 'flows', 'show', '*']
        for fmt, relative in ((plistlib.FMT_XML, False), (plistlib.FMT_BINARY, True)):
            with self.subTest(fmt=fmt, relative=relative):
                self.plist.write_bytes(plistlib.dumps({PROTOCOL_KEY: 1}, fmt=fmt))
                result = self.run_wrapper(*arguments, relative=relative)
                self.assertEqual(result.returncode, 23)
                self.assertEqual(result.stdout.splitlines(), [self.grant, '--cli', *arguments])
                self.assertEqual(result.stderr, '')
                self.assertEqual(self.launch_log.read_text(), 'launched\n')
                self.launch_log.unlink()

    def test_earlier_app_is_refused_even_for_help(self):
        self.plist.write_bytes(plistlib.dumps({
            'CFBundleExecutable': 'Mitten',
            'CFBundleShortVersionString': '1.0',
        }))
        for arguments in (('--help',), ('--grant', self.grant, 'status')):
            with self.subTest(arguments=arguments):
                self.assert_refused(self.run_wrapper(*arguments))

    def test_incompatible_or_missing_override_does_not_fall_back(self):
        fallback = self.root / 'Applications/Mitten.app'
        shutil.copytree(self.app, fallback)
        (fallback / 'Contents/Info.plist').write_bytes(plistlib.dumps({PROTOCOL_KEY: 1}))
        self.plist.write_bytes(plistlib.dumps({}))

        self.assert_refused(self.run_wrapper('--help'))
        self.executable.unlink()
        self.assert_refused(self.run_wrapper('--help'), code=4)

    def test_unsupported_and_incorrectly_typed_markers(self):
        for marker in (-1, 0, 2, '1', True, 1.0, [1]):
            with self.subTest(marker=marker):
                self.plist.write_bytes(plistlib.dumps({PROTOCOL_KEY: marker}))
                self.assert_refused(self.run_wrapper('--help'))

    def test_invalid_plist_contents(self):
        for contents in (b'',
                         b'<plist><dict><key>MittenCLIProtocolVersion</key><integer>1</integer></dict>',
                         b'<plist><dict><key>MittenCLIProtocolVersion</key><integer>1.0</integer></dict></plist>',
                         b'{"MittenCLIProtocolVersion":1}'):
            with self.subTest(contents=contents):
                self.plist.write_bytes(contents)
                self.assert_refused(self.run_wrapper('--help', relative=True))

    def test_missing_plist_or_special_file(self):
        self.assert_refused(self.run_wrapper('--help'))
        self.plist.mkdir()
        self.assert_refused(self.run_wrapper('--help'))
        self.plist.rmdir()
        os.mkfifo(self.plist)
        self.assert_refused(self.run_wrapper('--help'))

    def test_missing_or_nonexecutable_binary_remains_unavailable(self):
        self.executable.chmod(0o644)
        self.assert_refused(self.run_wrapper('--help'), code=4)
        self.executable.unlink()
        self.assert_refused(self.run_wrapper('--help'), code=4)
        self.executable.mkdir()
        self.assert_refused(self.run_wrapper('--help'), code=4)


class BundledCLIWrapperTests(CLIWrapperTests):
    def setUp(self):
        super().setUp()
        bundler.bundle_cli({'TARGET_BUILD_DIR': str(self.root),
                            'UNLOCALIZED_RESOURCES_FOLDER_PATH': self.app.name + '/Contents/Resources'})
        self.wrapper = self.app / 'Contents/Resources/CLI/mitten'

    def invoke(self, path=None, override=None, cwd=None, arguments=('--help',), extra_env=None):
        environment = {'HOME': str(self.root), 'PATH': str(self.root), 'MITTEN_GRANT': self.grant,
                       'LAUNCH_LOG': str(self.launch_log)}
        if override is not None:
            environment['MITTEN_APP'] = str(override)
        environment.update(extra_env or {})
        return subprocess.run([str(path or self.wrapper), *arguments], cwd=cwd or self.root,
                              capture_output=True, text=True, timeout=5, env=environment)

    def compatible(self):
        self.plist.write_bytes(plistlib.dumps({PROTOCOL_KEY: 1}))

    def assert_launched_once(self, result, arguments=('--help',)):
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [self.grant, '--cli', *arguments])
        self.assertEqual(result.stderr, '')
        self.assertEqual(self.launch_log.read_text(), 'launched\n')
        self.launch_log.unlink()

    def assert_bad_location(self, result):
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertEqual(result.stdout, '')
        self.assertFalse(self.launch_log.exists())
        self.assertEqual(len(result.stderr.splitlines()), 1)
        self.assertIn('CLI location is invalid', result.stderr)
        self.assertNotIn(self.grant, result.stderr)

    def test_absolute_relative_path_and_symlink_invocations_after_move(self):
        self.compatible()
        moved = self.root / 'Moved folder/Renamed Kitten.app'
        moved.parent.mkdir()
        self.app.rename(moved)
        wrapper = moved / 'Contents/Resources/CLI/mitten'
        bin_dir = self.root / 'bin with spaces'
        bin_dir.mkdir()
        link = bin_dir / 'mitten'
        link.symlink_to(Path('../Moved folder') / moved.name / 'Contents/Resources/CLI/mitten')
        chain = self.root / 'chain'
        chain.symlink_to('bin with spaces/mitten')
        parent_alias = self.root / 'folder alias'
        parent_alias.symlink_to(moved.parent)
        for path, extra in ((wrapper, {}), (wrapper.relative_to(self.root), {}),
                            (Path('.') / chain.name, {}), (link, {}),
                            (parent_alias / moved.name / 'Contents/Resources/CLI/mitten', {}),
                            ('mitten', {'PATH': str(bin_dir)})):
            with self.subTest(path=path):
                # pathlib removes './'; retain a slash for the relative chain invocation.
                if path == Path(chain.name):
                    path = './chain'
                self.assert_launched_once(self.invoke(path, extra_env=extra))

    def test_own_override_alias_and_relative_path(self):
        self.compatible()
        alias = self.root / 'app alias'
        alias.symlink_to(self.app.name)
        for override in (self.app, self.app.name, alias, str(self.app) + '/'):
            with self.subTest(override=override):
                self.assert_launched_once(self.invoke(override=override))

    def test_different_or_invalid_override_never_selects_another_app(self):
        self.compatible()
        other = self.root / 'Other.app'
        shutil.copytree(self.app, other)
        for override in (other, 'missing.app', self.executable):
            with self.subTest(override=override):
                self.assert_bad_location(self.invoke(override=override))

    def test_unmarked_own_app_does_not_fall_back_to_compatible_home_app(self):
        fallback = self.root / 'Applications/Mitten.app'
        shutil.copytree(self.app, fallback)
        (fallback / 'Contents/Info.plist').write_bytes(plistlib.dumps({PROTOCOL_KEY: 1}))
        self.assert_refused(self.invoke())

    def test_copied_wrapper_is_refused_even_with_compatible_override(self):
        self.compatible()
        misplaced = self.root / 'mitten'
        shutil.copyfile(self.wrapper, misplaced)
        misplaced.chmod(0o755)
        self.assert_bad_location(self.invoke(misplaced, override=self.app))
        self.assert_bad_location(self.invoke(misplaced))
        renamed = self.wrapper.with_name('renamed')
        shutil.copyfile(self.wrapper, renamed)
        renamed.chmod(0o755)
        self.assert_bad_location(self.invoke(renamed))

    def test_symlink_escape_via_marker_binary_or_binary_directory_is_refused(self):
        self.compatible()
        other = self.root / 'Other.app'
        shutil.copytree(self.app, other)
        for relative in ('Contents/Info.plist', 'Contents/MacOS/Mitten', 'Contents/MacOS'):
            with self.subTest(relative=relative):
                path = self.app / relative
                backup = path.with_name(path.name + '.saved')
                path.rename(backup)
                path.symlink_to(other / relative)
                self.assert_bad_location(self.invoke())
                path.unlink()
                backup.rename(path)

    def test_malicious_path_cannot_replace_discovery_or_marker_tools(self):
        self.compatible()
        for name in ('readlink', 'dirname', 'pwd', 'realpath'):
            tool = self.root / name
            tool.write_text('#!/bin/sh\nprintf "hijacked\\n" >> "$LAUNCH_LOG"\nexit 0\n')
            tool.chmod(0o755)
        link = self.root / 'mitten'
        link.symlink_to(self.wrapper)
        self.assert_launched_once(self.invoke(link))
        self.plist.write_bytes(plistlib.dumps({PROTOCOL_KEY: '1'}))
        self.assert_refused(self.invoke(link))

    def test_bare_relative_shell_operand_cannot_be_redirected_by_path(self):
        self.compatible()
        other = self.root / 'Other.app'
        shutil.copytree(self.app, other)
        (other / 'Contents/MacOS/Mitten').write_text(
            '#!/bin/sh\nprintf other >> "$LAUNCH_LOG"\nexit 42\n')
        link = self.root / 'mitten'
        link.symlink_to(self.wrapper)
        environment = {'PATH': str(other / 'Contents/Resources/CLI'),
                       'MITTEN_GRANT': self.grant, 'LAUNCH_LOG': str(self.launch_log)}
        result = subprocess.run(['/bin/sh', 'mitten', '--help'], cwd=self.root,
                                capture_output=True, text=True, timeout=5, env=environment)
        self.assert_launched_once(result)

    def test_ambiguous_shell_path_operand_does_not_skip_nonexecutable_wrapper(self):
        self.compatible()
        other = self.root / 'Other.app'
        shutil.copytree(self.app, other)
        (other / 'Contents/MacOS/Mitten').write_text(
            '#!/bin/sh\nprintf other >> "$LAUNCH_LOG"\nexit 42\n')
        self.wrapper.chmod(0o644)
        environment = {'PATH': str(self.wrapper.parent) + ':' + str(other / 'Contents/Resources/CLI'),
                       'MITTEN_GRANT': self.grant, 'LAUNCH_LOG': str(self.launch_log)}
        result = subprocess.run(['/bin/sh', 'mitten', '--help'], cwd=self.root,
                                capture_output=True, text=True, timeout=5, env=environment)
        self.assert_bad_location(result)

    def test_trailing_newlines_in_paths_are_not_lost(self):
        self.compatible()
        parent = self.root / 'parent\n'
        parent.mkdir()
        moved = parent / 'Renamed.app'
        self.app.rename(moved)
        link = self.root / 'mitten'
        link.symlink_to(moved / 'Contents/Resources/CLI/mitten')
        self.assert_launched_once(self.invoke(link))
        self.assert_launched_once(self.invoke(link, override=str(moved) + '/'))

    def test_loop_and_dangling_links_do_not_launch(self):
        self.compatible()
        # Start the shell explicitly: the OS itself refuses these before it can
        # load a wrapper. The shell must also refuse without executing a GUI.
        for name, target in (('loop', 'loop'), ('dangling', 'absent')):
            link = self.root / name
            link.symlink_to(target)
            result = subprocess.run(['/bin/sh', str(link), '--help'], capture_output=True,
                                    text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(self.launch_log.exists())


class CLIBundleTests(unittest.TestCase):
    def test_root_level_contents_cannot_select_current_working_directory(self):
        # Exercise the real containing-app guard in isolation, since creating
        # /Contents would require a machine write outside the private fixture.
        source = bundler.bundled_wrapper().decode()
        start = source.index('    case "$location" in\n        */Contents/Resources/CLI/mitten)')
        end = source.index('    # A wrapper belongs', start)
        guard = source[start:end]
        result = subprocess.run(['/bin/sh', '-c', 'bad_location() { exit 7; }\n'
                                 'location=/Contents/Resources/CLI/mitten\n' + guard],
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 7)
        self.assertEqual(result.stdout, '')
        self.assertEqual(result.stderr, '')

    @unittest.skipUnless(sys.platform == 'darwin', 'requires macOS plutil')
    def test_cli_phase_is_on_app_target_with_source_inputs_and_generated_outputs(self):
        project = WRAPPER.parent.parent / 'Mitten.xcodeproj/project.pbxproj'
        converted = subprocess.check_output(['/usr/bin/plutil', '-convert', 'json', '-o', '-', str(project)])
        objects = json.loads(converted)['objects']
        target = next(item for item in objects.values()
                      if item.get('isa') == 'PBXNativeTarget' and item.get('name') == 'Mitten')
        phase = next(objects[key] for key in target['buildPhases']
                     if objects[key].get('name') == 'Bundle CLI')
        inputs = ('Scripts/mitten', 'Scripts/bundle-cli.py', *SKILL_FILES)
        outputs = ['CLI/mitten', *(f'AgentSkill/mitten/{relative}' for relative in SKILL_FILES.values())]
        resources = '$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)'
        self.assertCountEqual(phase['inputPaths'], [f'$(SRCROOT)/{relative}' for relative in inputs])
        self.assertCountEqual(phase['outputPaths'], [f'{resources}/{relative}' for relative in outputs])
        self.assertEqual(int(phase['runOnlyForDeploymentPostprocessing']), 0)
        self.assertIn('/usr/bin/python3 "$SRCROOT/Scripts/bundle-cli.py"', phase['shellScript'])

    def test_generated_wrapper_only_changes_fixed_discovery_mode_and_is_executable(self):
        with tempfile.TemporaryDirectory() as temporary:
            destination = Path(temporary) / 'Renamed.app/Contents/Resources/CLI/mitten'
            environment = {'TARGET_BUILD_DIR': temporary,
                           'UNLOCALIZED_RESOURCES_FOLDER_PATH': 'Renamed.app/Contents/Resources'}
            bundler.bundle_cli(environment)
            self.assertEqual(destination.read_bytes(), WRAPPER.read_bytes().replace(
                b'\nbundled_cli=false\n', b'\nbundled_cli=true\n'))
            self.assertEqual(destination.stat().st_mode & 0o777, 0o755)
            destination.unlink()
            bundler.bundle_cli(environment)
            self.assertTrue(destination.is_file())

    def test_bundled_agent_skill_links_work_through_an_installed_directory_symlink(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            resources = 'Applications/Renamed.app/Contents/Resources'
            bundler.bundle_cli({'TARGET_BUILD_DIR': temporary, 'UNLOCALIZED_RESOURCES_FOLDER_PATH': resources})
            skill = root / resources / 'AgentSkill/mitten'
            link = root / 'Agent skills/mitten'
            link.parent.mkdir()
            link.symlink_to(skill, target_is_directory=True)
            self.assertCountEqual((path.relative_to(link).as_posix() for path in link.rglob('*') if path.is_file()),
                                  SKILL_FILES.values())

            checkout = WRAPPER.parents[1]
            skill_source = (checkout / 'skills/mitten/SKILL.md').read_text(encoding='utf-8')
            self.assertEqual((link / 'SKILL.md').read_text(encoding='utf-8'),
                             skill_source.replace('](../../docs/', '](references/'))
            for source, relative in SKILL_FILES.items():
                output = link / relative
                if output.suffix == '.json':
                    self.assertEqual(output.read_bytes(), (checkout / source).read_bytes())
                    continue
                for target in re.findall(r'\]\(([^()\s]+)\)', output.read_text(encoding='utf-8')):
                    url = urlsplit(target)
                    if url.scheme or url.netloc:
                        continue
                    with self.subTest(source=source, target=target):
                        destination = output.parent / url.path if url.path else output
                        self.assertTrue(destination.is_file())
                        self.assertIn(skill.resolve(), destination.resolve().parents)
                        if url.fragment:
                            headings = re.findall(r'^#{1,6} (.+)$', destination.read_text(encoding='utf-8'), re.M)
                            anchors = [re.sub(r'[^\w -]', '', heading.lower()).replace(' ', '-')
                                       for heading in headings]
                            self.assertIn(url.fragment, anchors)

"""Offline consistency of the shipped index, plus synthetic source-reader regressions.

This does not prove correspondence to upstream archives: those are not checked in.
Run by the normal host unittest discovery, without downloading or invoking tools.
"""
from contextlib import redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import re
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from bridge_test_support import ROOT, load_script

notices = load_script('runtime_notices', 'Scripts/runtime-notices.py')
RUNTIME = ROOT / 'Engine/Runtime'
HASH = r'[0-9a-f]{64}'
RULE = '=' * 78
FRAME = re.compile(r'\n' + RULE + r'\n(' + HASH + r')\n\n')


def digest(body):
    return hashlib.sha256(body.encode('utf-8')).hexdigest()


class NoticeAssertions(unittest.TestCase):
    def assert_inventory(self, sources, document):
        """Consume the complete index in source/file order, then verify every body.

        Only the generator's full frame delimits bodies. Ordinary headings,
        Source:/SHA-256: lines and indented upstream rules are notice content.
        """
        frames = list(FRAME.finditer(document))
        self.assertTrue(frames, 'missing notice bodies')
        index = document[:frames[0].start()]
        lines = index.splitlines()
        self.assertTrue(lines[0].startswith('Mitten bundled capture runtime'))
        source_lines = [i for i, line in enumerate(lines) if line.startswith('Source: ')]
        self.assertTrue(source_lines, 'missing source index')
        cursor = source_lines[0] - 1
        references = []
        for number, source in enumerate(sources):
            coordinate = '{}: {} {}'.format(number, source['name'], source['version'])
            expected = [source['name'] + ' ' + source['version'],
                        'Source: ' + source['url'], 'SHA-256: ' + source['sha256']]
            self.assertEqual(lines[cursor:cursor + 3], expected, coordinate)
            cursor += 3
            for name in source['notice_files']:
                self.assertLess(cursor, len(lines), coordinate + ': missing ' + name)
                mapping = re.fullmatch(r'  ' + re.escape(name) + r' → (' + HASH + r')', lines[cursor])
                self.assertIsNotNone(mapping, coordinate + ': mapping for ' + name)
                references.append(mapping.group(1))
                cursor += 1
            if number < len(sources) - 1:
                self.assertEqual(lines[cursor:cursor + 1], [''], coordinate + ': record boundary')
                cursor += 1
        self.assertEqual(lines[cursor:], [], 'unexpected source records or mappings')

        keys = []
        bodies = {}
        for number, frame in enumerate(frames):
            key = frame.group(1)
            end = frames[number + 1].start() if number + 1 < len(frames) else len(document)
            raw = document[frame.end():end]
            self.assertTrue(raw.endswith('\n'), key + ': missing final newline')
            body = raw[:-1]
            self.assertEqual(body, body.strip(), key + ': outer whitespace')
            self.assertTrue(all(line == line.rstrip() for line in body.splitlines()),
                            key + ': trailing whitespace')
            # The final .strip() in source_notices removes indentation from the
            # first line, even when that line is an upstream heading rule.
            self.assertFalse(any(line.startswith(('<<<<<<<', '=======', '>>>>>>>'))
                                 for line in body.splitlines()[1:]), key + ': unnormalized heading rule')
            self.assertEqual(digest(body), key, key + ': changed body')
            self.assertNotIn(key, bodies, key + ': duplicate body section')
            keys.append(key)
            bodies[key] = body
        self.assertEqual(keys, sorted(keys), 'body sections must be sorted by hash')
        self.assertEqual(set(references), set(bodies), 'missing or unreferenced notice bodies')
        return references, bodies


class ShippedNoticeTests(NoticeAssertions):
    def test_every_source_record_and_distinct_body(self):
        sources = json.loads((RUNTIME / 'notice-sources.json').read_text(encoding='utf-8'))
        self.assertTrue(sources)
        coordinates = []
        for source in sources:
            with self.subTest(source=source.get('name'), version=source.get('version')):
                self.assertEqual(set(source) - {'format'},
                                 {'name', 'version', 'url', 'sha256', 'notice_files'})
                for key in ('name', 'version', 'url'):
                    self.assertIsInstance(source[key], str)
                    self.assertTrue(source[key])
                    self.assertNotIn('\n', source[key])
                self.assertTrue(source['url'].startswith('https://'))
                self.assertRegex(source['sha256'], '^' + HASH + '$')
                self.assertIn(source.get('format'), (None, 'text'))
                files = source['notice_files']
                self.assertIsInstance(files, list)
                self.assertTrue(files)
                self.assertEqual(len(files), len(set(files)))
                for name in files:
                    self.assertIsInstance(name, str)
                    self.assertTrue(name)
                    self.assertNotIn('\n', name)
                if source.get('format') == 'text':
                    self.assertEqual(len(files), 1, 'text reader consumes exactly one notice')
                coordinates.append((source['name'], source['version'], source['url']))
        self.assertEqual(len(coordinates), len(set(coordinates)))
        self.assert_inventory(
            sources, (RUNTIME / 'THIRD-PARTY-NOTICES.txt').read_text(encoding='utf-8'))

    def test_source_coordinates_match_runtime_lock(self):
        lock = json.loads((RUNTIME / 'runtime.lock.json').read_text(encoding='utf-8'))
        sources = json.loads((RUNTIME / 'notice-sources.json').read_text(encoding='utf-8'))
        for name, pin in (('mitmproxy', 'mitmproxy'), ('mitmproxy_rs-source', 'mitmproxy_rs')):
            with self.subTest(source=name):
                matches = [source for source in sources if source['name'] == name]
                self.assertEqual(len(matches), 1)
                source = matches[0]
                self.assertEqual(source['version'], lock[pin])
                commit = lock[pin + '_commit']
                self.assertEqual(source['url'],
                                 'https://codeload.github.com/mitmproxy/{}/tar.gz/{}'.format(pin, commit))
                self.assertTrue(all(path.startswith(pin + '-' + commit + '/')
                                    for path in source['notice_files']))


class InventoryRegressionTests(NoticeAssertions):
    def setUp(self):
        # Hand-written index expectations, independent of the generator under test.
        self.bodies = [RULE + '\n' + '0' * 64 + '\n\nFirst notice\n\nLicense heading\n  ' + RULE + '\n' + '0' * 64 +
                       '\n\nSource: this is upstream prose\nSHA-256: prose', 'Second notice']
        self.keys = [digest(body) for body in self.bodies]
        self.sources = [dict(name='Example', version='1', url='https://example.invalid/one',
                             sha256='1' * 64, notice_files=['pkg/LICENSE', 'pkg/COPYING']),
                        dict(name='Example', version='2', url='https://example.invalid/two',
                             sha256='1' * 64, notice_files=['LICENSE'])]
        self.records = [
            'Example 1\nSource: https://example.invalid/one\nSHA-256: ' + '1' * 64 + '\n' +
            '  pkg/LICENSE → ' + self.keys[0] + '\n  pkg/COPYING → ' + self.keys[1] + '\n',
            'Example 2\nSource: https://example.invalid/two\nSHA-256: ' + '1' * 64 + '\n' +
            '  LICENSE → ' + self.keys[0] + '\n']
        self.sections = ['\n' + RULE + '\n' + key + '\n\n' + body + '\n'
                         for key, body in sorted(zip(self.keys, self.bodies))]
        self.index = 'Mitten bundled capture runtime — fixture\n\n' + '\n'.join(self.records)
        self.document = self.index + ''.join(self.sections)

    def test_shared_hashes_and_upstream_headings_are_preserved(self):
        references, bodies = self.assert_inventory(self.sources, self.document)
        self.assertEqual(references, [self.keys[0], self.keys[1], self.keys[0]])
        self.assertEqual(bodies, dict(zip(self.keys, self.bodies)))

    def test_missing_extra_reordered_and_changed_index_entries_are_rejected(self):
        records = '\n'.join(self.records)
        corruptions = {
            'missing source': self.records[0],
            'extra source': '\n'.join(self.records + [self.records[1]]),
            'source order': '\n'.join(reversed(self.records)),
            'name': records.replace('Example 2', 'Other 2'),
            'version': records.replace('Example 2', 'Example 3'),
            'url': records.replace('/two', '/changed'),
            'archive hash': records.replace('SHA-256: ' + '1' * 64, 'SHA-256: ' + '2' * 64),
            'file name': records.replace('pkg/LICENSE', 'pkg/OTHER'),
            'missing file': records.replace('  pkg/COPYING → ' + self.keys[1] + '\n', ''),
            'extra file': records.replace('  pkg/LICENSE', '  EXTRA → ' + self.keys[0] + '\n  pkg/LICENSE'),
            'file order': records.replace('pkg/LICENSE', 'TEMP').replace(
                'pkg/COPYING', 'pkg/LICENSE').replace('TEMP', 'pkg/COPYING'),
            'broken reference': records.replace(self.keys[0], 'not-a-hash'),
            'missing body reference': records.replace(self.keys[0], 'f' * 64),
        }
        for label, records in corruptions.items():
            with self.subTest(corruption=label), self.assertRaises(AssertionError):
                self.assert_inventory(self.sources, 'Mitten bundled capture runtime — fixture\n\n' +
                                      records + ''.join(self.sections))

    def test_missing_duplicate_changed_and_unreferenced_bodies_are_rejected(self):
        extra = 'Unreferenced notice'
        corruptions = {
            'no bodies': '',
            'missing body': self.sections[0],
            'duplicate body': ''.join(self.sections + [self.sections[0]]),
            'body order': ''.join(reversed(self.sections)),
            'changed text': ''.join(self.sections).replace('Second notice', 'Changed notice'),
            'emptied text': ''.join(self.sections).replace('Second notice', ''),
            'truncated': ''.join(self.sections)[:-8],
            'broken key': ''.join(self.sections).replace(self.keys[0], 'not-a-hash'),
            'unreferenced body': ''.join(sorted(self.sections + [
                '\n' + RULE + '\n' + digest(extra) + '\n\n' + extra + '\n'])),
        }
        for label, sections in corruptions.items():
            with self.subTest(corruption=label), self.assertRaises(AssertionError):
                self.assert_inventory(self.sources, self.index + sections)


class SourceReaderTests(unittest.TestCase):
    def test_empty_or_whitespace_only_text_normalizes_to_empty(self):
        for raw in (b'', b' \t\r\n'):
            with self.subTest(raw=raw), tempfile.TemporaryDirectory() as temporary:
                cache = Path(temporary)
                pin = hashlib.sha256(raw).hexdigest()
                (cache / (pin + '.archive')).write_bytes(raw)
                source = dict(name='Empty', sha256=pin, format='text', notice_files=['NOTICE'])
                with patch.object(notices.subprocess, 'run', side_effect=AssertionError('no external tools')):
                    self.assertEqual(notices.source_notices(source, cache), [('NOTICE', '')])

    def test_local_text_tar_and_zip_normalize_without_changing_wording_or_order(self):
        raw = b'\r\n=======\r\nTitle  \r\n=======\r\n  indented text\t\r\n<<<<<<< ours\r\n>>>>>>> theirs\r\n\xff\r\n'
        expected = '=======\nTitle\n  =======\n  indented text\n  <<<<<<< ours\n  >>>>>>> theirs\n\ufffd'
        for kind in ('text', 'tar', 'zip'):
            with self.subTest(format=kind), tempfile.TemporaryDirectory() as temporary:
                cache = Path(temporary)
                names = ['pkg/SECOND', 'pkg/FIRST'] if kind != 'text' else ['NOTICE']
                files = [(names[0], raw)] + ([(names[1], b'Other notice\n')] if kind != 'text' else [])
                data = io.BytesIO()
                if kind == 'text':
                    data.write(raw)
                elif kind == 'tar':
                    with tarfile.open(fileobj=data, mode='w:gz') as archive:
                        for name, body in reversed(files):
                            member = tarfile.TarInfo(name)
                            member.size = len(body)
                            archive.addfile(member, io.BytesIO(body))
                else:
                    with zipfile.ZipFile(data, 'w') as archive:
                        for name, body in reversed(files):
                            archive.writestr(name, body)
                pin = hashlib.sha256(data.getvalue()).hexdigest()
                path = cache / (pin + '.archive')
                path.write_bytes(data.getvalue())
                source = dict(name='Synthetic', url='https://example.invalid/source',
                              sha256=pin, notice_files=names)
                if kind == 'text':
                    source['format'] = kind
                with patch.object(notices.subprocess, 'run', side_effect=AssertionError('no external tools')):
                    self.assertEqual(notices.source_notices(source, cache),
                                     [(names[0], expected)] + ([(names[1], 'Other notice')] if kind != 'text' else []))
                    if kind != 'text':
                        with self.assertRaises(KeyError):
                            notices.source_notices(dict(source, notice_files=['missing/NOTICE']), cache)
                    path.write_bytes(b'corrupt cached input')
                    with self.assertRaisesRegex(ValueError, 'Cached source integrity check failed: Synthetic'):
                        notices.source_notices(source, cache)


class GeneratorTests(NoticeAssertions):
    def test_cached_sources_keep_index_order_deduplicate_bodies_and_reproduce_output(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            cache = root / 'cache'
            cache.mkdir()
            archive_data = io.BytesIO()
            with zipfile.ZipFile(archive_data, 'w') as archive:
                archive.writestr('LICENSE', b' Shared notice  \r\n')
                archive.writestr('COPYING', b'Other notice\n')
            sources = []
            for name, data, files in (('Zulu', archive_data.getvalue(), ['COPYING', 'LICENSE']),
                                      ('Alpha', b'Shared notice\n', ['NOTICE'])):
                pin = hashlib.sha256(data).hexdigest()
                (cache / (pin + '.archive')).write_bytes(data)
                sources.append(dict(name=name, version='1', url='https://example.invalid/' + name,
                                    sha256=pin, notice_files=files))
            sources[1]['format'] = 'text'
            (root / 'notice-sources.json').write_text(json.dumps(sources), encoding='utf-8')
            output = io.StringIO()
            with patch.object(notices, 'ROOT', root), patch.object(sys, 'argv', ['runtime-notices.py', str(cache)]), \
                    patch.object(notices.subprocess, 'run', side_effect=AssertionError('no external tools')), \
                    redirect_stdout(output):
                notices.main()
                document = (root / 'THIRD-PARTY-NOTICES.txt').read_bytes()
                notices.main()
            self.assertEqual((root / 'THIRD-PARTY-NOTICES.txt').read_bytes(), document)
            self.assertEqual(output.getvalue(), '2 source inputs; 2 distinct notice texts\n' * 2)
            references, bodies = self.assert_inventory(sources, document.decode('utf-8'))
            self.assertEqual(references, [digest('Other notice'), digest('Shared notice'), digest('Shared notice')])
            self.assertEqual(bodies, {digest(body): body for body in ('Other notice', 'Shared notice')})


if __name__ == '__main__':
    unittest.main()

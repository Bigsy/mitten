#!/usr/bin/env python3
"""Recreate bundled notices from the checked-in, hash-locked source inventory.

Usage: python3 Scripts/runtime-notices.py /path/to/download-cache
Normal builds use the checked-in output and do not download these sources.
"""
import concurrent.futures
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent.parent / 'Engine/Runtime'


def source_notices(source, cache):
    path = cache / (source['sha256'] + '.archive')
    if not path.exists():
        with tempfile.TemporaryDirectory(dir=cache) as temporary:
            download = Path(temporary) / 'source'
            subprocess.run(['curl', '-fsSL', '--retry', '3', source['url'], '-o', str(download)], check=True)
            if hashlib.sha256(download.read_bytes()).hexdigest() != source['sha256']:
                raise ValueError('Source integrity check failed: ' + source['name'])
            download.replace(path)
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != source['sha256']:
        raise ValueError('Cached source integrity check failed: ' + source['name'])
    if source.get('format') == 'text':
        files = [(source['notice_files'][0], data)]
    elif zipfile.is_zipfile(io.BytesIO(data)):
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            files = [(name, archive.read(name)) for name in source['notice_files']]
    else:
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            files = [(name, archive.extractfile(name).read()) for name in source['notice_files']]
    def normalized(data):
        # Preserve notice wording while removing trailing whitespace and
        # indenting upstream heading rules that Git reads as conflict markers.
        lines = data.decode('utf-8', errors='replace').splitlines()
        return "\n".join(("  " if line.startswith(("<<<<<<<", "=======", ">>>>>>>")) else "")
                         + line.rstrip() for line in lines).strip()
    return [(name, normalized(data)) for name, data in files]


def main():
    cache = Path(sys.argv[1])
    cache.mkdir(parents=True, exist_ok=True)
    sources = json.loads((ROOT / 'notice-sources.json').read_text())
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as workers:
        notices = list(workers.map(lambda source: source_notices(source, cache), sources))
    texts = {}
    output = ['Mitten bundled capture runtime — third-party notices\n\n'
              'The inventory includes runtime dependencies, vendored code and a conservative\n'
              'superset of build and other-platform dependencies from upstream source locks.\n'
              'Repeated license texts are printed once and referenced by their SHA-256.\n'
              'For packages that omit license files, upstream package declarations are retained;\n'
              'available repository notices are included as separate source entries. Source URLs\n'
              'also provide corresponding source for MPL-covered components.\n\n'
              'The bundled runtime uses ldap3 2.9.1 (LGPL-3.0-or-later).\n'
              'Copyright 2013-2020 Giovanni Cannata. The GPL/LGPL license texts and\n'
              'pinned source are included below. See CaptureRuntime/README.md for\n'
              'rebuilding and running the engine with a modified library.\n']
    for source, files in zip(sources, notices):
        output.append('\n{} {}\nSource: {}\nSHA-256: {}\n'.format(
            source['name'], source['version'], source['url'], source['sha256']))
        for name, body in files:
            key = hashlib.sha256(body.encode()).hexdigest()
            texts[key] = body
            output.append('  {} → {}\n'.format(name, key))
    for key, body in sorted(texts.items()):
        output.append('\n' + '=' * 78 + '\n' + key + '\n\n' + body + '\n')
    (ROOT / 'THIRD-PARTY-NOTICES.txt').write_text(''.join(output))
    print('{} source inputs; {} distinct notice texts'.format(len(sources), len(texts)))


if __name__ == '__main__':
    main()

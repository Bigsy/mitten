#!/usr/bin/env python3
"""Package the bundle-pinned CLI and agent skill before code signing."""
import os
from pathlib import Path
import posixpath
import re
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent.parent
SKILL_SOURCE = 'skills/mitten/SKILL.md'
SKILL_REFERENCES = (
    'cli.md', 'cli-output-v1.schema.json', 'cli-saved-output-v1.schema.json',
    'cli-websocket-output-v1.schema.json',
    'local-project-session.md', 'proxy-listener.md',
)
MARKDOWN_LINK = re.compile(r'\[([^\]\n]+)\]\(([^()\s]+)\)')


def bundled_wrapper():
    source = (ROOT / 'Scripts/mitten').read_bytes()
    setting = b'\nbundled_cli=false\n'
    if source.count(setting) != 1:
        raise ValueError('Expected exactly one CLI discovery setting')
    return source.replace(setting, b'\nbundled_cli=true\n')


def bundled_markdown(source, outputs):
    content = (ROOT / source).read_text(encoding='utf-8')
    has_checkout_links = False

    def rewrite_link(match):
        nonlocal has_checkout_links
        label, target = match.groups()
        url = urlsplit(target)
        if url.scheme or url.netloc or not url.path:
            return match[0]
        linked_source = posixpath.normpath(posixpath.join(posixpath.dirname(source), url.path))
        if linked_source in outputs:
            linked_output = posixpath.relpath(outputs[linked_source], posixpath.dirname(outputs[source]))
            return f'[{label}]({url._replace(path=linked_output).geturl()})'
        if source == SKILL_SOURCE:
            raise ValueError(f'Agent skill reference is missing from the bundle: {target}')
        has_checkout_links = True
        return label

    content = MARKDOWN_LINK.sub(rewrite_link, content)
    if has_checkout_links:
        heading, newline, rest = content.partition('\n')
        note = '\nSome examples, fixtures and related guides mentioned here require a Mitten source checkout.\n'
        content = heading + newline + note + rest
    return content


def bundle_cli(environment):
    resources = Path(environment['TARGET_BUILD_DIR']) / environment['UNLOCALIZED_RESOURCES_FOLDER_PATH']
    destination = resources / 'CLI/mitten'
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(bundled_wrapper())
    destination.chmod(0o755)

    skill = resources / 'AgentSkill/mitten'
    outputs = {SKILL_SOURCE: 'SKILL.md'}
    outputs.update((f'docs/{name}', f'references/{name}') for name in SKILL_REFERENCES)
    (skill / 'references').mkdir(parents=True, exist_ok=True)
    for source, relative in outputs.items():
        destination = skill / relative
        if destination.suffix == '.md':
            destination.write_text(bundled_markdown(source, outputs), encoding='utf-8')
        else:
            destination.write_bytes((ROOT / source).read_bytes())


if __name__ == '__main__':
    bundle_cli(os.environ)

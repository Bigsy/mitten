"""Prepare a signed, single-release Sparkle feed from the final GitHub ZIP."""
import argparse
from email.utils import formatdate
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from release_common import HOST, ROOT, developer_id_requirement

FEED = 'https://raw.githubusercontent.com/Bigsy/mitten/main/appcast.xml'
RELEASES = 'https://github.com/Bigsy/mitten/releases'
NS = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', NS)
SU = '{' + NS + '}'


def make_feed(info, public_key, tag, archive, published):
    version = info['CFBundleShortVersionString']
    build = int(info['CFBundleVersion'])
    if (not re.fullmatch(r'v' + re.escape(version) + r'(?:-beta\.[1-9][0-9]*)?', tag)
            or archive.name != f'Mitten-{tag}-macos-arm64.zip'):
        raise ValueError('Tag, ZIP name and app version must agree')
    if (info.get('CFBundleIdentifier') != HOST or info.get('SUFeedURL') != FEED
            or info.get('SUPublicEDKey') != public_key or not public_key
            or info.get('SURequireSignedFeed') is not True
            or info.get('SUVerifyUpdateBeforeExtraction') is not True):
        raise ValueError('Wrong app, update configuration or Keychain identity')
    previous = ET.parse(published).findall('./channel/item')
    if build <= max([9] + [int(item.findtext(SU + 'version')) for item in previous]):
        raise ValueError('Increase CURRENT_PROJECT_VERSION before publishing an update')

    rss = ET.Element('rss', version='2.0')
    channel = ET.SubElement(rss, 'channel')
    ET.SubElement(channel, 'title').text = 'Mitten'
    item = ET.SubElement(channel, 'item')
    for name, value in (
        ('title', f'Mitten {tag}'), ('pubDate', formatdate(usegmt=True)),
        ('link', f'{RELEASES}/tag/{tag}'), (SU + 'version', str(build)),
        (SU + 'shortVersionString', tag[1:]),
        (SU + 'minimumSystemVersion', info['LSMinimumSystemVersion']),
        (SU + 'hardwareRequirements', 'arm64'),
    ):
        ET.SubElement(item, name).text = value
    ET.SubElement(item, 'enclosure', url=f'{RELEASES}/download/{tag}/{archive.name}',
                              length=str(archive.stat().st_size), type='application/octet-stream')
    ET.indent(rss)
    return ET.ElementTree(rss)


def prepare(archive, tag, tools, output):
    def sparkle(tool, *args):
        return subprocess.check_output([tools / tool, '--account', HOST, *args], text=True).strip()

    with tempfile.TemporaryDirectory() as directory:
        app = Path(directory) / 'Mitten.app'
        subprocess.run(['ditto', '-x', '-k', archive, directory], check=True)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', '-R',
                        '=' + developer_id_requirement(), app], check=True)
        subprocess.run(['xcrun', 'stapler', 'validate', app], check=True)
        if not (app / 'Contents/Frameworks/Sparkle.framework/Sparkle').is_file():
            raise ValueError('Sparkle is missing from the release')
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        key = sparkle('generate_keys', '-p')
        feed = make_feed(info, key, tag, archive, ROOT / 'appcast.xml')
        signature = sparkle('sign_update', '-p', archive)
        sparkle('sign_update', '--verify', archive, signature)
        feed.find('./channel/item/enclosure').set(SU + 'edSignature', signature)
        candidate = Path(directory) / 'appcast.xml'
        feed.write(candidate, encoding='utf-8', xml_declaration=True)
        sparkle('sign_update', candidate)
        sparkle('sign_update', '--verify', candidate)
        with output.open('xb') as destination:
            destination.write(candidate.read_bytes())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tag')
    parser.add_argument('archive', type=Path)
    parser.add_argument('--tools', type=Path,
                        default=ROOT / 'DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    prepare(args.archive.resolve(), args.tag, args.tools, args.output)

from pathlib import Path
import plistlib
import tempfile
import unittest

from bridge_test_support import ROOT, load_script

updates = load_script('updates', 'Scripts/update_feed.py')


class UpdateFeedTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tag = 'v0.1.0-beta.2'
        self.archive = Path(temp.name) / f'Mitten-{self.tag}-macos-arm64.zip'
        self.archive.write_bytes(b'fixture')
        self.published = self.archive.with_name('appcast.xml')
        self.published.write_text('<rss><channel/></rss>')
        self.info = plistlib.loads((ROOT / 'Mitten/App/Info.plist').read_bytes())
        self.info.update(CFBundleIdentifier=updates.HOST, CFBundleVersion='10',
                         CFBundleShortVersionString='0.1.0', LSMinimumSystemVersion='26.0')
        self.key = self.info['SUPublicEDKey']

    def feed(self):
        return updates.make_feed(self.info, self.key, self.tag, self.archive, self.published)

    def test_beta_download_and_build_order(self):
        feed = self.feed()
        item = feed.find('./channel/item')
        self.assertEqual(item.findtext(updates.SU + 'version'), '10')
        self.assertEqual(item.findtext(updates.SU + 'minimumSystemVersion'), '26.0')
        self.assertEqual(item.find('enclosure').get('length'), '7')
        self.assertEqual(item.find('enclosure').get('url'),
                         'https://github.com/Bigsy/mitten/releases/download/v0.1.0-beta.2/'
                         'Mitten-v0.1.0-beta.2-macos-arm64.zip')
        feed.write(self.published)
        with self.assertRaisesRegex(ValueError, 'CURRENT_PROJECT_VERSION'):
            self.feed()

    def test_mismatched_release_inputs(self):
        for key, value in [('SUPublicEDKey', 'other'), ('SUFeedURL', 'https://example.org'),
                           ('SURequireSignedFeed', False), ('SUVerifyUpdateBeforeExtraction', False),
                           ('CFBundleVersion', '9'), ('CFBundleShortVersionString', '0.2.0'),
                           ('CFBundleIdentifier', 'com.hedworth.Mitten.Debug')]:
            with self.subTest(key=key), unittest.mock.patch.dict(self.info, {key: value}):
                with self.assertRaises(ValueError):
                    self.feed()

    def test_daily_checks_are_opt_in(self):
        self.assertIs(self.info['SUEnableAutomaticChecks'], False)
        self.assertEqual(self.info['SUScheduledCheckInterval'], 86400)
        self.assertIs(self.info['SUAllowsAutomaticUpdates'], False)
        self.assertIs(self.info['SUEnableSystemProfiling'], False)

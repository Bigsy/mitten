from pathlib import Path
import tempfile
import json
from unittest.mock import patch
import unittest

from bridge_test_support import load_script

bundle = load_script('bundle_runtime', 'Scripts/bundle-runtime.py')


class RuntimeBundleTests(unittest.TestCase):
    def test_corrupt_cached_archive_is_rejected_before_extraction(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            pin = json.loads((bundle.ROOT / 'Engine/Runtime/runtime.lock.json').read_text())
            cache = root / 'intermediates/CaptureRuntime'
            cache.mkdir(parents=True)
            (cache / (pin['archives']['arm64']['sha256'] + '.tar.gz')).write_bytes(b'not the pinned runtime')
            environment = {'ARCHS': 'arm64', 'PROJECT_TEMP_DIR': str(root / 'intermediates'),
                           'TARGET_BUILD_DIR': str(root / 'products'), 'WRAPPER_NAME': 'Mitten.app'}
            with patch.object(bundle.subprocess, 'run') as command:
                with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
                    bundle.bundle_runtime(environment)
                command.assert_not_called()
            self.assertFalse((root / 'products').exists())

    def test_unsupported_and_universal_builds_fail_before_downloading(self):
        for archs in ('armv7', 'x86_64', 'arm64 x86_64'):
            with self.subTest(archs=archs), self.assertRaisesRegex(ValueError, 'requires Apple silicon'):
                bundle.bundle_runtime({'ARCHS': archs})

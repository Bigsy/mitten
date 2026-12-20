import contextlib
import hashlib
import io
import json
from pathlib import Path
import shlex
import tempfile
import unittest
from unittest.mock import patch


from bridge_test_support import load_script

prepare = load_script('prepare_replacement_engine', 'Scripts/prepare-replacement-engine.py')


class ReplacementEngineTests(unittest.TestCase):
    def test_prepared_engine_is_selected_with_the_environment_variable(self):
        with tempfile.TemporaryDirectory(prefix='mitten engine ') as temporary:
            root = Path(temporary).resolve()
            module = 'Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so'
            host = root / 'Applications/Mitten.app'
            engine = root / 'rebuilt/mitmproxy.app'
            (host / 'Contents/Helpers/mitmproxy.app' / module).parent.mkdir(parents=True)
            (host / 'Contents/Helpers/mitmproxy.app' / module).write_bytes(b'host launcher')
            manifest = host / 'Contents/Resources/CaptureRuntime/single-app.json'
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({'launcher_protocol': 2,
                                            'extension_identifier': 'com.hedworth.Mitten.NetworkExtension',
                                            'module_sha256': hashlib.sha256(b'host launcher').hexdigest()}))
            (engine / module).parent.mkdir(parents=True)
            (engine / module).write_bytes(b'stock')
            (engine / 'Contents/MacOS').mkdir(parents=True)
            (engine / 'Contents/MacOS/mitmdump').write_bytes(b'')
            output = io.StringIO()
            with patch.object(prepare.subprocess, 'run') as run, contextlib.redirect_stdout(output):
                prepare.prepare(host, engine)
            self.assertTrue(run.called)
            self.assertEqual((engine / module).read_bytes(), b'host launcher')
            receipt = json.loads((engine / 'Contents/Resources/mitten-launcher.json').read_text())
            self.assertEqual(receipt, {'launcher_protocol': 2,
                                       'extension_identifier': 'com.hedworth.Mitten.NetworkExtension',
                                       'module_sha256': hashlib.sha256(b'host launcher').hexdigest()})
            lines = output.getvalue().splitlines()
            self.assertEqual(shlex.split(lines[-1]),
                             ['open', '--env', 'MITTEN_MITMDUMP=' + str(engine / 'Contents/MacOS/mitmdump'), str(host)])
            self.assertNotIn('Choose', output.getvalue())


    def test_only_a_recorded_module_for_this_provider_is_copied(self):
        module = 'Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so'
        for name, changes in (('stale protocol', {'launcher_protocol': 1}),
                              ('legacy provider', {'extension_identifier': 'com.hedworth.ProxyVM.PacketTunnel'}),
                              ('missing provider', {'extension_identifier': None}),
                              ('digest mismatch', {'module_sha256': '0' * 64}), ('no manifest', None)):
            with self.subTest(name), tempfile.TemporaryDirectory(prefix='mitten engine ') as temporary:
                root = Path(temporary).resolve()
                host, engine = root / 'Mitten.app', root / 'rebuilt/mitmproxy.app'
                (host / 'Contents/Helpers/mitmproxy.app' / module).parent.mkdir(parents=True)
                (host / 'Contents/Helpers/mitmproxy.app' / module).write_bytes(b'old launcher')
                if changes is not None:
                    record = {'launcher_protocol': 2, 'extension_identifier': 'com.hedworth.Mitten.NetworkExtension',
                              'module_sha256': hashlib.sha256(b'old launcher').hexdigest(), **changes}
                    (host / 'Contents/Resources/CaptureRuntime').mkdir(parents=True)
                    (host / 'Contents/Resources/CaptureRuntime/single-app.json').write_text(json.dumps(record))
                (engine / module).parent.mkdir(parents=True)
                (engine / module).write_bytes(b'stock')
                (engine / 'Contents/MacOS').mkdir(parents=True)
                (engine / 'Contents/MacOS/mitmdump').write_bytes(b'')
                with patch.object(prepare.subprocess, 'run'), self.assertRaises(ValueError):
                    prepare.prepare(host, engine)
                self.assertEqual((engine / module).read_bytes(), b'stock')
                self.assertFalse((engine / 'Contents/Resources/mitten-launcher.json').exists())


if __name__ == '__main__':
    unittest.main()

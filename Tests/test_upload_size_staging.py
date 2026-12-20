"""The Local Project upload-size record patches current sources by exact text
(Fixtures/local-project-upload-size/stage.py and stage_native.py). Stage both into scratch copies
here, so a change to an anchor fails make test instead of the next run of that record.
"""
import ast
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from .bridge_test_support import ROOT, load_script
else:
    with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
        from bridge_test_support import ROOT, load_script

stage = load_script("upload_size_stage", "Fixtures/local-project-upload-size/stage.py")
stage_native = load_script("upload_size_stage_native", "Fixtures/local-project-upload-size/stage_native.py")


class StagingTests(unittest.TestCase):
    def test_the_engine_addon_still_stages(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            staged, trace = Path(directory) / "mitten_events.py", Path(directory) / "trace"
            for options in ({}, {"native_limit": 65536, "trace": trace, "small_send_buffer": True}):
                with self.subTest(**{key: str(value) for key, value in options.items()}):
                    stage.stage(ROOT / "Engine/mitten_events.py", staged, **options)
                    source = staged.read_text()
                    ast.parse(source)
                    for sibling in (ROOT / "Engine").glob("mitten_*.py"):
                        ast.parse((Path(directory) / sibling.name).read_text())
                    self.assertIn("class UploadSizeFixtureBridge", source)
                    self.assertIn("UploadSizeFixtureBridge() if os.environ.get(\"MITTEN_FIXTURE_UPLOAD_TRACE\")", source)

    def test_the_debug_acceptance_driver_still_stages(self):
        source = stage_native.instrument((ROOT / stage_native.DRIVER).read_text())
        self.assertIn("app-heartbeat.tsv", source)
        self.assertIn('case "hold-inspector":', source)

    def test_a_moved_anchor_is_refused(self):
        with self.assertRaisesRegex(ValueError, "acceptance driver changed"):
            stage_native.instrument("")


if __name__ == "__main__":
    unittest.main()

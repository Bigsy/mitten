"""Mitten owns its two offline formats and is only an alternate viewer for HAR."""
import os
from pathlib import Path
import plistlib
import unittest

ROOT = Path(__file__).resolve().parents[1]


class DocumentTypesTests(unittest.TestCase):
    def test_capture_and_report_ownership_and_har_alternate_viewing_are_narrow(self):
        paths = [ROOT / "Mitten/App/Info.plist"]
        if os.environ.get("MITTEN_PROCESSED_INFO_PLIST"):
            paths.append(Path(os.environ["MITTEN_PROCESSED_INFO_PLIST"]))
        for path in paths:
            with self.subTest(plist=str(path)):
                data = plistlib.loads(path.read_bytes())
                native = "com.hedworth.mitten.capture"
                report = "com.hedworth.mitten.redacted-report"
                har = "com.hedworth.mitten.har"
                documents = data["CFBundleDocumentTypes"]
                self.assertEqual(len(documents), 3)
                self.assertEqual(documents[0], {
                    "CFBundleTypeName": "Mitten Capture", "CFBundleTypeRole": "Viewer",
                    "LSHandlerRank": "Owner", "LSItemContentTypes": [native],
                })
                self.assertEqual(documents[1], {
                    "CFBundleTypeName": "Mitten Redacted Report", "CFBundleTypeRole": "Viewer",
                    "LSHandlerRank": "Owner", "LSItemContentTypes": [report],
                })
                self.assertEqual(documents[2]["CFBundleTypeRole"], "Viewer")
                self.assertEqual(documents[2]["LSHandlerRank"], "Alternate")
                self.assertEqual(documents[2]["LSItemContentTypes"], [har])
                exported = data["UTExportedTypeDeclarations"]
                self.assertEqual([item["UTTypeIdentifier"] for item in exported], [native, report])
                self.assertEqual(exported[0]["UTTypeTagSpecification"], {"public.filename-extension": ["mitten"]})
                self.assertEqual(exported[1]["UTTypeConformsTo"], ["public.data", "public.content"])
                self.assertEqual(exported[1]["UTTypeTagSpecification"], {"public.filename-extension": ["mittenreport"]})
                imported = data["UTImportedTypeDeclarations"]
                self.assertEqual(len(imported), 1)
                self.assertEqual(imported[0]["UTTypeIdentifier"], har)
                self.assertEqual(imported[0]["UTTypeConformsTo"], ["public.json"])
                self.assertEqual(imported[0]["UTTypeTagSpecification"], {"public.filename-extension": ["har"]})
                self.assertNotIn("CFBundleURLTypes", data)


if __name__ == "__main__":
    unittest.main()

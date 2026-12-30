"""Guard the translation states checked by agent-preflight and macOS CI."""

import runpy
import unittest
from pathlib import Path

_preflight = runpy.run_path(str(Path(__file__).resolve().parents[1] / "agent-preflight.py"))
catalog_errors = _preflight["catalog_errors"]
info_plist_xcstrings_errors = _preflight["info_plist_xcstrings_errors"]


class CatalogCoverageTests(unittest.TestCase):
    def test_project_languages_require_completed_nonempty_units(self):
        entry = {"localizations": {"en": {"stringUnit": {"state": "translated", "value": "Allow Access"}}}}
        catalog = {"sourceLanguage": "en", "strings": {"service.mdict.resources.allow": entry}}
        for unit in (None, {"state": "new", "value": "Allow Access"},
                     {"state": "needs_review", "value": "Zugriff erlauben"}, {"state": "translated", "value": " "}):
            with self.subTest(unit=unit):
                if unit:
                    entry["localizations"]["de"] = {"stringUnit": unit}
                errors = catalog_errors(Path("Localizable.xcstrings"), catalog, {"en", "de"})
                self.assertEqual(len(errors), 1)
                self.assertIn("service.mdict.resources.allow", errors[0])
                self.assertIn("[de]", errors[0])

    def test_extracted_info_plist_source_exception_is_not_a_target_language_exemption(self):
        entry = {"extractionState": "extracted_with_value", "localizations": {
            lang: {"stringUnit": {"state": "new", "value": "Easydict"}} for lang in ("en", "de")
        }}
        catalog = {"sourceLanguage": "en", "strings": {"CFBundleName": entry}}
        errors = catalog_errors(Path("InfoPlist.xcstrings"), catalog, {"en", "de"})
        self.assertEqual(len(errors), 1)
        self.assertIn("[de]", errors[0])
        entry["localizations"]["de"]["stringUnit"]["state"] = "translated"
        self.assertFalse(catalog_errors(Path("InfoPlist.xcstrings"), catalog, {"en", "de"}))

    def test_info_plist_keys_must_exist_with_nonempty_localizations(self):
        plist = {
            "NSAppleEventsUsageDescription": "Execute AppleScript",
            "CFBundleDocumentTypes": [{"CFBundleTypeName": "Easydict Plugin"}],
            "UTImportedTypeDeclarations": [{"UTTypeDescription": "Easydict Plugin Package"}],
        }
        catalog = {
            "sourceLanguage": "en",
            "strings": {
                "NSAppleEventsUsageDescription": {
                    "localizations": {"en": {"stringUnit": {"state": "translated", "value": "Execute AppleScript"}}}
                },
                "Easydict Plugin": {},
            },
        }
        errors = info_plist_xcstrings_errors(
            Path("Easydict/App/Info.plist"),
            plist,
            Path("Easydict/App/InfoPlist.xcstrings"),
            catalog,
        )
        self.assertEqual(len(errors), 2)
        self.assertTrue(any("Easydict Plugin" in e and "empty localizations" in e for e in errors))
        self.assertTrue(any("Easydict Plugin Package" in e and "missing key" in e for e in errors))

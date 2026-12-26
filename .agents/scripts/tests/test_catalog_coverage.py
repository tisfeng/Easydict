"""Guard the translation states checked by agent-preflight and macOS CI."""

import runpy
import unittest
from pathlib import Path

catalog_errors = runpy.run_path(str(Path(__file__).resolve().parents[1] / "agent-preflight.py"))["catalog_errors"]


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

"""Regression checks for build evidence and executable product invalidation."""

import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import xcode_verification as verification


class VerificationTests(unittest.TestCase):
    def test_receipt_rejects_changed_untracked_inputs_plan_and_expiry(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for folder in ("Easydict", "EasydictTests", "Easydict.xcodeproj", "BuildTools"):
                (root / folder).mkdir()
            for name in (".swift-version", ".swiftformat", ".swiftlint.yml"):
                (root / name).touch()
            source = root / "Easydict/Example.swift"
            source.write_text("let n = 1")
            key = verification.fingerprint(root, [])
            self.assertTrue(key)
            record = root / "receipt"
            verification.publish(record, key)
            self.assertTrue(verification.matches(record, verification.fingerprint(root, [])))
            self.assertFalse(verification.matches(record, verification.fingerprint(root, ["-testPlan", "LocalEnvironment"])))
            source.write_text("let n = 2")
            self.assertFalse(verification.matches(record, verification.fingerprint(root, [])))
            os.utime(record, (1, 1))
            self.assertFalse(verification.matches(record, key))

    def test_replaced_or_missing_product_invalidates_local_tests(self):
        with tempfile.TemporaryDirectory() as directory:
            dd = Path(directory)
            products = dd / "Build/Products"
            app = products / "Debug/Easydict-debug.app/Contents"
            binary = app / "MacOS/Easydict-debug"
            tests = app / "PlugIns/EasydictTests.xctest/Contents/MacOS/EasydictTests"
            for path in (binary, tests, products / "Default.xctestrun"):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            original = verification.products_stamp(dd)
            self.assertTrue(original)
            tests.write_bytes(b"new")
            self.assertNotEqual(original, verification.products_stamp(dd))
            binary.unlink()
            self.assertIsNone(verification.products_stamp(dd))

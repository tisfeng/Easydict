"""Regression checks for build evidence and executable product invalidation."""

import os
import platform
import plistlib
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
            (root / "Easydict/.DS_Store").touch()
            (root / "Easydict.xcodeproj/xcuserdata").mkdir()
            (root / "Easydict.xcodeproj/xcuserdata/ui").touch()
            local = root / verification.LOCAL_CONFIG
            local.write_text("CODE_SIGN_STYLE = Automatic")
            self.assertEqual(key, verification.fingerprint(root, []))
            local.write_text("OTHER_SWIFT_FLAGS = -D OTHER")
            self.assertNotEqual(key, verification.fingerprint(root, []))
            local.unlink()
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

    def test_interleaved_builds_retain_other_keys_and_prune_oldest(self):
        with tempfile.TemporaryDirectory() as directory:
            paths = [Path(directory) / f"{i:064x}" for i in range(101)]
            for path in paths[:100]:
                verification.publish(path, path.name)
            oldest = paths[0].stat().st_mtime - 60
            os.utime(paths[0], (oldest, oldest))
            verification.record_build(paths[-1])
            self.assertFalse(paths[0].exists())
            self.assertTrue(all(verification.matches(p, p.name) for p in paths[1:]))

    def test_run_spec_rejects_wrong_plan_and_ambiguous_sdk(self):
        with tempfile.TemporaryDirectory() as directory:
            dd = Path(directory)
            products = dd / "Build/Products"
            products.mkdir(parents=True)
            name = f"Easydict_Default_macosx27.3-{platform.machine()}.xctestrun"
            spec = products / name
            target = dict(BlueprintName="EasydictTests", TestHostPath="__TESTROOT__/Debug/Easydict-debug.app",
                          TestBundlePath="__TESTHOST__/Contents/PlugIns/EasydictTests.xctest")
            for plan in ("LocalEnvironment", "Default"):
                spec.write_bytes(plistlib.dumps(dict(TestPlan=dict(Name=plan),
                                                     TestConfigurations=[dict(TestTargets=[target])])))
                expected = spec if plan == "Default" else None
                self.assertEqual(expected, verification.run_spec(dd, "Default"))
            (products / name.replace("27.3", "27.2")).touch()
            self.assertIsNone(verification.run_spec(dd, "Default"))

"""Tests for build cache fingerprinting, LRU pruning, and crash-safe Apple notarization."""
from __future__ import annotations
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from helpers import FakeRunner  # noqa: E402
from release_pkg import build  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError  # noqa: E402

class ReleaseBuildAndNotaryTests(unittest.TestCase):
    def test_fingerprint_normalization_pods_check_and_lru_pruning(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "Easydict.xcodeproj").mkdir()
            pbx = root / "Easydict.xcodeproj/project.pbxproj"
            pbx.write_text("MARKETING_VERSION = 2.27.0;\nCURRENT_PROJECT_VERSION = 64;\n", encoding="utf-8")
            pkg = root / "Easydict.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
            pkg.parent.mkdir(parents=True)
            pkg.write_text("{}\n", encoding="utf-8")
            args = dict(build_worktree=root, xcode_version="27.2", sdk_version="27.2", sdk_build_version="27B52",
                        scheme="Easydict", configuration="Release", destination="generic/platform=macOS",
                        team="45Z6V4YD5U", identity="Developer ID Application: Test", enable_cas="1", flags=["A=1"], env={})
            fp1 = build.compute_build_fingerprint(**args)
            pbx.write_text("MARKETING_VERSION = 2.28.0;\nCURRENT_PROJECT_VERSION = 65;\n", encoding="utf-8")
            self.assertEqual(fp1, build.compute_build_fingerprint(**args))
            # The persistent build worktree can keep ignored files across checkouts.
            pods = root / "Pods"
            pods.mkdir()
            (pods / ".DS_Store").touch()
            self.assertEqual(fp1, build.compute_build_fingerprint(**args))
            (root / "Podfile").touch()
            with self.assertRaises(ReleaseError):
                build.compute_build_fingerprint(**args)
            (root / "Podfile.lock").write_bytes(b"v1")
            (pods / "Manifest.lock").write_bytes(b"v2")
            with self.assertRaises(ReleaseError):
                build.compute_build_fingerprint(**args)
            (pods / "Manifest.lock").write_bytes(b"v1")
            self.assertNotEqual(fp1, build.compute_build_fingerprint(**args))
            with self.assertRaises(ReleaseError):
                build.compute_build_fingerprint(**{**args, "env": {"TOOLCHAINS": "custom"}})
            dd = root / "dd"
            dirs = [dd / (f"{i}" * 64) for i in range(4)]
            for idx, d in enumerate(dirs):
                d.mkdir(parents=True)
                os.utime(d, (1000 + idx, 1000 + idx))
            pruned = build.prune_derived_data(dd, dirs[0].name, keep_count=2)
            self.assertEqual(set(pruned), {dirs[1].name, dirs[2].name})
            self.assertTrue(dirs[0].is_dir() and dirs[3].is_dir())
    def test_notarize_artifact_recovery_prevents_duplicate_submit_and_preserves_no_proxy(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ctx = ReleaseContext(source_root=root, version="7.8.9", env={"NO_PROXY": "*", "EASYDICT_NOTARY_POLL_INTERVAL": "0"})
            ctx.ensure_layout()
            ctx.state.section("release")["version_commit"] = "a" * 40
            self.assertEqual(build.upload_env({"NO_PROXY": "*"}, "NOTARY", "s3.example.com")["NO_PROXY"], "*")
            calls: list[list[str]] = []
            def fake_submit_timeout(cmd: list[str]) -> tuple[int, str, str]:
                calls.append(cmd)
                if cmd[:3] == ["asc", "notarization", "submit"]:
                    return 124, "", "timeout"
                if cmd[:3] == ["asc", "notarization", "list"]:
                    return 0, json.dumps({"data": []}), ""
                return 0, "", ""
            ctx.runner = FakeRunner(fake_submit_timeout)
            with self.assertRaises(build.NotarizeError):
                build.notarize_artifact(ctx, "app", "zip", "id1", lambda p: p.write_bytes(b"zip"))
            self.assertEqual(ctx.state.section("notarization")["app"]["status"], "submitting")
            # Resume finds the submission in list and polls to Accepted WITHOUT calling submit again!
            up_name = Path(ctx.state.section("notarization")["app"]["upload_path"]).name
            def fake_resume(cmd: list[str]) -> tuple[int, str, str]:
                calls.append(cmd)
                if cmd[:3] == ["asc", "notarization", "list"]:
                    return 0, json.dumps({"data": [{"id": "sub-1", "attributes": {"name": up_name, "status": "In Progress", "createdDate": ctx.state.section("notarization")["app"]["started_at"]}}]}), ""
                if cmd[:3] == ["asc", "notarization", "status"]:
                    return 0, json.dumps({"data": {"id": "sub-1", "attributes": {"status": "Accepted"}}}), ""
                return 0, "", ""
            ctx.runner = FakeRunner(fake_resume)
            rec = build.notarize_artifact(ctx, "app", "zip", "id1", lambda p: (_ for _ in ()).throw(AssertionError("should not rebuild")))
            self.assertEqual(rec["status"], "Accepted")
            self.assertEqual(sum(1 for c in calls if c[:3] == ["asc", "notarization", "submit"]), 1)
            # Rejection fetches log and fails closed
            def fake_reject(cmd: list[str]) -> tuple[int, str, str]:
                if cmd[:3] == ["asc", "notarization", "submit"]:
                    return 0, json.dumps({"data": {"id": "sub-2", "attributes": {"status": "Invalid"}}}), ""
                if cmd[:3] == ["asc", "notarization", "log"]:
                    Path(cmd[cmd.index("--path") + 1]).write_text("{\"issues\":[]}", encoding="utf-8")
                    return 0, "{}", ""
                return 0, "", ""
            ctx.runner = FakeRunner(fake_reject)
            with self.assertRaises(build.NotarizeError):
                build.notarize_artifact(ctx, "dmg", "dmg", "id2", lambda p: p.write_bytes(b"dmg"))
            self.assertEqual(ctx.state.section("notarization")["dmg"]["status"], "Invalid")
if __name__ == "__main__":
    unittest.main()

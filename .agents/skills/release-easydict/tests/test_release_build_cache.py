#!/usr/bin/env python3
"""In-process tests for build_cache, version bump, archive clean fallback, CAS metrics, and prewarm."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
ROOT = TESTS_DIR.parents[3]
PREWARM_SCRIPT = ROOT / ".agents/scripts/prewarm-source-packages.py"
WORKFLOW_JSON = SCRIPTS_DIR / "asc-workflow.json"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import helpers  # noqa: E402
from release_pkg import build_cache  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, configure_sparkle_signing_env  # noqa: E402
from release_pkg.locks import acquire_build_cache_lock  # noqa: E402


class ReleaseBuildCacheTests(unittest.TestCase):
    def _make_build_worktree(self, wt: Path) -> Path:
        (wt / "Easydict.xcodeproj").mkdir(parents=True, exist_ok=True)
        (wt / "Easydict.xcworkspace/xcshareddata/swiftpm").mkdir(parents=True, exist_ok=True)
        (wt / "Easydict.xcodeproj/project.pbxproj").write_text(
            "MARKETING_VERSION = 1.0.0;\nCURRENT_PROJECT_VERSION = 1;\n", encoding="utf-8"
        )
        (wt / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved").write_text('{"pins":[]}\n', encoding="utf-8")
        (wt / "Easydict.xcconfig").write_text('#include "Shared.xcconfig"\nSWIFT_VERSION = 6.0\n', encoding="utf-8")
        (wt / "Shared.xcconfig").write_text("MACOSX_DEPLOYMENT_TARGET = 13.0\n", encoding="utf-8")
        return wt

    def test_fingerprint_normalization_overrides_and_pods_parity(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            wt = self._make_build_worktree(tmp / "build-wt")
            kw = dict(
                build_worktree=wt, xcode_version="Xcode 27.2", sdk_version="27.2", sdk_build_version="27B52",
                scheme="Easydict", configuration="Release", destination="generic/platform=macOS",
                team="T1", identity="ID", enable_cas="1", flags=["A=1"], env={},
            )
            fp1 = build_cache.compute_build_fingerprint(**kw)
            # Version/build bump in pbxproj must NOT invalidate fingerprint
            (wt / "Easydict.xcodeproj/project.pbxproj").write_text(
                "MARKETING_VERSION = 2.29.0;\nCURRENT_PROJECT_VERSION = 99;\n", encoding="utf-8"
            )
            self.assertEqual(build_cache.compute_build_fingerprint(**kw), fp1)
            # Included xcconfig change DOES invalidate fingerprint
            (wt / "Shared.xcconfig").write_text("MACOSX_DEPLOYMENT_TARGET = 14.0\n", encoding="utf-8")
            self.assertNotEqual(build_cache.compute_build_fingerprint(**kw), fp1)
            # Disallowed env vars fail closed
            with self.assertRaisesRegex(ReleaseError, "XCODE_XCCONFIG_FILE"):
                build_cache.compute_build_fingerprint(**{**kw, "env": {"XCODE_XCCONFIG_FILE": "/tmp/x.xcconfig"}})
            # Pods lock mismatch fails closed
            (wt / "Podfile.lock").write_text("PODS: [A]\n", encoding="utf-8")
            (wt / "Pods").mkdir()
            (wt / "Pods/Manifest.lock").write_text("PODS: [B]\n", encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "Podfile.lock differs"):
                build_cache.compute_build_fingerprint(**kw)

    def test_lru_prune_touch_usage_and_cas_metrics(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            src = Path(d)
            dd_root = src / ".tmp/release/cache/derived-data"
            dd_root.mkdir(parents=True)
            fps = [f"{i:064x}" for i in range(1, 5)]
            for idx, fp in enumerate(fps):
                p = dd_root / fp
                p.mkdir()
                marker = build_cache.touch_usage(src, dd_root, p)
                os.utime(marker, (1000 + idx * 10, 1000 + idx * 10))
            summary = build_cache.prune_derived_data(
                source_root=src, derived_data_root=dd_root, active_fingerprint=fps[0], keep_count=2
            )
            self.assertEqual(summary["pruned_count"], 2)
            self.assertTrue((dd_root / fps[0]).is_dir() and (dd_root / fps[3]).is_dir())
            self.assertFalse((dd_root / fps[1]).exists())

            # CAS parser states: disabled, missing, zero_tasks, parsed
            log = src / "arc.log"
            self.assertEqual(build_cache.parse_cas_metrics(log, cas_enabled=False)["metrics_status"], "disabled")
            self.assertEqual(build_cache.parse_cas_metrics(log, cas_enabled=True)["metrics_status"], "missing")
            log.write_text("CompilationCacheMetrics\nnote: 0 hits / 0 cacheable tasks\n", encoding="utf-8")
            self.assertEqual(build_cache.parse_cas_metrics(log, cas_enabled=True)["metrics_status"], "zero_tasks")
            log.write_text("CompilationCacheMetrics\nnote: 12 hits / 16 cacheable tasks (75.0%)\n", encoding="utf-8")
            parsed = build_cache.parse_cas_metrics(log, cas_enabled=True)
            self.assertEqual((parsed["metrics_status"], parsed["cas_hit_percent"]), ("parsed", 75.0))

    def test_archive_clean_fallback_and_nonblocking_post_archive_warnings(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d).resolve()
            repo = tmp / "repo"
            rel_dir = repo / ".tmp/release/7.8.9"
            wt = rel_dir / "worktree"
            self._make_build_worktree(wt)
            (wt / ".agents/scripts").mkdir(parents=True)
            (wt / ".agents/scripts/prewarm-source-packages.py").write_text("import sys; sys.exit(0)\n", encoding="utf-8")
            (rel_dir / "state").mkdir(parents=True)
            vc = "a" * 40
            (rel_dir / "state/release.env").write_text(
                f"RELEASE_SAVED_VERSION=7.8.9\nRELEASE_SAVED_BUILD=42\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={vc}\n",
                encoding="utf-8",
            )
            calls: list[list[str]] = []
            arc_calls = 0

            def fake_run(cmd: list[str], **_kw) -> subprocess.CompletedProcess[str]:
                nonlocal arc_calls
                calls.append(list(cmd))
                if cmd[:2] == ["git", "-C"]:
                    sub = cmd[3]
                    if sub == "rev-parse":
                        return subprocess.CompletedProcess(cmd, 0, f"{vc}\n", "")
                    if sub == "worktree":
                        return subprocess.CompletedProcess(cmd, 0, f"worktree {repo}\nworktree {repo / '.tmp/release/cache/worktree'}\n", "")
                    if sub == "status":
                        return subprocess.CompletedProcess(cmd, 0, "", "")
                    if sub == "checkout":
                        return subprocess.CompletedProcess(cmd, 0, "", "")
                if cmd[:2] == ["xcodebuild", "-version"]:
                    return subprocess.CompletedProcess(cmd, 0, "Xcode 27.2\n", "")
                if cmd[:2] == ["xcrun", "--sdk"]:
                    return subprocess.CompletedProcess(cmd, 0, "27.2\n", "")
                if cmd[:3] == ["asc", "xcode", "archive"]:
                    arc_calls += 1
                    dd_arg = next(a.split("=", 1)[1] for a in cmd if a.startswith("--xcodebuild-flag=/") or a.startswith("-derivedDataPath") is False and ".tmp/release/cache/derived-data/" in a)
                    if arc_calls == 1:
                        return subprocess.CompletedProcess(cmd, 1, "incremental failed\n", "")
                    # Clean fallback succeeds & populates Sparkle + archive
                    (rel_dir / "Easydict.xcarchive").mkdir(parents=True, exist_ok=True)
                    gen = Path(dd_arg) / "SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
                    gen.parent.mkdir(parents=True, exist_ok=True)
                    gen.write_text("#!/bin/sh\n", encoding="utf-8")
                    gen.chmod(0o755)
                    return subprocess.CompletedProcess(cmd, 0, "CompilationCacheMetrics\nnote: 5 hits / 10 cacheable tasks (50.0%)\n", "")
                return subprocess.CompletedProcess(cmd, 0, "", "")

            # Copy minimal files into build_worktree since git worktree add is faked
            self._make_build_worktree(repo / ".tmp/release/cache/worktree")
            (repo / ".tmp/release/cache/worktree/.agents/scripts").mkdir(parents=True)
            (repo / ".tmp/release/cache/worktree/.agents/scripts/prewarm-source-packages.py").write_text("", encoding="utf-8")

            ctx = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": "7.8.9", "CHANNEL": "beta"}, runner=fake_run)
            build_cache.step_archive_application(ctx)
            self.assertEqual(arc_calls, 2)
            self.assertTrue((rel_dir / "tools/sparkle/generate_appcast").is_file())
            self.assertEqual((rel_dir / "tools/sparkle/.staged-commit").read_text(encoding="utf-8").strip(), vc)
            metrics = json.loads((rel_dir / "state/cas-metrics.json").read_text(encoding="utf-8"))
            self.assertEqual((metrics["archive_mode"], metrics["cas_hit_percent"]), ("clean-fallback", 50.0))

    def test_build_lock_sparkle_cred_workflow_and_prewarm_guards(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d).resolve()
            repo = tmp / "repo"
            (repo / ".git").mkdir(parents=True)
            # Build cache lock prevents concurrent holder
            with acquire_build_cache_lock(repo, "7.8.9"):
                with self.assertRaisesRegex(ReleaseError, "release build cache is locked"):
                    with acquire_build_cache_lock(repo, "7.8.9"):
                        pass
            # Sparkle key permissions enforcement
            key_dir = tmp / "creds"
            key_dir.mkdir(mode=0o700)
            key_file = key_dir / "sparkle.key"
            key_file.write_text("secret\n", encoding="utf-8")
            key_file.chmod(0o644)
            with self.assertRaisesRegex(ReleaseError, "mode 600"):
                configure_sparkle_signing_env({"SPARKLE_PRIVATE_KEY_FILE": str(key_file)})
            key_file.chmod(0o600)
            self.assertEqual(configure_sparkle_signing_env({"SPARKLE_PRIVATE_KEY_FILE": str(key_file)}), key_file)
            # Workflow has no Sentry steps
            wf_text = WORKFLOW_JSON.read_text(encoding="utf-8")
            self.assertNotIn("sentry", wf_text.lower())
            # Prewarm rejects extra args without mkdir
            res = subprocess.run(["python3", str(PREWARM_SCRIPT), "a", "b"], capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 2)


if __name__ == "__main__":
    unittest.main()

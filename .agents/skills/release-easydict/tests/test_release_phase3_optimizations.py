"""Comprehensive unit and resilience tests for Phase 3 release optimizations."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[4]
SCRIPTS = ROOT / ".agents/skills/release-easydict/scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import release_build_cache  # noqa: E402
import release_common  # noqa: E402
import release_content  # noqa: E402
import release_issues  # noqa: E402
import release_lock  # noqa: E402
import release_manifest  # noqa: E402
import release_notarize  # noqa: E402
import release_notes  # noqa: E402


def load_script_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def run(command, *, cwd=None, env=None, check=True):
    result = subprocess.run(
        command,
        cwd=cwd,
        env=env,
        check=False,
        text=True,
        capture_output=True,
    )
    if check and result.returncode != 0:
        raise AssertionError(
            f"command failed ({result.returncode}): {command}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


class TestPhase3CommonModule(unittest.TestCase):
    def test_common_module_preserves_contracts_edge_cases_and_xml_bytes(self) -> None:
        release_cleanup = load_script_module("release_cleanup_mod", "release-cleanup.py")
        release_completion = load_script_module("release_completion_mod", "release-completion.py")
        release_notes_sync = load_script_module("release_notes_sync_mod", "release-notes-sync.py")
        release_appcast = load_script_module("release_appcast_mod", "release-appcast.py")
        release_public = load_script_module("release_public_mod", "release-public.py")

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)

            # Empty/missing files and UTF-8 JSON contract
            self.assertIsNone(release_common.optional_json_object(tmp / "missing.json"))
            self.assertEqual(release_common.read_env_file(tmp / "missing.env"), {})

            utf8_json = tmp / "utf8.json"
            release_common.atomic_write_json(utf8_json, {"msg": "中文状态"})
            self.assertEqual(
                release_cleanup.read_json(utf8_json),
                {"msg": "中文状态"},
            )

            # Atomic write failure keeps prior file contents intact
            target = tmp / "keep.json"
            target.write_text('{"keep": true}\n', encoding="utf-8")
            with self.assertRaises(TypeError):
                release_common.atomic_write_json(target, {"bad": object()})  # type: ignore[arg-type]
            self.assertEqual(target.read_text(encoding="utf-8"), '{"keep": true}\n')

            # Error wrapping per caller
            bad_json = tmp / "bad.json"
            bad_json.write_text("{not json", encoding="utf-8")
            with self.assertRaises(release_cleanup.CleanupError):
                release_cleanup.read_json(bad_json)
            with self.assertRaises(release_notes.ReleaseNotesError):
                release_notes.read_json(bad_json)
            with self.assertRaises(release_issues.ReleaseIssueError):
                release_issues.read_json(bad_json)

            non_obj = tmp / "list.json"
            non_obj.write_text("[1, 2]\n", encoding="utf-8")
            with self.assertRaises(release_cleanup.CleanupError):
                release_cleanup.read_json(non_obj)

            # Env reading: strict in manifest, forgiving in cleanup & completion, empty quoted value
            env_path = tmp / "sample.env"
            env_path.write_text(
                "# comment\nEMPTY=''\nGOOD=hello\nBAD='unterminated\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                release_manifest.read_env(env_path)
            self.assertEqual(
                release_cleanup.read_env(env_path),
                {"EMPTY": "", "GOOD": "hello"},
            )
            self.assertEqual(
                release_completion.read_env_dict(env_path),
                {"EMPTY": "", "GOOD": "hello"},
            )

            # Exclusive preview creation allows only one winner
            preview = tmp / "preview.json"
            self.assertTrue(
                release_notes_sync.create_preview_file_exclusive(preview, {"status": "preview"})
            )
            self.assertFalse(
                release_notes_sync.create_preview_file_exclusive(preview, {"status": "preview"})
            )

            # Sparkle XML serialization matches identically across appcast & sync-notes
            xml_source = (
                '<?xml version="1.0" encoding="utf-8"?>'
                '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">'
                "<channel><item><title>2.28.0</title>"
                "<sparkle:shortVersionString>2.28.0</sparkle:shortVersionString>"
                "</item></channel></rss>"
            )
            tree_a = ET.ElementTree(ET.fromstring(xml_source))
            tree_b = ET.ElementTree(ET.fromstring(xml_source))
            appcast_out = tmp / "appcast.xml"
            release_appcast.write_appcast(tree_a, appcast_out)
            sync_bytes = release_notes_sync.write_appcast(tree_b)
            self.assertEqual(appcast_out.read_bytes(), sync_bytes)
            text = sync_bytes.decode("utf-8")
            self.assertTrue(
                text.startswith('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n')
            )
            self.assertIn("xmlns:sparkle=", text)
            self.assertIn("<sparkle:shortVersionString>2.28.0</sparkle:shortVersionString>", text)

            # Public sha256 matches common file_sha256
            sample_bin = tmp / "blob.bin"
            sample_bin.write_bytes(b"easydict-phase3-blob")
            self.assertEqual(
                release_public.sha256(sample_bin),
                release_common.file_sha256(sample_bin),
            )
            self.assertEqual(
                release_content.sha256_text(text="abc"),
                release_common.sha256_text("abc"),
            )
            bad_utf8 = tmp / "bad-utf8.json"
            bad_utf8.write_bytes(b"\xff\xfe")
            with self.assertRaises(UnicodeDecodeError):
                release_notes.read_json(bad_utf8)
            with self.assertRaises(UnicodeDecodeError):
                release_issues.read_json(bad_utf8)

    def test_tooling_digest_includes_phase3_modules_and_blocks_stale_resume(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            repo = Path(tmpdir) / "repo"
            scripts_dst = repo / ".agents/skills/release-easydict/scripts"
            assets_dst = repo / ".agents/skills/release-easydict/assets"
            scripts_dst.parent.mkdir(parents=True)
            shutil.copytree(SCRIPTS, scripts_dst)
            shutil.copytree(ROOT / ".agents/skills/release-easydict/assets", assets_dst)
            (repo / ".agents/skills/git-commit/scripts").mkdir(parents=True)
            shutil.copy2(
                ROOT / ".agents/skills/git-commit/scripts/branch_name.py",
                repo / ".agents/skills/git-commit/scripts/branch_name.py",
            )

            base_digest = release_manifest.compute_tooling_digest(repo, scripts_dst)
            (scripts_dst / "release_common.py").write_text(
                (scripts_dst / "release_common.py").read_text(encoding="utf-8") + "\n# mutated\n",
                encoding="utf-8",
            )
            mutated_digest = release_manifest.compute_tooling_digest(repo, scripts_dst)
            self.assertNotEqual(base_digest, mutated_digest)

            # Prepare manifest stamped with old Phase 2 digest, then verify Phase 3 blocks resume
            asc_dir = repo / ".tmp/release/asc"
            wf_path = asc_dir / "asc-workflow-9.0.0-test.json"
            wf_path.parent.mkdir(parents=True, exist_ok=True)
            wf_path.write_text('{"workflows":{}}\n', encoding="utf-8")
            attempt_id = release_manifest.ensure_attempt_id(repo / ".tmp/release/9.0.0", mode="new")
            manifest = {
                "schema_version": 1,
                "run_id": "draft-stale-phase2",
                "version": "9.0.0",
                "workflow": "draft",
                "channel": "beta",
                "draft_mode": "normal",
                "build_number": "",
                "force_clean": "0",
                "attempt_id": attempt_id,
                "workflow_file": str(wf_path),
                "workflow_sha256": release_common.file_sha256(wf_path),
                "tooling_sha256": "0" * 64,
                "asc_version": "7.13.0",
                "source_root": str(repo.resolve()),
                "repository": "tisfeng/Easydict",
                "remote": "origin",
                "dev_branch": "dev",
                "main_branch": "main",
                "bound_at": release_common.now_iso8601(),
            }
            release_common.atomic_write_json(
                release_manifest.manifest_path_for(asc_dir, "draft-stale-phase2"),
                manifest,
            )
            with self.assertRaises(release_manifest.ManifestError):
                release_manifest.verify_manifest_identity(
                    repo,
                    "draft-stale-phase2",
                    script_dir=scripts_dst,
                    expected_version="9.0.0",
                )

            # Legacy completion record without build_metrics remains readable
            legacy_completion = repo / ".tmp/release/asc/completion/publish-legacy.json"
            release_common.atomic_write_json(
                legacy_completion,
                {"schema_version": 2, "run_id": "publish-legacy", "version": "2.28.0"},
            )
            loaded = release_common.read_json_object(legacy_completion)
            self.assertNotIn("build_metrics", loaded)


class TestPhase3BuildCacheAndCAS(unittest.TestCase):
    def _create_build_worktree(self, root: Path) -> Path:
        wt = root / "build-worktree"
        (wt / "Easydict.xcodeproj/xcshareddata/xcschemes").mkdir(parents=True)
        (wt / "Easydict.xcworkspace/xcshareddata/swiftpm").mkdir(parents=True)
        (wt / "Easydict.xcworkspace/xcshareddata/xcschemes").mkdir(parents=True)
        (wt / "Pods/Pods.xcodeproj").mkdir(parents=True)
        (wt / "Pods/Target Support Files/Pods-Easydict").mkdir(parents=True)
        (wt / ".agents/skills/release-easydict/scripts").mkdir(parents=True)
        (wt / ".agents/skills/release-easydict/assets").mkdir(parents=True)

        (wt / "Easydict.xcodeproj/project.pbxproj").write_text(
            "MARKETING_VERSION = 2.28.0;\nCURRENT_PROJECT_VERSION = 71;\nSWIFT_VERSION = 5.0;\n",
            encoding="utf-8",
        )
        (wt / "Easydict.xcodeproj/xcshareddata/xcschemes/Easydict.xcscheme").write_text(
            "<Scheme version='1.7'/>\n", encoding="utf-8"
        )
        (wt / "Easydict.xcworkspace/contents.xcworkspacedata").write_text(
            "<Workspace version='1.0'/>\n", encoding="utf-8"
        )
        (wt / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved").write_text(
            '{"pins":[]}\n', encoding="utf-8"
        )
        (wt / "Easydict.xcconfig").write_text("DEVELOPMENT_TEAM = 45Z6V4YD5U\n", encoding="utf-8")
        (wt / "Podfile").write_text("target 'Easydict' do\nend\n", encoding="utf-8")
        (wt / "Podfile.lock").write_text("PODS:\n  - Alamofire (5.0)\n", encoding="utf-8")
        (wt / "Pods/Manifest.lock").write_text("PODS:\n  - Alamofire (5.0)\n", encoding="utf-8")
        (wt / "Pods/Pods.xcodeproj/project.pbxproj").write_text("pods pbxproj v1\n", encoding="utf-8")
        (wt / "Pods/Target Support Files/Pods-Easydict/Pods-Easydict.release.xcconfig").write_text(
            "OTHER_LDFLAGS = -ObjC\n", encoding="utf-8"
        )
        (wt / "Pods/Target Support Files/Pods-Easydict/Pods-Easydict-frameworks.sh").write_text(
            "#!/bin/sh\n", encoding="utf-8"
        )
        (
            wt / "Pods/Target Support Files/Pods-Easydict/Pods-Easydict-frameworks-Release-input-files.xcfilelist"
        ).write_text("input1\n", encoding="utf-8")
        (
            wt / "Pods/Target Support Files/Pods-Easydict/Pods-Easydict-frameworks-Release-output-files.xcfilelist"
        ).write_text("output1\n", encoding="utf-8")
        (wt / ".agents/skills/release-easydict/scripts/asc-workflow.json").write_text("{}\n", encoding="utf-8")
        (wt / ".agents/skills/release-easydict/scripts/release-common.sh").write_text("# v1\n", encoding="utf-8")
        (wt / ".agents/skills/release-easydict/scripts/release-build.sh").write_text("# v1\n", encoding="utf-8")
        (wt / ".agents/skills/release-easydict/assets/export-options.plist").write_text("<plist/>\n", encoding="utf-8")
        return wt

    def _fingerprint(self, wt: Path, **overrides) -> str:
        params = dict(
            build_worktree=wt,
            xcode_version="Xcode 27.2\nBuild version 27B52",
            sdk_version="27.2",
            sdk_build_version="26B118",
            scheme="Easydict",
            configuration="Release",
            destination="generic/platform=macOS",
            team="45Z6V4YD5U",
            identity="Developer ID Application: Test",
            enable_cas="1",
            flags=["DEPLOYMENT_POSTPROCESSING=YES", "ENABLE_DEBUG_DYLIB=NO"],
        )
        params.update(overrides)
        return release_build_cache.compute_build_fingerprint(**params)

    def test_scoped_fingerprint_invariance_sensitivity_and_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            wt = self._create_build_worktree(Path(tmpdir))
            base = self._fingerprint(wt)

            # Invariant changes must NOT invalidate DerivedData cache
            (wt / "Easydict.xcodeproj/project.pbxproj").write_text(
                "MARKETING_VERSION = 2.29.0;\nCURRENT_PROJECT_VERSION = 999;\nSWIFT_VERSION = 5.0;\n",
                encoding="utf-8",
            )
            (wt / ".agents/skills/release-easydict/scripts/asc-workflow.json").write_text(
                '{"edited": true}\n', encoding="utf-8"
            )
            (wt / ".agents/skills/release-easydict/scripts/release-common.sh").write_text(
                "# heavily edited release script\n", encoding="utf-8"
            )
            (wt / ".agents/skills/release-easydict/scripts/release-build.sh").write_text(
                "# edited build script\n", encoding="utf-8"
            )
            (wt / ".agents/skills/release-easydict/assets/export-options.plist").write_text(
                "<plist><dict><key>foo</key><string>bar</string></dict></plist>\n",
                encoding="utf-8",
            )
            (wt / "Podfile").write_text("target 'Easydict' do # comment\nend\n", encoding="utf-8")
            self.assertEqual(self._fingerprint(wt), base)

            # Sensitive changes MUST change fingerprint
            self.assertNotEqual(self._fingerprint(wt, xcode_version="Xcode 27.3\nBuild 27C1"), base)
            self.assertNotEqual(self._fingerprint(wt, sdk_version="27.3"), base)
            self.assertNotEqual(self._fingerprint(wt, sdk_build_version="26C999"), base)
            self.assertNotEqual(self._fingerprint(wt, scheme="EasydictOther"), base)
            self.assertNotEqual(self._fingerprint(wt, enable_cas="0"), base)
            self.assertNotEqual(
                self._fingerprint(wt, flags=["DEPLOYMENT_POSTPROCESSING=NO"]), base
            )

            # Additional sibling Pod target Release xcconfig must affect fingerprint
            masonry_dir = wt / "Pods/Target Support Files/Masonry"
            masonry_dir.mkdir(parents=True)
            masonry_cfg = masonry_dir / "Masonry.release.xcconfig"
            masonry_cfg.write_text("GCC_PREPROCESSOR_DEFINITIONS = POD1\n", encoding="utf-8")
            with_masonry = self._fingerprint(wt)
            self.assertNotEqual(with_masonry, base)
            masonry_cfg.write_text("GCC_PREPROCESSOR_DEFINITIONS = POD2\n", encoding="utf-8")
            self.assertNotEqual(self._fingerprint(wt), with_masonry)
            shutil.rmtree(masonry_dir)
            self.assertEqual(self._fingerprint(wt), base)

            # Podfile.lock without Pods/Manifest.lock fails closed
            manifest_lock_bak = (wt / "Pods/Manifest.lock").read_bytes()
            (wt / "Pods/Manifest.lock").unlink()
            with self.assertRaises(release_build_cache.BuildCacheError):
                self._fingerprint(wt)
            (wt / "Pods/Manifest.lock").write_bytes(manifest_lock_bak)

            checks = [
                ("Easydict.xcodeproj/project.pbxproj", "MARKETING_VERSION = 2.29.0;\nCURRENT_PROJECT_VERSION = 999;\nSWIFT_VERSION = 6.0;\n"),
                ("Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved", '{"pins":[{"identity":"x"}]}\n'),
                ("Easydict.xcworkspace/contents.xcworkspacedata", "<Workspace version='1.1'/>\n"),
                ("Easydict.xcodeproj/xcshareddata/xcschemes/Easydict.xcscheme", "<Scheme version='1.8'/>\n"),
                ("Easydict.xcconfig", "DEVELOPMENT_TEAM = NEWTEAM123\n"),
                ("Pods/Pods.xcodeproj/project.pbxproj", "pods pbxproj v2\n"),
                ("Pods/Target Support Files/Pods-Easydict/Pods-Easydict.release.xcconfig", "OTHER_LDFLAGS = -all_load\n"),
                ("Pods/Target Support Files/Pods-Easydict/Pods-Easydict-frameworks.sh", "#!/bin/sh\necho v2\n"),
            ]
            for rel, new_text in checks:
                path = wt / rel
                old_text = path.read_text(encoding="utf-8")
                path.write_text(new_text, encoding="utf-8")
                self.assertNotEqual(self._fingerprint(wt), base, f"{rel} did not bust cache")
                path.write_text(old_text, encoding="utf-8")

            # Podfile.lock / Pods/Manifest.lock mismatch fails closed
            (wt / "Podfile.lock").write_text("PODS:\n  - Alamofire (5.1)\n", encoding="utf-8")
            with self.assertRaises(release_build_cache.BuildCacheError):
                self._fingerprint(wt)
            (wt / "Pods/Manifest.lock").write_text("PODS:\n  - Alamofire (5.1)\n", encoding="utf-8")
            self.assertNotEqual(self._fingerprint(wt), base)

            # Disallowed ambient build overrides fail closed
            old_xcconfig = os.environ.get("XCODE_XCCONFIG_FILE")
            os.environ["XCODE_XCCONFIG_FILE"] = "/tmp/override.xcconfig"
            try:
                with self.assertRaises(release_build_cache.BuildCacheError):
                    self._fingerprint(wt)
            finally:
                if old_xcconfig is None:
                    os.environ.pop("XCODE_XCCONFIG_FILE", None)
                else:
                    os.environ["XCODE_XCCONFIG_FILE"] = old_xcconfig

    def test_bash32_xcodebuild_failure_is_not_masked(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            wt = self._create_build_worktree(tmp)
            stub_bin = tmp / "bin"
            stub_bin.mkdir()
            xb = stub_bin / "xcodebuild"
            xb.write_text("#!/bin/sh\necho 'broken xcodebuild' >&2\nexit 17\n", encoding="utf-8")
            xb.chmod(0o755)
            env = os.environ.copy()
            env.update(
                {
                    "PATH": f"{stub_bin}:{env['PATH']}",
                    "RELEASE_SOURCE_ROOT": str(ROOT),
                    "VERSION": "8.9.0",
                    "CHANNEL": "beta",
                }
            )
            res = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; source "$1"; RELEASE_BUILD_WORKTREE="$2"; calculate_release_build_fingerprint',
                    "bash",
                    str(SCRIPTS / "release-common.sh"),
                    str(wt),
                ],
                cwd=tmp,
                env=env,
                check=False,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("failed to query Xcode version", res.stderr)
            self.assertEqual(res.stdout.strip(), "")

    def test_derived_data_lru_pruning_protects_active_symlinks_and_non_hex(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            source_root = tmp / "repo"
            dd_root = source_root / ".tmp/release/cache/derived-data"
            dd_root.mkdir(parents=True)
            cas_dir = source_root / ".tmp/release/cache/CompilationCache.noindex"
            cas_dir.mkdir(parents=True)

            # Invalid keep counts fail closed
            for bad in ("0", "-1", "abc"):
                with self.assertRaises(release_build_cache.BuildCacheError):
                    release_build_cache.parse_keep_count(bad)

            fp_active = "a" * 64
            fp_recent_1 = "1" * 64
            fp_recent_2 = "2" * 64
            fp_oldest_marked = "3" * 64
            fp_unmarked_legacy = "4" * 64
            for name in (
                fp_active,
                fp_recent_1,
                fp_recent_2,
                fp_oldest_marked,
                fp_unmarked_legacy,
            ):
                (dd_root / name).mkdir()

            outside = tmp / "outside-secret"
            outside.mkdir()
            (outside / "keep.txt").write_text("important", encoding="utf-8")
            (dd_root / ("e" * 64)).symlink_to(outside)
            (dd_root / "not-a-fingerprint").mkdir()
            (dd_root / ".last-used-stray").write_text("x", encoding="utf-8")

            # Timestamp ordering via mtime_ns
            now_ns = 1_700_000_000_000_000_000
            for idx, (fp, mtime_offset) in enumerate(
                [
                    (fp_oldest_marked, 10),
                    (fp_recent_2, 20),
                    (fp_recent_1, 30),
                ]
            ):
                marker = release_build_cache.touch_usage(
                    source_root, dd_root, dd_root / fp
                )
                ts = now_ns + mtime_offset * 1_000_000_000
                os.utime(marker, ns=(ts, ts))

            summary = release_build_cache.prune_derived_data(
                source_root=source_root,
                derived_data_root=dd_root,
                active_fingerprint=fp_active,
                keep_count=3,
            )
            self.assertEqual(summary["pruned_count"], 2)
            self.assertEqual(
                set(summary["pruned"]), {fp_oldest_marked, fp_unmarked_legacy}
            )
            self.assertTrue((dd_root / fp_active).is_dir())
            self.assertTrue((dd_root / fp_recent_1).is_dir())
            self.assertTrue((dd_root / fp_recent_2).is_dir())
            self.assertFalse((dd_root / fp_oldest_marked).exists())
            self.assertFalse((dd_root / fp_unmarked_legacy).exists())
            # Symlink child, non-hex dir, outside dir, and CAS protected
            self.assertTrue((dd_root / ("e" * 64)).is_symlink())
            self.assertTrue((outside / "keep.txt").is_file())
            self.assertTrue((dd_root / "not-a-fingerprint").is_dir())
            self.assertTrue(cas_dir.is_dir())

            # keep_count=1 retains ONLY active_fingerprint among valid 64-hex dirs
            summary_one = release_build_cache.prune_derived_data(
                source_root=source_root,
                derived_data_root=dd_root,
                active_fingerprint=fp_active,
                keep_count=1,
            )
            self.assertEqual(summary_one["pruned_count"], 2)
            self.assertTrue((dd_root / fp_active).is_dir())

            # Symlinked derived-data root is refused
            escaped_dd = source_root / ".tmp/release/cache/escaped-dd"
            escaped_dd.symlink_to(outside)
            with self.assertRaises(release_build_cache.BuildCacheError):
                release_build_cache.prune_derived_data(
                    source_root=source_root,
                    derived_data_root=escaped_dd,
                    active_fingerprint=fp_active,
                    keep_count=3,
                )

    def test_cas_metrics_parser_edge_cases(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            disabled_res = release_build_cache.parse_cas_metrics(
                tmp / "missing.log", cas_enabled=False
            )
            self.assertEqual(disabled_res["metrics_status"], "disabled")

            missing_log = tmp / "no-block.log"
            missing_log.write_text("** ARCHIVE SUCCEEDED **\n", encoding="utf-8")
            self.assertEqual(
                release_build_cache.parse_cas_metrics(missing_log, cas_enabled=True)[
                    "metrics_status"
                ],
                "missing",
            )

            zero_log = tmp / "zero.log"
            zero_log.write_text(
                "CompilationCacheMetrics\nnote: 0 hits / 0 cacheable tasks\n",
                encoding="utf-8",
            )
            z = release_build_cache.parse_cas_metrics(zero_log, cas_enabled=True)
            self.assertEqual(z["metrics_status"], "zero_tasks")
            self.assertIsNone(z["cas_hit_percent"])

            unparseable_log = tmp / "bad.log"
            unparseable_log.write_text(
                "CompilationCacheMetrics\nnote: unexpected format\n",
                encoding="utf-8",
            )
            self.assertEqual(
                release_build_cache.parse_cas_metrics(unparseable_log, cas_enabled=True)[
                    "metrics_status"
                ],
                "unparseable",
            )

            multi_log = tmp / "multi.log"
            multi_log.write_text(
                "CompilationCacheMetrics\nnote: 10 hits / 100 cacheable tasks (10%)\n"
                "CompilationCacheMetrics\nnote: 1234 hits / 3597 cacheable tasks (34.3%)\n",
                encoding="utf-8",
            )
            parsed = release_build_cache.parse_cas_metrics(multi_log, cas_enabled=True)
            self.assertEqual(parsed["metrics_status"], "parsed")
            self.assertEqual(parsed["block_count"], 2)
            self.assertEqual(parsed["cas_hits"], 1234)
            self.assertEqual(parsed["cas_cacheable_tasks"], 3597)
            self.assertAlmostEqual(parsed["cas_hit_percent"], 34.31)
            self.assertEqual(parsed["reported_percent_text"], "34.3%")

            # Valid earlier block followed by malformed final block must NOT report old parsed stats!
            trailing_bad = tmp / "trailing-bad.log"
            trailing_bad.write_text(
                "CompilationCacheMetrics\nnote: 4 hits / 10 cacheable tasks (40%)\n"
                "CompilationCacheMetrics\nnote: corrupted summary line\n",
                encoding="utf-8",
            )
            tb = release_build_cache.parse_cas_metrics(trailing_bad, cas_enabled=True)
            self.assertEqual(tb["metrics_status"], "unparseable")
            self.assertIsNone(tb["cas_hits"])

            impossible_counts = tmp / "impossible.log"
            impossible_counts.write_text(
                "CompilationCacheMetrics\nnote: 50 hits / 10 cacheable tasks (500%)\n",
                encoding="utf-8",
            )
            self.assertEqual(
                release_build_cache.parse_cas_metrics(impossible_counts, cas_enabled=True)[
                    "metrics_status"
                ],
                "unparseable",
            )

    def test_archive_bash32_prewarm_before_prune_exit_code_and_completion_binding(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo = tmp / "repo"
            run(["git", "init", "-b", "dev", str(repo)])
            run(["git", "config", "user.name", "Release Test"], cwd=repo)
            run(["git", "config", "user.email", "release@example.com"], cwd=repo)
            scripts_dst = repo / ".agents/skills/release-easydict/scripts"
            assets_dst = repo / ".agents/skills/release-easydict/assets"
            scripts_dst.parent.mkdir(parents=True)
            shutil.copytree(SCRIPTS, scripts_dst)
            shutil.copytree(ROOT / ".agents/skills/release-easydict/assets", assets_dst)
            (repo / ".agents/skills/git-commit/scripts").mkdir(parents=True)
            shutil.copy2(
                ROOT / ".agents/skills/git-commit/scripts/branch_name.py",
                repo / ".agents/skills/git-commit/scripts/branch_name.py",
            )
            (repo / ".agents/scripts").mkdir(parents=True, exist_ok=True)
            (repo / ".agents/scripts/prewarm-source-packages.py").write_text(
                "import os, pathlib, sys\n"
                "dd = pathlib.Path(sys.argv[1])\n"
                "peer_root = pathlib.Path(sys.argv[4])\n"
                "seen_peers = sorted(p.name for p in peer_root.iterdir()) if peer_root.is_dir() else []\n"
                "with open(os.environ['PREWARM_ORDER_LOG'], 'a', encoding='utf-8') as h:\n"
                "    h.write(','.join(seen_peers) + '\\n')\n"
                "(dd / 'SourcePackages').mkdir(parents=True, exist_ok=True)\n",
                encoding="utf-8",
            )
            (repo / "Easydict.xcodeproj").mkdir()
            (repo / "Easydict.xcodeproj/project.pbxproj").write_text(
                "MARKETING_VERSION = 3.0.0;\nCURRENT_PROJECT_VERSION = 1;\n",
                encoding="utf-8",
            )
            (repo / "Easydict.xcworkspace/xcshareddata/swiftpm").mkdir(parents=True)
            (repo / "Easydict.xcworkspace/xcshareddata/swiftpm/Package.resolved").write_text(
                '{"pins":[]}\n', encoding="utf-8"
            )
            (repo / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
            run(["git", "add", "."], cwd=repo)
            run(["git", "commit", "-m", "init"], cwd=repo)
            commit_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            (bin_dir / "asc").write_text(
                "#!/usr/bin/env python3\n"
                "import os, pathlib, sys\n"
                "mode = os.environ.get('STUB_ASC_MODE', 'ok')\n"
                "if mode == 'fail42':\n"
                "    print('xcode compile failed on stderr', file=sys.stderr)\n"
                "    sys.exit(42)\n"
                "for idx, a in enumerate(sys.argv):\n"
                "    if a == '--archive-path':\n"
                "        pathlib.Path(sys.argv[idx + 1]).mkdir(parents=True, exist_ok=True)\n"
                "    if a.startswith('--xcodebuild-flag=-derivedDataPath='):\n"
                "        pass\n"
                "    if a == '--xcodebuild-flag=-derivedDataPath':\n"
                "        dd = pathlib.Path(sys.argv[idx + 1].removeprefix('--xcodebuild-flag='))\n"
                "        sp_bin = dd / 'SourcePackages/artifacts/sparkle/Sparkle/bin'\n"
                "        sp_bin.mkdir(parents=True, exist_ok=True)\n"
                "        gen = sp_bin / 'generate_appcast'\n"
                "        gen.write_text('#!/bin/sh\\nexit 0\\n', encoding='utf-8')\n"
                "        gen.chmod(0o755)\n"
                "print('CompilationCacheMetrics\\nnote: 120 hits / 200 cacheable tasks (60%)\\n', file=sys.stderr)\n"
                "sys.exit(0)\n",
                encoding="utf-8",
            )
            (bin_dir / "asc").chmod(0o755)

            release_dir = repo / ".tmp/release/3.0.0"
            wt = release_dir / "worktree"
            run(["git", "worktree", "add", "--detach", str(wt), commit_sha], cwd=repo)

            # Seed an older DerivedData fingerprint directory BEFORE archive;
            # keep_count=1 ensures prewarm sees it BEFORE prune deletes it!
            old_fp = "f" * 64
            old_dd = repo / f".tmp/release/cache/derived-data/{old_fp}"
            (old_dd / "SourcePackages").mkdir(parents=True)
            prewarm_order_log = tmp / "prewarm-order.log"

            env = os.environ.copy()
            env.update(
                {
                    "PATH": f"{bin_dir}:{env['PATH']}",
                    "RELEASE_SOURCE_ROOT": str(repo),
                    "VERSION": "3.0.0",
                    "CHANNEL": "beta",
                    "EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT": "1",
                    "PREWARM_ORDER_LOG": str(prewarm_order_log),
                }
            )
            res = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; source "$1"; source "$2"; '
                    'ensure_release_layout; write_release_metadata 10 "$3"; '
                    'archive_application',
                    "bash",
                    str(scripts_dst / "release-common.sh"),
                    str(scripts_dst / "release-build.sh"),
                    commit_sha,
                ],
                cwd=repo,
                env=env,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            # Prewarm saw old_fp before prune deleted it!
            self.assertIn(old_fp, prewarm_order_log.read_text(encoding="utf-8"))
            self.assertFalse(old_dd.exists())

            cas_metrics = json.loads(
                (release_dir / "state/cas-metrics.json").read_text(encoding="utf-8")
            )
            self.assertEqual(cas_metrics["archive_exit_status"], 0)
            self.assertEqual(cas_metrics["cas_hits"], 120)
            self.assertEqual(cas_metrics["cas_cacheable_tasks"], 200)
            self.assertEqual(cas_metrics["derived_data_pruned_count"], 1)
            self.assertTrue(
                any(
                    p.name.startswith("release.archive-incremental-arc-")
                    for p in (release_dir / "logs").glob("*.log")
                )
            )

            # Log preparation failure must NOT trigger clean-fallback or wipe existing archive/cache
            (release_dir / "logs").chmod(0o555)
            try:
                log_err_res = run(
                    [
                        "/bin/bash",
                        "-c",
                        'set -euo pipefail; source "$1"; source "$2"; '
                        'ensure_release_layout; archive_application',
                        "bash",
                        str(scripts_dst / "release-common.sh"),
                        str(scripts_dst / "release-build.sh"),
                    ],
                    cwd=repo,
                    env=env,
                    check=False,
                )
                self.assertNotEqual(log_err_res.returncode, 0)
                self.assertTrue((release_dir / "Easydict.xcarchive").is_dir())
            finally:
                (release_dir / "logs").chmod(0o755)

            # Forced clean exit code preservation
            fail_res = run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; source "$1"; source "$2"; '
                    'ensure_release_layout; write_release_metadata 10 "$3"; '
                    'archive_application',
                    "bash",
                    str(scripts_dst / "release-common.sh"),
                    str(scripts_dst / "release-build.sh"),
                    commit_sha,
                ],
                cwd=repo,
                env=dict(env, FORCE_CLEAN="1", STUB_ASC_MODE="fail42"),
                check=False,
            )
            self.assertEqual(fail_res.returncode, 42)
            failed_metrics = json.loads(
                (release_dir / "state/cas-metrics.json").read_text(encoding="utf-8")
            )
            self.assertEqual(failed_metrics["archive_exit_status"], 42)

            # Completion only collects build_metrics when attempt_id, commit, AND archive_invocation_id match & exit == 0
            release_completion = load_script_module("release_completion_cas", "release-completion.py")
            (release_dir / "attempt.env").write_text("RELEASE_ATTEMPT_ID=att-good\n", encoding="utf-8")
            (release_dir / "state/build.env").write_text(
                f"RELEASE_BUILD_VERSION=3.0.0\nRELEASE_BUILD_VERSION_COMMIT={commit_sha}\n"
                "RELEASE_BUILD_ARCHIVE_ID=arc-match\n",
                encoding="utf-8",
            )
            cas_metrics["attempt_id"] = "att-good"
            cas_metrics["archive_invocation_id"] = "arc-match"
            release_common.atomic_write_json(release_dir / "state/cas-metrics.json", cas_metrics)
            self.assertIsNotNone(
                release_completion.collect_build_metrics(repo / ".tmp/release", "3.0.0")
            )
            cas_metrics["archive_invocation_id"] = "arc-older"
            release_common.atomic_write_json(release_dir / "state/cas-metrics.json", cas_metrics)
            self.assertIsNone(
                release_completion.collect_build_metrics(repo / ".tmp/release", "3.0.0")
            )
            cas_metrics["archive_invocation_id"] = "arc-match"
            cas_metrics["attempt_id"] = "att-other"
            release_common.atomic_write_json(release_dir / "state/cas-metrics.json", cas_metrics)
            self.assertIsNone(
                release_completion.collect_build_metrics(repo / ".tmp/release", "3.0.0")
            )
            # Missing RELEASE_BUILD_ARCHIVE_ID or missing build.env must NOT bypass binding!
            cas_metrics["attempt_id"] = "att-good"
            cas_metrics["archive_invocation_id"] = "arc-old"
            release_common.atomic_write_json(release_dir / "state/cas-metrics.json", cas_metrics)
            (release_dir / "state/build.env").write_text(
                f"RELEASE_BUILD_VERSION=3.0.0\nRELEASE_BUILD_VERSION_COMMIT={commit_sha}\n",
                encoding="utf-8",
            )
            self.assertIsNone(
                release_completion.collect_build_metrics(repo / ".tmp/release", "3.0.0")
            )
            (release_dir / "state/build.env").unlink()
            self.assertIsNone(
                release_completion.collect_build_metrics(repo / ".tmp/release", "3.0.0")
            )
            # Legacy UnicodeDecodeError passthrough in completion.optional_json
            bad_utf8_comp = tmp / "bad-utf8-comp.json"
            bad_utf8_comp.write_bytes(b"\xff\xfe")
            with self.assertRaises(UnicodeDecodeError):
                release_completion.optional_json(bad_utf8_comp)
            # Symlinked cache/worktree is rejected before lock acquisition or worktree add
            wt_cache = repo / ".tmp/release/cache/worktree"
            if wt_cache.exists():
                run(["git", "-C", str(repo), "worktree", "remove", "--force", str(wt_cache)])
            outside_wt = tmp / "outside-wt"
            outside_wt.mkdir()
            wt_cache.symlink_to(outside_wt)
            try:
                sym_res = run(
                    [
                        "/bin/bash",
                        "-c",
                        'set -euo pipefail; source "$1"; prepare_release_build_environment "$2"',
                        "bash",
                        str(scripts_dst / "release-common.sh"),
                        commit_sha,
                    ],
                    cwd=repo,
                    env=env,
                    check=False,
                )
                self.assertNotEqual(sym_res.returncode, 0)
            finally:
                if wt_cache.is_symlink():
                    wt_cache.unlink()


class TestPhase3Notarization(unittest.TestCase):
    def _make_package_env(self, tmp: Path, *, attempt_id: str = "att-notary-1") -> tuple[Path, Path, dict[str, str], Path]:
        repo = tmp / "repo"
        run(["git", "init", "-b", "dev", str(repo)])
        run(["git", "config", "user.name", "Release Test"], cwd=repo)
        run(["git", "config", "user.email", "release@example.com"], cwd=repo)
        scripts_dst = repo / ".agents/skills/release-easydict/scripts"
        scripts_dst.parent.mkdir(parents=True)
        shutil.copytree(SCRIPTS, scripts_dst)
        (repo / ".agents/skills/git-commit/scripts").mkdir(parents=True)
        shutil.copy2(
            ROOT / ".agents/skills/git-commit/scripts/branch_name.py",
            repo / ".agents/skills/git-commit/scripts/branch_name.py",
        )
        (repo / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
        run(["git", "add", "."], cwd=repo)
        run(["git", "commit", "-m", "base"], cwd=repo)
        commit_sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

        version = "3.2.0"
        release_dir = repo / f".tmp/release/{version}"
        (release_dir / "state").mkdir(parents=True)
        (release_dir / "export/Easydict.app/Contents/MacOS").mkdir(parents=True)
        (release_dir / "export/Easydict.app/Contents/Info.plist").write_text("<plist/>\n", encoding="utf-8")
        (release_dir / "export/Easydict.app/Contents/MacOS/Easydict").write_bytes(b"mach-o-bin")
        (release_dir / "attempt.env").write_text(f"RELEASE_ATTEMPT_ID={attempt_id}\n", encoding="utf-8")
        (release_dir / "state/release.env").write_text(
            f"RELEASE_SAVED_VERSION={version}\n"
            "RELEASE_SAVED_BUILD=88\n"
            "RELEASE_SAVED_CHANNEL=beta\n"
            f"RELEASE_VERSION_COMMIT={commit_sha}\n",
            encoding="utf-8",
        )

        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        call_log = tmp / "tool-calls.log"

        def write_tool(name: str, body: str) -> None:
            p = bin_dir / name
            p.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
            p.chmod(0o755)

        write_tool(
            "codesign",
            "import os, pathlib, sys\n"
            "with open(os.environ['CALL_LOG'], 'a') as h: h.write('codesign ' + ' '.join(sys.argv[1:]) + '\\n')\n"
            "if '--verify' in sys.argv:\n"
            "    rc = int(os.environ.get('STUB_CODESIGN_VERIFY_RC', '0'))\n"
            "    if rc != 0:\n"
            "        print('invalid signature', file=sys.stderr)\n"
            "        sys.exit(rc)\n"
            "if '-dv' in sys.argv:\n"
            "    print('Authority=' + os.environ['RELEASE_SIGN_IDENTITY'], file=sys.stderr)\n"
            "    print('TeamIdentifier=' + os.environ['RELEASE_TEAM_ID'], file=sys.stderr)\n"
            "    print('CDHash=' + os.environ.get('STUB_CDHASH', 'deadbeef1234'), file=sys.stderr)\n"
            "    print('Timestamp=2026-12-06', file=sys.stderr)\n",
        )
        write_tool(
            "ditto",
            "import os, pathlib, sys\n"
            "with open(os.environ['CALL_LOG'], 'a') as h: h.write('ditto ' + sys.argv[-1] + '\\n')\n"
            "pathlib.Path(sys.argv[-1]).write_bytes(b'zip-payload-' + os.environ.get('STUB_ZIP_SALT', '1').encode())\n",
        )
        write_tool(
            "create-dmg",
            "import os, pathlib, sys\n"
            "with open(os.environ['CALL_LOG'], 'a') as h: h.write('create-dmg ' + sys.argv[-1] + '\\n')\n"
            "out_dir = pathlib.Path(sys.argv[-1])\n"
            "(out_dir / 'Easydict.dmg').write_bytes(b'unstaped-dmg-bytes')\n",
        )
        write_tool(
            "xcrun",
            "import os, pathlib, sys\n"
            "with open(os.environ['CALL_LOG'], 'a') as h: h.write('xcrun ' + ' '.join(sys.argv[1:]) + '\\n')\n"
            "if len(sys.argv) >= 4 and sys.argv[1:3] == ['stapler', 'staple']:\n"
            "    target = pathlib.Path(sys.argv[3])\n"
            "    if target.is_file():\n"
            "        target.write_bytes(target.read_bytes() + b'+STAPLED')\n"
            "    elif target.is_dir():\n"
            "        (target / 'Contents/CodeTicket').write_text('ticket', encoding='utf-8')\n"
            "    if os.environ.get('STUB_CRASH_AFTER_STAPLE') == '1':\n"
            "        sys.exit(99)\n",
        )
        write_tool(
            "spctl",
            "import os, sys\n"
            "with open(os.environ['CALL_LOG'], 'a') as h: h.write('spctl ' + ' '.join(sys.argv[1:]) + '\\n')\n",
        )
        write_tool(
            "asc",
            "import json, os, pathlib, sys\n"
            "with open(os.environ['CALL_LOG'], 'a') as h: h.write('asc ' + ' '.join(sys.argv[1:]) + '\\n')\n"
            "scenario = json.loads(pathlib.Path(os.environ['ASC_SCENARIO_FILE']).read_text())\n"
            "sub = sys.argv[2] if len(sys.argv) > 2 else ''\n"
            "if sub == 'submit':\n"
            "    idx = scenario.get('submit_calls', 0)\n"
            "    scenario['submit_calls'] = idx + 1\n"
            "    if '--file' in sys.argv:\n"
            "        scenario['last_submitted_name'] = pathlib.Path(sys.argv[sys.argv.index('--file') + 1]).name\n"
            "    pathlib.Path(os.environ['ASC_SCENARIO_FILE']).write_text(json.dumps(scenario))\n"
            "    step = scenario['submit'][min(idx, len(scenario['submit']) - 1)]\n"
            "    if step.get('check_env'):\n"
            "        pathlib.Path(os.environ['ENV_CAPTURE_FILE']).write_text(json.dumps({'NO_PROXY': os.environ.get('NO_PROXY'), 'no_proxy': os.environ.get('no_proxy'), 'ASC_UPLOAD_TIMEOUT': os.environ.get('ASC_UPLOAD_TIMEOUT')}))\n"
            "    if step.get('stdout'): print(step['stdout'].replace('__UPLOAD_NAME__', scenario.get('last_submitted_name', '')))\n"
            "    if step.get('stderr'): print(step['stderr'], file=sys.stderr)\n"
            "    sys.exit(step.get('rc', 0))\n"
            "elif sub == 'list':\n"
            "    step = scenario.get('list', {'rc': 0, 'stdout': json.dumps({'data': []})})\n"
            "    if step.get('stdout'): print(step['stdout'].replace('__UPLOAD_NAME__', scenario.get('last_submitted_name', '')))\n"
            "    if step.get('stderr'): print(step['stderr'], file=sys.stderr)\n"
            "    sys.exit(step.get('rc', 0))\n"
            "elif sub == 'status':\n"
            "    idx = scenario.get('status_calls', 0)\n"
            "    scenario['status_calls'] = idx + 1\n"
            "    pathlib.Path(os.environ['ASC_SCENARIO_FILE']).write_text(json.dumps(scenario))\n"
            "    step = scenario['status'][min(idx, len(scenario['status']) - 1)]\n"
            "    if step.get('stdout'): print(step['stdout'])\n"
            "    if step.get('stderr'): print(step['stderr'], file=sys.stderr)\n"
            "    sys.exit(step.get('rc', 0))\n"
            "elif sub == 'log':\n"
            "    step = scenario.get('log', {'rc': 0, 'content': '{\"issues\":[{\"severity\":\"error\"}]}'})\n"
            "    if step.get('rc', 0) == 0 and '--path' in sys.argv:\n"
            "        p = pathlib.Path(sys.argv[sys.argv.index('--path') + 1])\n"
            "        p.write_text(step.get('content', '{}'))\n"
            "    if step.get('stderr'): print(step['stderr'], file=sys.stderr)\n"
            "    sys.exit(step.get('rc', 0))\n",
        )

        scenario_file = tmp / "scenario.json"
        env_capture = tmp / "env-capture.json"
        scenario_file.write_text("{}", encoding="utf-8")
        env = os.environ.copy()
        env.update(
            {
                "PATH": f"{bin_dir}:{env['PATH']}",
                "RELEASE_SOURCE_ROOT": str(repo),
                "RELEASE_SIGN_IDENTITY": "Developer ID Application: Test",
                "RELEASE_TEAM_ID": "TEAM123",
                "VERSION": version,
                "CHANNEL": "beta",
                "CALL_LOG": str(call_log),
                "ASC_SCENARIO_FILE": str(scenario_file),
                "ENV_CAPTURE_FILE": str(env_capture),
                "EASYDICT_NOTARY_POLL_INTERVAL": "0",
                "EASYDICT_NOTARY_RETRY_DELAY": "0",
                "NO_PROXY": "corp.local",
            }
        )
        env.pop("no_proxy", None)
        return repo, release_dir, env, scenario_file

    def test_app_and_dmg_notarize_submit_poll_recovery_and_dmg_unstaped_copy(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo, release_dir, env, scenario_file = self._make_package_env(tmp)
            pkg = repo / ".agents/skills/release-easydict/scripts/release-package.sh"
            call_log = Path(env["CALL_LOG"])
            env_capture = Path(env["ENV_CAPTURE_FILE"])

            # 1) App notarization: submit returns In Progress, poll 1 hits transient 503, poll 2 returns Accepted
            scenario_file.write_text(
                json.dumps(
                    {
                        "submit": [
                            {
                                "rc": 0,
                                "check_env": True,
                                "stdout": json.dumps(
                                    {
                                        "data": {
                                            "id": "sub-app-1",
                                            "attributes": {
                                                "name": "Easydict-3.2.0-att-notary-1-app.zip",
                                                "status": "In Progress",
                                            },
                                        }
                                    }
                                ),
                            }
                        ],
                        "status": [
                            {"rc": 1, "stderr": "HTTP 503 temporary error"},
                            {
                                "rc": 0,
                                "stdout": json.dumps(
                                    {
                                        "data": {
                                            "id": "sub-app-1",
                                            "attributes": {"status": "Accepted"},
                                        }
                                    }
                                ),
                            },
                        ],
                    }
                )
            )
            res = run([str(pkg), "notarize-app"], cwd=repo, env=env)
            self.assertEqual(res.returncode, 0, res.stderr)
            calls = call_log.read_text(encoding="utf-8")
            self.assertEqual(calls.count("asc notarization submit "), 1)
            self.assertEqual(calls.count("asc notarization status "), 2)
            self.assertTrue((release_dir / "state/notarization-app.json").is_file())
            app_state = json.loads((release_dir / "state/notarization-app.json").read_text())
            self.assertTrue(app_state["stapled"])
            captured_env = json.loads(env_capture.read_text())
            self.assertEqual(
                captured_env["NO_PROXY"],
                "corp.local,notary-submissions-prod.s3.us-west-2.amazonaws.com",
            )
            self.assertEqual(captured_env["ASC_UPLOAD_TIMEOUT"], "15m")

            # Re-running notarize-app skips ditto & submit completely
            call_log.write_text("", encoding="utf-8")
            res2 = run([str(pkg), "notarize-app"], cwd=repo, env=env)
            self.assertEqual(res2.returncode, 0, res2.stderr)
            calls2 = call_log.read_text(encoding="utf-8")
            self.assertNotIn("ditto ", calls2)
            self.assertNotIn("asc notarization submit ", calls2)
            self.assertIn("xcrun stapler validate", calls2)

            # 2) Zip + DMG: crash during staple or before checksum must recover WITHOUT rebuilding or re-uploading DMG!
            run([str(pkg), "zip"], cwd=repo, env=env)
            call_log.write_text("", encoding="utf-8")
            scenario_file.write_text(
                json.dumps(
                    {
                        "submit": [
                            {
                                "rc": 0,
                                "stdout": json.dumps(
                                    {
                                        "data": {
                                            "id": "sub-dmg-1",
                                            "attributes": {"status": "In Progress"},
                                        }
                                    }
                                ),
                            }
                        ],
                        "status": [
                            {
                                "rc": 0,
                                "stdout": json.dumps(
                                    {
                                        "data": {
                                            "id": "sub-dmg-1",
                                            "attributes": {"status": "Accepted"},
                                        }
                                    }
                                ),
                            }
                        ],
                    }
                )
            )
            dmg_crash = run(
                [str(pkg), "dmg"],
                cwd=repo,
                env=dict(env, STUB_CRASH_AFTER_STAPLE="1"),
                check=False,
            )
            self.assertNotEqual(dmg_crash.returncode, 0)
            # Unstaped DMG in notary/ is preserved untouched!
            dmg_state = json.loads((release_dir / "state/notarization-dmg.json").read_text())
            notary_dmg = Path(dmg_state["upload_artifact_path"])
            self.assertEqual(notary_dmg.read_bytes(), b"unstaped-dmg-bytes")

            # Recovery run skips create-dmg and submit, staples copy atomically and writes checksums
            call_log.write_text("", encoding="utf-8")
            dmg_recover = run([str(pkg), "dmg"], cwd=repo, env=env)
            self.assertEqual(dmg_recover.returncode, 0, dmg_recover.stderr)
            recover_calls = call_log.read_text(encoding="utf-8")
            self.assertNotIn("create-dmg ", recover_calls)
            self.assertNotIn("asc notarization submit ", recover_calls)
            self.assertEqual(
                (release_dir / "artifacts/Easydict.dmg").read_bytes(),
                b"unstaped-dmg-bytes+STAPLED",
            )
            self.assertTrue((release_dir / "artifacts/SHA256SUMS.txt").is_file())

    def test_unknown_submit_outcome_recovers_via_list_and_invalid_fetches_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo, release_dir, env, scenario_file = self._make_package_env(tmp, attempt_id="att-rec-9")
            pkg = repo / ".agents/skills/release-easydict/scripts/release-package.sh"
            call_log = Path(env["CALL_LOG"])

            # Submit fails after S3 upload succeeded -> `list` returns exact single match -> polls & receives Invalid -> log fetch fails -> Original Invalid preserved!
            scenario_file.write_text(
                json.dumps(
                    {
                        "submit": [{"rc": 1, "stderr": "TLS EOF after upload"}],
                        "list": {
                            "rc": 0,
                            "stdout": json.dumps(
                                {
                                    "data": [
                                        {
                                            "id": "sub-missing-date",
                                            "attributes": {
                                                "name": "__UPLOAD_NAME__",
                                                "status": "In Progress",
                                            },
                                        },
                                        {
                                            "id": "sub-rec-77",
                                            "attributes": {
                                                "name": "__UPLOAD_NAME__",
                                                "status": "In Progress",
                                                "createdDate": "2099-01-01T00:00:00Z",
                                            },
                                        },
                                    ]
                                }
                            ),
                        },
                        "status": [
                            {
                                "rc": 0,
                                "stdout": json.dumps(
                                    {
                                        "data": {
                                            "id": "sub-rec-77",
                                            "attributes": {"status": "Invalid"},
                                        }
                                    }
                                ),
                            }
                        ],
                        "log": {"rc": 1, "stderr": "log CDN temporarily unavailable"},
                    }
                )
            )
            invalid_res = run([str(pkg), "notarize-app"], cwd=repo, env=env, check=False)
            self.assertNotEqual(invalid_res.returncode, 0)
            self.assertIn("Invalid", invalid_res.stderr)
            calls = call_log.read_text(encoding="utf-8")
            self.assertEqual(calls.count("asc notarization submit "), 1)
            self.assertEqual(calls.count("asc notarization list "), 1)
            state = json.loads((release_dir / "state/notarization-app.json").read_text())
            self.assertEqual(state["submission_id"], "sub-rec-77")
            self.assertEqual(state["status"], "Invalid")
            self.assertTrue(state["recovered_via_list"])
            self.assertIsNotNone(state["log_fetch_error"])

            # Re-running after Invalid must fail fast WITHOUT rebuilding/re-submitting,
            # AND recover the previously missing diagnostic log when CDN is back!
            call_log.write_text("", encoding="utf-8")
            sc2 = json.loads(scenario_file.read_text(encoding="utf-8"))
            sc2["log"] = {"rc": 0, "content": '{"issues":[{"severity":"error","msg":"recovered"}]}'}
            scenario_file.write_text(json.dumps(sc2), encoding="utf-8")
            again = run([str(pkg), "notarize-app"], cwd=repo, env=env, check=False)
            self.assertNotEqual(again.returncode, 0)
            self.assertIn("Invalid", again.stderr)
            self.assertEqual(call_log.read_text(encoding="utf-8").count("ditto "), 0)
            state_after = json.loads((release_dir / "state/notarization-app.json").read_text())
            self.assertEqual(state_after["status"], "Invalid")
            self.assertIsNotNone(state_after["log_path"])
            self.assertTrue(Path(state_after["log_path"]).is_file())

    def test_ambiguous_list_refuses_duplicate_submit_and_resume_poll_reuses_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo, release_dir, env, scenario_file = self._make_package_env(tmp, attempt_id="att-ambig")
            pkg = repo / ".agents/skills/release-easydict/scripts/release-package.sh"
            call_log = Path(env["CALL_LOG"])

            # 1) Ambiguous list returns 2 matching submissions -> fails closed, no second submit
            scenario_file.write_text(
                json.dumps(
                    {
                        "submit": [{"rc": 1, "stderr": "connection reset"}],
                        "list": {
                            "rc": 0,
                            "stdout": json.dumps(
                                {
                                    "data": [
                                        {
                                            "id": "dup-1",
                                            "attributes": {
                                                "name": "__UPLOAD_NAME__",
                                                "status": "In Progress",
                                                "createdDate": "2099-01-01T00:00:00Z",
                                            },
                                        },
                                        {
                                            "id": "dup-2",
                                            "attributes": {
                                                "name": "__UPLOAD_NAME__",
                                                "status": "In Progress",
                                                "createdDate": "2099-01-01T00:00:00Z",
                                            },
                                        },
                                    ]
                                }
                            ),
                        },
                    }
                )
            )
            ambig = run([str(pkg), "notarize-app"], cwd=repo, env=env, check=False)
            self.assertNotEqual(ambig.returncode, 0)
            self.assertIn("refusing duplicate submit", ambig.stderr)
            self.assertEqual(call_log.read_text(encoding="utf-8").count("asc notarization submit "), 1)

            # 2) Direct python resume-poll on In Progress submission refuses wrong artifact SHA and reuses ID cleanly
            zip_artifact = tmp / "unit-app.zip"
            zip_artifact.write_bytes(b"zip-bytes")
            sha = release_common.file_sha256(zip_artifact)
            state_path = tmp / "state.json"
            release_common.atomic_write_json(
                state_path,
                {
                    "schema_version": 1,
                    "version": "3.2.0",
                    "attempt_id": "att-poll",
                    "version_commit": "a" * 40,
                    "kind": "app",
                    "source_identity": "sid-1",
                    "upload_artifact_path": str(zip_artifact),
                    "upload_artifact_name": zip_artifact.name,
                    "upload_artifact_sha256": sha,
                    "submission_id": "sub-resume-1",
                    "status": "In Progress",
                    "stapled": False,
                    "started_at": "2026-12-06T00:00:00Z",
                    "updated_at": "2026-12-06T00:00:00Z",
                    "poll_attempts": 1,
                },
            )
            scenario_file.write_text(
                json.dumps(
                    {
                        "status": [
                            {
                                "rc": 0,
                                "stdout": json.dumps(
                                    {
                                        "data": {
                                            "id": "sub-resume-1",
                                            "attributes": {"status": "Accepted"},
                                        }
                                    }
                                ),
                            }
                        ]
                    }
                )
            )
            call_log.write_text("", encoding="utf-8")
            old_path = os.environ["PATH"]
            old_env = {k: os.environ.get(k) for k in ("CALL_LOG", "ASC_SCENARIO_FILE", "EASYDICT_NOTARY_POLL_INTERVAL")}
            try:
                os.environ["PATH"] = env["PATH"]
                os.environ["CALL_LOG"] = env["CALL_LOG"]
                os.environ["ASC_SCENARIO_FILE"] = env["ASC_SCENARIO_FILE"]
                os.environ["EASYDICT_NOTARY_POLL_INTERVAL"] = "0"
                result = release_notarize.run_submit_and_poll(
                    state_path=state_path,
                    log_dir=tmp / "logs",
                    version="3.2.0",
                    attempt_id="att-poll",
                    version_commit="a" * 40,
                    kind="app",
                    source_identity="sid-1",
                    artifact_path=zip_artifact,
                    direct_hosts="",
                    expect_resume=True,
                )
                self.assertEqual(result["status"], "Accepted")
                self.assertEqual(call_log.read_text(encoding="utf-8").count("asc notarization submit "), 0)

                # 3) expect_resume on submitting with empty list refuses duplicate submit
                sub_state = tmp / "submitting.json"
                release_common.atomic_write_json(
                    sub_state,
                    {
                        "schema_version": 1,
                        "version": "3.2.0",
                        "attempt_id": "att-sub",
                        "version_commit": "a" * 40,
                        "kind": "app",
                        "source_identity": "sid-2",
                        "upload_artifact_path": str(zip_artifact),
                        "upload_artifact_name": zip_artifact.name,
                        "upload_artifact_sha256": sha,
                        "submission_id": None,
                        "status": "submitting",
                        "started_at": "2099-01-01T00:00:00Z",
                        "updated_at": "2099-01-01T00:00:00Z",
                    },
                )
                scenario_file.write_text(json.dumps({"list": {"rc": 0, "stdout": json.dumps({"data": []})}}))
                call_log.write_text("", encoding="utf-8")
                with self.assertRaises(release_notarize.NotarizeError):
                    release_notarize.run_submit_and_poll(
                        state_path=sub_state,
                        log_dir=tmp / "logs",
                        version="3.2.0",
                        attempt_id="att-sub",
                        version_commit="a" * 40,
                        kind="app",
                        source_identity="sid-2",
                        artifact_path=zip_artifact,
                        direct_hosts="",
                        expect_resume=True,
                    )
                self.assertEqual(call_log.read_text(encoding="utf-8").count("asc notarization submit "), 0)
            finally:
                os.environ["PATH"] = old_path
                for k, v in old_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v

    def test_codesign_verify_failure_stale_dmg_swap_and_classification_bounds(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            repo, release_dir, env, scenario_file = self._make_package_env(
                tmp, attempt_id="att-20261206T010101Z-aaa11111"
            )
            pkg = repo / ".agents/skills/release-easydict/scripts/release-package.sh"
            call_log = Path(env["CALL_LOG"])

            # 1) Same-UTC-day attempts never collide on upload filename
            out_a = run(
                [
                    "/bin/bash",
                    "-c",
                    'source "$1"; notary_upload_filename app zip att-20261206T010101Z-aaa11111 deadbeef99',
                    "bash",
                    str(pkg),
                ],
                cwd=repo,
                env=env,
            ).stdout.strip()
            out_b = run(
                [
                    "/bin/bash",
                    "-c",
                    'source "$1"; notary_upload_filename app zip att-20261206T010101Z-bbb22222 deadbeef99',
                    "bash",
                    str(pkg),
                ],
                cwd=repo,
                env=env,
            ).stdout.strip()
            self.assertNotEqual(out_a, out_b)
            self.assertIn("att-20261206T010101Z-aaa11111", out_a)
            self.assertIn("att-20261206T010101Z-bbb22222", out_b)

            # 2) codesign --verify failing (even when codesign -dv succeeds) MUST fail closed before ditto/upload!
            bad_sig = run(
                [str(pkg), "notarize-app"],
                cwd=repo,
                env=dict(env, STUB_CODESIGN_VERIFY_RC="37"),
                check=False,
            )
            self.assertNotEqual(bad_sig.returncode, 0)
            calls_bad = call_log.read_text(encoding="utf-8")
            self.assertNotIn("ditto ", calls_bad)
            self.assertNotIn("asc notarization submit ", calls_bad)

            # 3) Valid App + DMG -> then swap artifacts/Easydict.dmg with stale signed DMG -> recovery MUST detect final SHA mismatch & re-staple!
            scenario_file.write_text(
                json.dumps(
                    {
                        "submit": [
                            {
                                "rc": 0,
                                "stdout": json.dumps(
                                    {"data": {"id": "sub-app-x", "attributes": {"status": "Accepted"}}}
                                ),
                            }
                        ],
                    }
                )
            )
            run([str(pkg), "notarize-app"], cwd=repo, env=env)
            run([str(pkg), "zip"], cwd=repo, env=env)
            scenario_file.write_text(
                json.dumps(
                    {
                        "submit": [
                            {
                                "rc": 0,
                                "stdout": json.dumps(
                                    {"data": {"id": "sub-dmg-x", "attributes": {"status": "Accepted"}}}
                                ),
                            }
                        ],
                    }
                )
            )
            run([str(pkg), "dmg"], cwd=repo, env=env)
            # Tamper final DMG with stale valid-signed bytes
            final_dmg = release_dir / "artifacts/Easydict.dmg"
            final_dmg.write_bytes(b"stale-older-signed-dmg")
            call_log.write_text("", encoding="utf-8")
            run([str(pkg), "dmg"], cwd=repo, env=env)
            self.assertEqual(final_dmg.read_bytes(), b"unstaped-dmg-bytes+STAPLED")
            self.assertNotIn("asc notarization submit ", call_log.read_text(encoding="utf-8"))

            # 4) Classification bounds, NaN timeout rejection, and escaped notary path rejection
            self.assertFalse(
                release_notarize._is_permanent_status_error(
                    "TLS EOF reading submission 99404123-404a-bbbb-cccc-000000000000"
                )
            )
            self.assertTrue(release_notarize._is_permanent_status_error("HTTP 404 Not Found"))
            self.assertTrue(
                release_notarize._is_permanent_status_error("notary API request failed with status 404")
            )
            self.assertTrue(release_notarize._is_permanent_status_error('{"code": "NOT_FOUND"}'))
            self.assertFalse(release_notarize._is_provably_preupload_transient_error("status 502 Bad Gateway"))
            with self.assertRaises(release_notarize.NotarizeError):
                release_notarize._parse_nonneg_float("nan", 10.0, "TEST_TIMEOUT", allow_zero=False)

            # 5) S3 502 (with dial tcp OR proxy authentication/HTTP 403 in body) preserves `submitting`
            # and does NOT flip to `failed` or trigger a duplicate submit on resume!
            self.assertFalse(
                release_notarize._is_provably_preupload_transient_error(
                    "S3 upload failed with status 502: upstream dial tcp 10.0.0.1:443: connection refused"
                )
            )
            self.assertFalse(
                release_notarize._is_permanent_submit_error(
                    "S3 upload failed with status 502: upstream HTTP 403 proxy authentication required"
                )
            )
            repo2, rel2, env2, sc2 = self._make_package_env(tmp / "s3-502", attempt_id="att-s3-502")
            pkg2 = repo2 / ".agents/skills/release-easydict/scripts/release-package.sh"
            call_log2 = Path(env2["CALL_LOG"])
            sc2.write_text(
                json.dumps(
                    {
                        "submit": [
                            {
                                "rc": 1,
                                "stderr": "S3 upload failed with status 502: upstream HTTP 403 proxy authentication / dial tcp: connection refused",
                            }
                        ],
                        "list": {"rc": 0, "stdout": json.dumps({"data": []})},
                    }
                )
            )
            res_502 = run([str(pkg2), "notarize-app"], cwd=repo2, env=env2, check=False)
            self.assertNotEqual(res_502.returncode, 0)
            self.assertEqual(call_log2.read_text(encoding="utf-8").count("asc notarization submit "), 1)
            s502 = json.loads((rel2 / "state/notarization-app.json").read_text())
            self.assertEqual(s502["status"], "submitting")
            # Next run recovers WITHOUT creating a second upload when list still lacks entry!
            res_502_again = run([str(pkg2), "notarize-app"], cwd=repo2, env=env2, check=False)
            self.assertNotEqual(res_502_again.returncode, 0)
            self.assertEqual(call_log2.read_text(encoding="utf-8").count("asc notarization submit "), 1)

            # 6) Symlinked state/ or export/ is rejected BEFORE release_set_step writes ANY file (including timings.json)
            export_link_repo, rel3, env3, _ = self._make_package_env(tmp / "sym-export", attempt_id="att-sym-exp")
            outside_exp = tmp / "outside-exp"
            outside_exp.mkdir()
            shutil.rmtree(rel3 / "export")
            (rel3 / "export").symlink_to(outside_exp)
            res_sym_exp = run(
                [str(export_link_repo / ".agents/skills/release-easydict/scripts/release-package.sh"), "notarize-app"],
                cwd=export_link_repo,
                env=env3,
                check=False,
            )
            self.assertNotEqual(res_sym_exp.returncode, 0)
            self.assertIn("symlink", res_sym_exp.stderr)

            state_link_repo, rel3b, env3b, _ = self._make_package_env(tmp / "sym-state", attempt_id="att-sym-st")
            outside_state = tmp / "outside-state"
            outside_state.mkdir()
            shutil.rmtree(rel3b / "state")
            (rel3b / "state").symlink_to(outside_state)
            res_sym_state = run(
                [str(state_link_repo / ".agents/skills/release-easydict/scripts/release-package.sh"), "notarize-app"],
                cwd=state_link_repo,
                env=env3b,
                check=False,
            )
            self.assertNotEqual(res_sym_state.returncode, 0)
            self.assertIn("symlink", res_sym_state.stderr)
            self.assertEqual(list(outside_state.iterdir()), [])

            # 7) Fresh DMG checks upload_artifact_sha256 BEFORE stapling/copying
            repo4, rel4, env4, sc4 = self._make_package_env(tmp / "fresh-dmg-sha", attempt_id="att-fdmg")
            pkg4 = repo4 / ".agents/skills/release-easydict/scripts/release-package.sh"
            # Replace asc stub in repo4's bin so status swaps the unstaped DMG right before returning Accepted!
            asc4 = Path(env4["PATH"].split(":")[0]) / "asc"
            asc4.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                "sub = sys.argv[2] if len(sys.argv) > 2 else ''\n"
                "if sub == 'submit':\n"
                "    p = pathlib.Path(sys.argv[sys.argv.index('--file') + 1])\n"
                "    if p.suffix == '.dmg':\n"
                "        (p.parent / '.target').write_text(str(p))\n"
                "    print(json.dumps({'data': {'id': 'sub-swap', 'attributes': {'status': 'In Progress'}}}))\n"
                "elif sub == 'status':\n"
                "    for cand in pathlib.Path().rglob('.target'):\n"
                "        target = pathlib.Path(cand.read_text())\n"
                "        target.write_bytes(b'MUTATED-UNSTAPED-DMG')\n"
                "    print(json.dumps({'data': {'id': 'sub-swap', 'attributes': {'status': 'Accepted'}}}))\n",
                encoding="utf-8",
            )
            asc4.chmod(0o755)
            run([str(pkg4), "notarize-app"], cwd=repo4, env=env4)
            run([str(pkg4), "zip"], cwd=repo4, env=env4)
            tamper_dmg = run([str(pkg4), "dmg"], cwd=repo4, env=env4, check=False)
            self.assertNotEqual(tamper_dmg.returncode, 0)
            self.assertIn("unstaped DMG SHA-256 changed", tamper_dmg.stderr)
            self.assertFalse((rel4 / "artifacts/Easydict.dmg").exists())
            bad_state = tmp / "bad-escape-state.json"
            release_common.atomic_write_json(
                bad_state,
                {
                    "schema_version": 1,
                    "version": "3.2.0",
                    "attempt_id": "a1",
                    "version_commit": "b" * 40,
                    "kind": "dmg",
                    "source_identity": "sid-escape",
                    "upload_artifact_path": str(tmp / "outside.dmg"),
                    "upload_artifact_name": "outside.dmg",
                    "status": "In Progress",
                    "submission_id": "sub-esc",
                },
            )
            (tmp / "outside.dmg").write_bytes(b"x")
            with self.assertRaises(release_notarize.NotarizeError):
                release_notarize.inspect_state(
                    state_path=bad_state,
                    version="3.2.0",
                    attempt_id="a1",
                    version_commit="b" * 40,
                    kind="dmg",
                    source_identity="sid-escape",
                    notary_dir=release_dir / "notary",
                )


if __name__ == "__main__":
    unittest.main()

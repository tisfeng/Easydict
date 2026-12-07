#!/usr/bin/env python3
"""Tests for CLI routing, dry-run workflow copies, preflight, completion receipts, and safe local cleanup."""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
ROOT = TESTS_DIR.parents[3]
ENTRYPOINT = SCRIPTS_DIR / "release-easydict.sh"
WORKFLOW = SCRIPTS_DIR / "asc-workflow.json"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import helpers  # noqa: E402
from release_pkg import lifecycle, manifest  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, atomic_write_json  # noqa: E402


class ReleaseLifecycleTests(unittest.TestCase):
    _tpl_dir: tempfile.TemporaryDirectory[str]
    _tpl_repo: Path
    _tpl_remote: Path
    _pub_b64: str

    @classmethod
    def setUpClass(cls) -> None:
        cls._tpl_dir = tempfile.TemporaryDirectory(prefix="easydict-lifecycle-")
        cls._tpl_repo, cls._tpl_remote, cls._pub_b64 = helpers.create_template_repo(Path(cls._tpl_dir.name) / "tpl")

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tpl_dir.cleanup()

    def test_cli_flags_dry_run_runtime_workflow_and_sync_notes_routing(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d).resolve()
            priv_dir = tmp / "priv"
            priv_dir.mkdir(mode=0o700)
            priv_dir.chmod(0o700)
            p8, asc_cfg = priv_dir / "AuthKey.p8", priv_dir / "asc-config.json"
            p8.write_text("KEY\n", encoding="utf-8")
            p8.chmod(0o600)
            asc_cfg.write_text(json.dumps({"keys": [{"name": "Easydict Release", "key_id": "K1", "issuer_id": "I1", "private_key_path": str(p8)}]}), encoding="utf-8")
            asc_cfg.chmod(0o600)

            tool_dir = tmp / "bin"
            tool_dir.mkdir()
            capture = tmp / "asc.argv"
            fake_asc = tool_dir / "asc"
            counter = tmp / "asc.count"
            fake_asc.write_text(
                f"""#!/usr/bin/env python3
import json, os, pathlib, sys
if sys.argv[1:2] == ["--version"]:
    print("asc 0.99.0")
    raise SystemExit(0)
if sys.argv[1:3] == ["workflow", "validate"]:
    wf = pathlib.Path(sys.argv[sys.argv.index("--file") + 1])
    raise SystemExit(0 if wf.is_file() else 1)
assert sys.argv[1:3] == ["workflow", "run"], sys.argv
assert "--workflow" not in sys.argv and "--param" not in sys.argv, sys.argv
cp = pathlib.Path({str(counter)!r})
n = int(cp.read_text()) + 1 if cp.exists() else 1
cp.write_text(str(n))
pathlib.Path({str(capture)!r}).write_text(json.dumps({{"argv": sys.argv[1:], "run_mode": os.environ.get("RELEASE_RUN_MODE", "")}}), encoding="utf-8")
pf = pathlib.Path(sys.argv[sys.argv.index("--progress-file") + 1])
wf_name = next(a for a in sys.argv[3:] if a in ("prepare", "draft", "publish", "release"))
rid = f"{{wf_name}}-cli-test-{{n}}"
pf.write_text(json.dumps({{"runId": rid}}) + "\\n", encoding="utf-8")
print("live stderr line", file=sys.stderr)
print(json.dumps({{"workflow": wf_name, "status": "ok", "run_id": rid, "steps": []}}))
""",
                encoding="utf-8",
            )
            fake_asc.chmod(0o755)
            repo, _ = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            env = {**os.environ, "RELEASE_SOURCE_ROOT": str(repo), "EASYDICT_RELEASE_ASC_CONFIG": str(asc_cfg), "PATH": f"{tool_dir}:{os.environ['PATH']}"}

            # Missing ASC config must fail closed on live workflow without falling back to ambient auth
            bad_env = {**env, "EASYDICT_RELEASE_ASC_CONFIG": str(tmp / "missing-cfg.json")}
            fail_res = subprocess.run([str(ENTRYPOINT), "draft", "4.0.0"], cwd=repo, env=bad_env, check=False, capture_output=True, text=True)
            self.assertNotEqual(fail_res.returncode, 0)

            # Valid --replace-draft writes isolated workflow, durable logs, and run_id manifest
            subprocess.run([str(ENTRYPOINT), "draft", "4.0.0", "--replace-draft"], cwd=repo, env=env, check=True, capture_output=True)
            rec1 = json.loads(capture.read_text(encoding="utf-8"))
            args1 = rec1["argv"]
            self.assertIn("DRAFT_MODE:replace", args1)
            self.assertEqual(rec1["run_mode"], "new")
            wf1 = Path(args1[args1.index("--file") + 1])
            self.assertEqual(wf1.parent, (repo / ".tmp/release/asc").resolve())
            self.assertEqual(wf1.read_bytes(), WORKFLOW.read_bytes())
            self.assertTrue((repo / ".tmp/release/4.0.0/logs/workflow-draft-cli-test-1.json").is_file())
            self.assertIn("live stderr line", (repo / ".tmp/release/4.0.0/logs/workflow-draft-cli-test-1.log").read_text(encoding="utf-8"))
            att_before = (repo / ".tmp/release/4.0.0/attempt.env").read_text(encoding="utf-8")

            # --dry-run does not require credentials and does NOT overwrite live attempt.env
            with patch.dict(os.environ, {**env, "EASYDICT_RELEASE_ASC_CONFIG": str(tmp / "missing.json")}, clear=True):
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(lifecycle.cli_main(["release", "4.0.0", "--dry-run"], SCRIPTS_DIR), 0)
                args2 = json.loads(capture.read_text(encoding="utf-8"))["argv"]
                self.assertIn("--dry-run", args2)
                wf2 = Path(args2[args2.index("--file") + 1])
                self.assertNotEqual(wf2, wf1)
                self.assertEqual((repo / ".tmp/release/4.0.0/attempt.env").read_text(encoding="utf-8"), att_before)

            # Reject unfinished replacement BEFORE overwriting attempt.env
            with patch.dict(os.environ, env, clear=True):
                (repo / ".tmp/release/4.0.0/replacement").mkdir(parents=True, exist_ok=True)
                for blocked in (["draft", "4.0.0", "--replace-draft"], ["prepare", "4.0.0"], ["release", "4.0.0"]):
                    with self.assertRaisesRegex(ReleaseError, "unfinished Draft replacement"):
                        lifecycle.cli_main(blocked, SCRIPTS_DIR)
                with self.assertRaisesRegex(ReleaseError, "incomplete Draft replacement"):
                    lifecycle._try_reuse_existing_draft(repo, "4.0.0", "beta", "", "0")
                self.assertEqual((repo / ".tmp/release/4.0.0/attempt.env").read_text(encoding="utf-8"), att_before)

                # resume passes RELEASE_RUN_MODE=resume + asc workflow run <wf> --resume <id>
                mf_p = manifest.manifest_path_for(repo / ".tmp/release/asc", "draft-cli-test-1")
                self.assertTrue(mf_p.is_file())
                (repo / ".tmp/release/asc/runs").mkdir(parents=True, exist_ok=True)
                (repo / ".tmp/release/asc/runs/draft-cli-test-1.json").write_text(json.dumps({
                    "run_id": "draft-cli-test-1", "workflow": "draft", "status": "failed", "workflow_file": str(wf1),
                    "params": {"VERSION": "4.0.0", "CHANNEL": "beta", "DRAFT_MODE": "replace", "BUILD_NUMBER": "", "FORCE_CLEAN": "0"}, "steps": {},
                }), encoding="utf-8")
            # Invoke resume from outside repo (cwd=tmp) and confirm completion receipt finishes without ASC config
            with patch.dict(os.environ, env, clear=True), contextlib.redirect_stdout(io.StringIO()):
                with patch.object(manifest, "compute_tooling_digest", return_value=json.loads(mf_p.read_text(encoding="utf-8"))["tooling_sha256"]):
                    os.chdir(tmp)
                    try:
                        self.assertEqual(lifecycle.cli_main(["resume", "draft-cli-test-1"], SCRIPTS_DIR), 0)
                        self.assertEqual(Path.cwd().resolve(), tmp)
                    finally:
                        os.chdir(ROOT)
            rec3 = json.loads(capture.read_text(encoding="utf-8"))
            self.assertEqual(rec3["run_mode"], "resume")
            self.assertEqual(rec3["argv"][-2:], ["--resume", "draft-cli-test-1"])

            with patch.dict(os.environ, bad_env, clear=True):
                # Completed receipt allows resume via ENTRYPOINT/cli_main without requiring ASC config
                receipt_p = repo / ".tmp/release/asc/completion/release-done-1.json"
                receipt_p.parent.mkdir(parents=True, exist_ok=True)
                receipt_p.write_text(json.dumps({"schema_version": 2, "run_id": "release-done-1", "version": "4.0.0", "channel": "beta", "repository": "tisfeng/Easydict", "cleanup_completed": True}), encoding="utf-8")
                with patch.object(lifecycle, "complete", return_value=0) as m_comp:
                    self.assertEqual(lifecycle.cli_main(["resume", "release-done-1"], SCRIPTS_DIR), 0)
                    m_comp.assert_called_once()

                # Reject unsafe combinations
                for bad_args, expected_err in (
                    (["publish", "4.0.0", "--replace-draft"], "supported only with draft"),
                    (["publish", "4.0.0", "--build-number", "99"], "supported only with prepare, draft, or release"),
                    (["draft", "4.0.0", "--replace-draft", "--build-number", "99"], "chooses the next build number automatically"),
                    (["draft", "bad", "--dry-run"], "invalid version format"),
                ):
                    with self.assertRaisesRegex(ReleaseError, expected_err):
                        lifecycle.cli_main(bad_args, SCRIPTS_DIR)

            # Default source root (without RELEASE_SOURCE_ROOT) and sync-notes --help routing work without asc binary
            out_buf = io.StringIO()
            with patch.dict(os.environ, {"PATH": "/usr/bin:/bin"}, clear=True):
                self.assertEqual(lifecycle._default_source_root(SCRIPTS_DIR), ROOT.resolve())
                self.assertEqual(lifecycle._default_source_root(), ROOT.resolve())
                with contextlib.redirect_stdout(out_buf), self.assertRaises(SystemExit) as cm:
                    lifecycle.cli_main(["sync-notes", "--help"], SCRIPTS_DIR)
            self.assertEqual(cm.exception.code, 0)
            self.assertIn("usage:", out_buf.getvalue().lower())

    def test_preflight_release_rejects_older_version_and_existing_remote_tag(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            repo, _ = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            base_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()
            # Base template has appcast item 7.8.8 (40); commit notes on dev with valid commit entry so offline PR-policy & tooling pass
            notes_src = repo / "changelog/0.9.0.md"
            notes_src.parent.mkdir(parents=True, exist_ok=True)
            notes_src.write_text(
                "<!-- release-notes:en:start -->\n"
                f"## Notes\n\n* Old change by @tisfeng in https://github.com/tisfeng/Easydict/commit/{base_sha}\n"
                "<!-- release-notes:en:end -->\n\n---\n\n"
                "<!-- release-notes:zh:start -->\n"
                f"## 更新内容\n\n* 旧变更，由 @tisfeng 贡献于 https://github.com/tisfeng/Easydict/commit/{base_sha}\n"
                "<!-- release-notes:zh:end -->\n",
                encoding="utf-8",
            )
            notes_legacy = repo / "changelog/9.4.0.md"
            notes_legacy.write_text(f"## Notes\n\n* Single language by @tisfeng in https://github.com/tisfeng/Easydict/commit/{base_sha}\n", encoding="utf-8")
            notes_ok = repo / "changelog/9.5.0.md"
            notes_ok.write_text(
                "<!-- release-notes:en:start -->\n"
                f"## Notes\n\n* New change by @tisfeng in https://github.com/tisfeng/Easydict/commit/{base_sha}\n"
                "<!-- release-notes:en:end -->\n\n---\n\n"
                "<!-- release-notes:zh:start -->\n"
                f"## 更新内容\n\n* 新变更，由 @tisfeng 贡献于 https://github.com/tisfeng/Easydict/commit/{base_sha}\n"
                "<!-- release-notes:zh:end -->\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "add", "."], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "notes"], cwd=repo, check=True, capture_output=True)
            dev_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()
            rel_dir = repo / ".tmp/release/0.9.0"
            wt = rel_dir / "worktree"
            wt.parent.mkdir(parents=True)
            subprocess.run(["git", "worktree", "add", "-b", "release/sync-0.9.0", str(wt), dev_sha], cwd=repo, check=True, capture_output=True)
            ctx = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": "0.9.0", "CHANNEL": "beta"})
            ctx.ensure_layout()
            ctx.write_source_metadata(dev_sha, dev_sha, dev_sha)
            import release_notes
            atomic_write_json(ctx.notes_metadata_path, release_notes.notes_metadata(wt / "changelog/0.9.0.md", "0.9.0"))
            with self.assertRaisesRegex(ReleaseError, "must be greater than latest published version"):
                lifecycle.step_preflight_release(ctx)

            # Single-language legacy changelog is rejected by new-release preflight
            wt_legacy = repo / ".tmp/release/9.4.0/worktree"
            wt_legacy.parent.mkdir(parents=True)
            subprocess.run(["git", "worktree", "add", "-b", "release/sync-9.4.0", str(wt_legacy), dev_sha], cwd=repo, check=True, capture_output=True)
            ctx_legacy = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": "9.4.0", "CHANNEL": "beta"})
            ctx_legacy.ensure_layout()
            ctx_legacy.write_source_metadata(dev_sha, dev_sha, dev_sha)
            atomic_write_json(ctx_legacy.notes_metadata_path, release_notes.notes_metadata(wt_legacy / "changelog/9.4.0.md", "9.4.0"))
            with self.assertRaisesRegex(ReleaseError, "bilingual en/zh sections"):
                lifecycle.step_preflight_release(ctx_legacy)

            # Fresh version returns None on confirmed 404 when no release exists
            wt_ok = repo / ".tmp/release/9.5.0/worktree"
            wt_ok.parent.mkdir(parents=True)
            subprocess.run(["git", "worktree", "add", "-b", "release/sync-9.5.0", str(wt_ok), dev_sha], cwd=repo, check=True, capture_output=True)
            def gh404_runner(cmd: list[str], **kw) -> subprocess.CompletedProcess[str]:
                if cmd[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(cmd, 1, "", "HTTP 404: Not Found")
                return subprocess.run(cmd, **kw)
            ctx_ok = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": "9.5.0", "CHANNEL": "beta"}, runner=gh404_runner)
            ctx_ok.ensure_layout()
            ctx_ok.write_source_metadata(dev_sha, dev_sha, dev_sha)
            atomic_write_json(ctx_ok.notes_metadata_path, release_notes.notes_metadata(wt_ok / "changelog/9.5.0.md", "9.5.0"))
            lifecycle.step_preflight_release(ctx_ok)

            # Reuse existing Draft path returns True without running asc, and step_preflight_publish avoids nested stage lock
            ctx_ok.write_release_metadata("42", dev_sha)
            ctx_ok.write_draft_refs_metadata(dev_sha, dev_sha, dev_sha)
            (repo / ".tmp/release/9.5.0/state/channel-transition.env").write_text("RELEASE_TRANSITION_VERSION=9.5.0\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n", encoding="utf-8")
            (wt_ok / "appcast.xml").write_text((repo / "appcast.xml").read_text(encoding="utf-8"), encoding="utf-8")
            with patch.object(lifecycle, "fetch_release_snapshot_optional", return_value={"tagName": "9.5.0", "isDraft": True, "isPrerelease": True, "url": "https://example.invalid/draft"}), \
                 patch.object(lifecycle, "verify_local_release"), patch.object(lifecycle, "verify_release_state"), \
                 patch.object(ReleaseContext, "remote_tag_oids", return_value=(dev_sha, dev_sha)), \
                 patch.object(ReleaseContext, "remote_refs", return_value={"refs/heads/release/sync-9.5.0": dev_sha}), \
                 patch.object(ReleaseContext, "verify_appcast_file_mode"), contextlib.redirect_stdout(io.StringIO()):
                self.assertTrue(lifecycle._try_reuse_existing_draft(repo, "9.5.0", "beta", "", "0"))
                with self.assertRaisesRegex(ReleaseError, "--build-number"):
                    lifecycle._try_reuse_existing_draft(repo, "9.5.0", "beta", "99", "0")
            with patch.object(ReleaseContext, "validate_remote_urls"), patch.object(lifecycle, "verify_frozen_publish_appcast"), patch.object(lifecycle, "verify_github_release_ready"), patch.object(lifecycle, "verify_previous_release_ready"):
                lifecycle.step_preflight_publish(ctx_ok)

    def test_cleanup_safety_gates_deletion_inventory_and_resume(self) -> None:
        version = "8.3.0"
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            repo, _ = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            rel_root = repo / ".tmp/release"
            vdir = rel_root / version
            asc_dir = rel_root / "asc"
            for p in (vdir / "state/issue-followup", asc_dir / "runs", asc_dir / "manifests", asc_dir / "launches", asc_dir / "cleanup"):
                p.mkdir(parents=True, exist_ok=True)
            run_id = f"release-{version}-cleanup"
            att = manifest.ensure_attempt_id(vdir, mode="fresh")
            wf = asc_dir / f"asc-workflow-{version}-1.json"
            wf.write_text('{"workflows":{}}\n', encoding="utf-8")
            spec_p = asc_dir / f"launches/{version}-spec.json"
            manifest.prepare_launch_spec(
                output=spec_p, source_root=repo, script_dir=SCRIPTS_DIR, version=version, workflow="release",
                channel="beta", draft_mode="normal", build_number="", force_clean="0", attempt_id=att,
                workflow_file=wf, asc_version="1.0", repository="tisfeng/Easydict", remote="origin", dev_branch="dev", main_branch="main",
            )
            manifest.bind_launch_run_id(spec_p, run_id)
            (asc_dir / "runs" / f"{run_id}.json").write_text(json.dumps({
                "run_id": run_id, "workflow": "release", "status": "ok", "dry_run": False,
                "workflow_file": str(wf), "params": {"VERSION": version, "CHANNEL": "beta", "DRAFT_MODE": "normal"},
                "steps": {"s1": {"name": "verify_remote_release", "status": "ok"}, "s2": {"name": "cleanup_release_worktree", "status": "ok"}},
            }), encoding="utf-8")
            (vdir / "state/issue-followup/plan.json").write_text(json.dumps({
                "version": version, "repository": "tisfeng/Easydict", "executed": True, "initial_channel": "beta", "release": {"database_id": 10},
            }), encoding="utf-8")
            (vdir / "state/published-release.json").write_text(json.dumps({
                "version": version, "repository": "tisfeng/Easydict", "release_id": 10,
            }), encoding="utf-8")

            # Unknown entry blocks cleanup cleanly
            rogue = vdir / "unexpected.txt"
            rogue.write_text("keep\n", encoding="utf-8")
            with self.assertRaisesRegex(lifecycle.CleanupError, "unknown release entries"):
                lifecycle.cleanup(version, run_id=run_id, execute=False, source_root=repo)
            rogue.unlink()

            # Preview returns 0 without deleting, then execute cleans version dir, manifests, workflows, and runs
            self.assertEqual(lifecycle.cleanup(version, run_id=run_id, execute=False, source_root=repo), 0)
            self.assertTrue(vdir.exists())
            self.assertEqual(lifecycle.cleanup(version, run_id=run_id, execute=True, source_root=repo), 0)
            self.assertFalse(vdir.exists())
            self.assertFalse(wf.exists())
            self.assertFalse((asc_dir / f"manifests/{run_id}.json").exists())
            self.assertFalse((asc_dir / f"runs/{run_id}.json").exists())


if __name__ == "__main__":
    unittest.main()

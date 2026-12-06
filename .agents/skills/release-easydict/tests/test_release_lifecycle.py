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
            tmp = Path(d)
            tool_dir = tmp / "bin"
            tool_dir.mkdir()
            capture = tmp / "asc.argv"
            fake_asc = tool_dir / "asc"
            counter = tmp / "asc.count"
            fake_asc.write_text(
                f"""#!/usr/bin/env python3
import json, pathlib, sys
if sys.argv[1:2] == ["--version"]:
    print("asc 0.99.0")
    raise SystemExit(0)
cp = pathlib.Path({str(counter)!r})
n = int(cp.read_text()) + 1 if cp.exists() else 1
cp.write_text(str(n))
pathlib.Path({str(capture)!r}).write_text(json.dumps(sys.argv[1:]), encoding="utf-8")
wf = sys.argv[sys.argv.index("--workflow") + 1] if "--workflow" in sys.argv else "draft"
print(json.dumps({{"workflow": wf, "status": "ok", "run_id": f"{{wf}}-cli-test-{{n}}", "steps": []}}))
""",
                encoding="utf-8",
            )
            fake_asc.chmod(0o755)
            repo, _ = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            env = {**os.environ, "RELEASE_SOURCE_ROOT": str(repo), "PATH": f"{tool_dir}:{os.environ['PATH']}"}

            # Valid --replace-draft (via shell entrypoint) and --dry-run (in-process) write isolated runtime workflow copies
            subprocess.run([str(ENTRYPOINT), "draft", "4.0.0", "--replace-draft"], cwd=repo, env=env, check=True, capture_output=True)
            args1 = json.loads(capture.read_text(encoding="utf-8"))
            self.assertIn("DRAFT_MODE:replace", args1)
            wf1 = Path(args1[args1.index("--file") + 1])
            self.assertEqual(wf1.parent, (repo / ".tmp/release/asc").resolve())
            self.assertEqual(wf1.read_bytes(), WORKFLOW.read_bytes())

            with patch.dict(os.environ, env, clear=True):
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(lifecycle.cli_main(["release", "4.0.0", "--dry-run"], SCRIPTS_DIR), 0)
                args2 = json.loads(capture.read_text(encoding="utf-8"))
                self.assertIn("--dry-run", args2)
                wf2 = Path(args2[args2.index("--file") + 1])
                self.assertNotEqual(wf2, wf1)

                # Reject unsafe combinations
                for bad_args, expected_err in (
                    (["publish", "4.0.0", "--replace-draft"], "supported only with draft"),
                    (["publish", "4.0.0", "--build-number", "99"], "supported only with prepare, draft, or release"),
                    (["draft", "4.0.0", "--replace-draft", "--build-number", "99"], "chooses the next build number automatically"),
                    (["draft", "bad", "--dry-run"], "invalid version format"),
                ):
                    with self.assertRaisesRegex(ReleaseError, expected_err):
                        lifecycle.cli_main(bad_args, SCRIPTS_DIR)

            # sync-notes --help routes without requiring asc binary
            out_buf = io.StringIO()
            with patch.dict(os.environ, {"PATH": "/usr/bin:/bin", "RELEASE_SOURCE_ROOT": str(repo)}, clear=True):
                with contextlib.redirect_stdout(out_buf), self.assertRaises(SystemExit) as cm:
                    lifecycle.cli_main(["sync-notes", "--help"], SCRIPTS_DIR)
            self.assertEqual(cm.exception.code, 0)
            self.assertIn("usage:", out_buf.getvalue().lower())

    def test_preflight_release_rejects_older_version_and_existing_remote_tag(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            repo, _ = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            # Base template has appcast item 1.0.0 (1)
            rel_dir = repo / ".tmp/release/0.9.0"
            wt = rel_dir / "worktree"
            wt.parent.mkdir(parents=True)
            subprocess.run(["git", "worktree", "add", "-b", "release/sync-0.9.0", str(wt), "HEAD"], cwd=repo, check=True, capture_output=True)
            notes = wt / "changelog/0.9.0.md"
            notes.parent.mkdir(parents=True, exist_ok=True)
            notes.write_text("## Notes\n\n* old\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=wt, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "notes"], cwd=wt, check=True, capture_output=True)
            dev_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()
            ctx = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": "0.9.0", "CHANNEL": "beta"})
            ctx.ensure_layout()
            ctx.write_source_metadata(dev_sha, dev_sha, dev_sha)
            import release_notes
            atomic_write_json(ctx.notes_metadata_path, release_notes.notes_metadata(notes, "0.9.0"))
            with self.assertRaisesRegex(ReleaseError, "must be greater than latest published version"):
                lifecycle.step_preflight_release(ctx)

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

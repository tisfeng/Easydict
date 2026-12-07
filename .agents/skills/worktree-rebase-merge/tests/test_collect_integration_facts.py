from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "collect-integration-facts.py"
SPEC = importlib.util.spec_from_file_location("collect_integration_facts", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
facts = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = facts
SPEC.loader.exec_module(facts)


def run_git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class CollectIntegrationFactsTests(unittest.TestCase):
    tmp_dir: tempfile.TemporaryDirectory[str]
    root: Path
    remote: Path
    main_wt: Path
    feature_wt: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp_dir = tempfile.TemporaryDirectory()
        cls.root = Path(cls.tmp_dir.name)
        cls.remote = cls.root / "remote.git"
        cls.main_wt = cls.root / "main"
        cls.feature_wt = cls.root / "feature"

        cls.main_wt.mkdir()
        run_git(cls.main_wt, "init", "-b", "main")
        run_git(cls.main_wt, "config", "user.name", "Test")
        run_git(cls.main_wt, "config", "user.email", "test@example.invalid")
        (cls.main_wt / "base.txt").write_text("base\n", encoding="utf-8")
        run_git(cls.main_wt, "add", "base.txt")
        run_git(cls.main_wt, "commit", "-m", "chore: seed")
        run_git(cls.root, "clone", "--bare", str(cls.main_wt), str(cls.remote))
        run_git(cls.main_wt, "remote", "add", "origin", str(cls.remote))

        run_git(cls.main_wt, "worktree", "add", "-b", "feat/demo", str(cls.feature_wt), "main")
        (cls.feature_wt / "feat.txt").write_text("feature\n", encoding="utf-8")
        run_git(cls.feature_wt, "add", "feat.txt")
        run_git(cls.feature_wt, "commit", "-m", "feat: add feat")

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp_dir.cleanup()

    def test_direct_commit_and_rebase_merge_modes(self) -> None:
        direct = facts.collect(self.main_wt, "main", None)
        self.assertEqual(direct["mode"], "direct-commit")
        self.assertTrue(direct["target"]["source_is_target"])

        rm = facts.collect(self.feature_wt, None, None)
        self.assertEqual(rm["mode"], "rebase-merge")
        self.assertEqual(rm["target_resolution"], {"kind": "remote-head", "remote": "origin"})
        self.assertEqual(rm["target"]["mode"], "existing-target-worktree")
        self.assertEqual(Path(rm["target"]["selected"]).resolve(), self.main_wt.resolve())
        self.assertEqual(rm["range"]["paths"], ["feat.txt"])
        self.assertEqual(len(rm["range"]["commits"]), 1)

    def test_dirty_target_and_detached_candidate(self) -> None:
        dirty_file = self.main_wt / "dirty.txt"
        dirty_file.write_text("dirty\n", encoding="utf-8")
        self.addCleanup(dirty_file.unlink, True)

        run_git(self.feature_wt, "checkout", "--detach", "HEAD")
        self.addCleanup(run_git, self.feature_wt, "checkout", "feat/demo")

        payload = facts.collect(self.feature_wt, "main", "feat/demo")
        self.assertIsNone(payload["target"]["selected"])
        self.assertFalse(payload["target"]["checkouts"][0]["clean"])
        # feat/demo already exists at same commit and is not checked out -> reuse.
        self.assertEqual(payload["source_branch"], {"name": "feat/demo", "action": "reuse"})

    def test_live_remote_head_failure_does_not_trust_cached_head(self) -> None:
        run_git(self.main_wt, "update-ref", "refs/remotes/origin/main", "HEAD")
        run_git(self.main_wt, "remote", "set-head", "origin", "main")
        bad_remote = self.root / "missing.git"
        run_git(self.main_wt, "remote", "set-url", "origin", str(bad_remote))
        self.addCleanup(run_git, self.main_wt, "remote", "set-url", "origin", str(self.remote))
        with self.assertRaises(facts.InspectionError) as ctx:
            facts.collect(self.feature_wt, None, None)
        self.assertIn("cached candidate (not selected)", str(ctx.exception))

    def test_cli_smoke(self) -> None:
        res = subprocess.run(
            [sys.executable, str(SCRIPT), "--source", str(self.feature_wt), "--target", "main"],
            check=True, capture_output=True, text=True,
        )
        payload = json.loads(res.stdout)
        self.assertEqual(payload["schema_version"], 2)
        self.assertEqual(payload["mode"], "rebase-merge")


if __name__ == "__main__":
    unittest.main()

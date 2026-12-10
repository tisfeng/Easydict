from __future__ import annotations

import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "branch_name.py"
spec = importlib.util.spec_from_file_location("branch_name_under_test", SCRIPT)
assert spec is not None and spec.loader is not None
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


class BranchNameTests(unittest.TestCase):
    def test_task_types_and_summary(self) -> None:
        for task_type in policy.TASK_TYPES:
            self.assertEqual(policy.task_name(task_type, "translate-text-2"), f"{task_type}/translate-text-2")
        for name in ("codex/translate-text", "claude/translate-text", "fix/Bad", "fix/two_words", "fix/two--words"):
            self.assertFalse(policy.is_task_name(name), name)
        for task_type, summary in (("codex", "text"), ("fix", "two words"), ("fix", "修复"), ("fix", "-text")):
            with self.assertRaises(ValueError):
                policy.task_name(task_type, summary)

    def test_explicit_names_remain_literal(self) -> None:
        self.assertEqual(policy.validate_literal("feature/Existing_Name"), "feature/Existing_Name")
        self.assertEqual(policy.validate_literal("dev"), "dev")
        for name in ("@{-1}", "-bad", "fix/bad..name", "fix/bad.lock", "bad\nname", "", "@", "a//b", "feat/中文"):
            if name == "feat/中文":
                self.assertEqual(policy.validate_literal(name), name)
            else:
                with self.assertRaises(ValueError, msg=name):
                    policy.validate_literal(name)

    def test_review_release_and_candidates(self) -> None:
        sha = "ABCDEF1234" + "0" * 30
        self.assertEqual(policy.review_name(42, sha), "review/pr-42-abcdef1234")
        self.assertEqual(policy.review_name(42, sha, merge_latest=True), "review/pr-42-merge-abcdef1234")
        for number, value in ((0, sha), (-1, sha), (42, "head"), (42, "../main")):
            with self.assertRaises(ValueError):
                policy.review_name(number, value)
        for version in ("2.25.0", "v0.7.3", "2.25.0-beta.1"):
            self.assertEqual(policy.release_name(version), f"release/sync-{version}")
        for version in ("../../main", "", "version", "2.25.0-Beta"):
            with self.assertRaises(ValueError):
                policy.release_name(version)
        self.assertEqual(policy.candidate_name("fix/text", 1), "fix/text")
        self.assertEqual(policy.candidate_name("fix/text", 2), "fix/text-2")
        with self.assertRaises(ValueError):
            policy.candidate_name("fix/text", 0)

    def test_cli_smoke(self) -> None:
        ok = subprocess.run([sys.executable, str(SCRIPT), "task", "--type", "fix", "--summary", "text"], text=True, capture_output=True)
        self.assertEqual(ok.returncode, 0)
        self.assertEqual(ok.stdout.strip(), "fix/text")
        bad = subprocess.run([sys.executable, str(SCRIPT), "validate", "--name", "@{-1}"], text=True, capture_output=True)
        self.assertEqual(bad.returncode, 2)


if __name__ == "__main__":
    unittest.main()

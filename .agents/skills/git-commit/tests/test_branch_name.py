from __future__ import annotations

import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location("branch_name", Path(__file__).resolve().parents[1] / "scripts" / "branch_name.py")
assert SPEC and SPEC.loader
policy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(policy)


class BranchNameTests(unittest.TestCase):
    def test_literal_and_generated_names(self) -> None:
        self.assertEqual(policy.validate_literal("feature/Existing_Name"), "feature/Existing_Name")
        self.assertEqual(policy.validate_literal("feat/中文"), "feat/中文")
        for bad in ("@{-1}", "-bad", "fix/a..b", "fix/a.lock", "bad\nname", "", "@", "HEAD", "a//b"):
            with self.assertRaises(ValueError, msg=bad):
                policy.validate_literal(bad)

        self.assertEqual(policy.task_name("fix", "translate-text-2"), "fix/translate-text-2")
        for args in (("codex", "text"), ("fix", "two words"), ("fix", "修复"), ("fix", "-text")):
            with self.assertRaises(ValueError):
                policy.task_name(*args)

        sha = "ABCDEF1234" + "0" * 30
        self.assertEqual(policy.review_name(42, sha, merge_latest=True), "review/pr-42-merge-abcdef1234")
        self.assertEqual(policy.release_name("v0.7.3-beta.1"), "release/sync-v0.7.3-beta.1")
        self.assertEqual(policy.candidate_name("fix/text", 2), "fix/text-2")
        for fn, args in ((policy.review_name, (0, sha)), (policy.review_name, (42, "../main")), (policy.release_name, ("../../main",)), (policy.candidate_name, ("fix/text", 0))):
            with self.assertRaises(ValueError):
                fn(*args)


if __name__ == "__main__":
    unittest.main()

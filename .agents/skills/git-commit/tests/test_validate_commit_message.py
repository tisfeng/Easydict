from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

SPEC = importlib.util.spec_from_file_location("validate_commit_message", Path(__file__).resolve().parents[1] / "scripts" / "validate-commit-message.py")
assert SPEC and SPEC.loader
validator = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = validator
SPEC.loader.exec_module(validator)

SEP = "-" * 70
EN = "fix(agent): enforce commit validation\n\ncontext: A.\n\nchange: B.\n\nimpact: C."
ZH = "fix(agent): 强制校验提交信息\n\n背景：一。\n\n变更：二。\n\n影响：三。"


class CommitMessageValidatorTests(unittest.TestCase):
    def test_valid_and_invalid_messages(self) -> None:
        refs = "References:\n- PR: https://github.com/example/repo/pull/1"
        co = "Co-authored-by: Alice <123+alice@users.noreply.github.com>"
        validator.validate_message(f"{ZH}\n\n{refs}\n\n{SEP}\n\n{EN}\n\n{refs}\n\n{co}\n", "bilingual")
        validator.validate_message("feat(api)!: drop v1\n\ncontext: A.\n\nchange: B.\n\nimpact: C.\n\nBREAKING CHANGE: Dropped.\n", "english")
        validator.validate_message("docs(readme): fix typo\n", "english")
        validator.validate_message(f"docs(readme): 修复拼写错误\n\n{SEP}\n\ndocs(readme): fix typo\n", "bilingual")
        validator.validate_message("refactor(cli): simplify parser\n\nRemove redundant branch.\n", "english")
        validator.validate_message("refactor(cli): simplify parser\n\nNote: keeps legacy flag.\n\nAPI: unchanged.\n", "english")

        for mode, msg in (
            ("english", EN.replace("fix(agent):", "badtype(agent):")),
            ("english", EN.replace("validation", "validation.")),
            ("english", EN.replace("change: B.", "result: B.")),
            ("english", f"{EN}\n\nFixes #12\n"),
            ("english", f"{EN}\n\nCloses: #12\n"),
            ("english", f"{EN}\n\nSigned-off-by: A <a@b.com>\n"),
            ("english", f"{EN}\n\nCo-authored-by: A <a@b.com>\nCo-authored-by: B <a@b.com>\n"),
            ("bilingual", f"{ZH}\n\n---\n\n{EN}\n"),
            ("bilingual", f"{ZH.replace('fix(', 'feat(')}\n\n{SEP}\n\n{EN}\n"),
            ("bilingual", f"{ZH}\n\n{SEP}\n\n{EN.replace('validation', '中文')}\n"),
            ("bilingual", f"{ZH}\n\n{refs}\n\n{SEP}\n\n{EN}\n\nReferences:\n- Other: https://github.com/example/repo/pull/2\n"),
        ):
            with self.assertRaises(validator.ValidationError, msg=msg[:60]):
                validator.validate_message(msg, mode)


if __name__ == "__main__":
    unittest.main()

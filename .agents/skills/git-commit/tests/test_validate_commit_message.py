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
EN = "fix(agent): enforce commit validation\n\nContext: A.\n\nChanges: B.\n\nImpact: C."
ZH = "fix(agent): 强制校验提交信息\n\n背景：一。\n\n变更：二。\n\n影响：三。"


class CommitMessageValidatorTests(unittest.TestCase):
    def test_issue_suffix(self) -> None:
        title = "fix: " + "a" * 71 + " #12"
        validator.validate_message(title, "english", short=True)
        with self.assertRaisesRegex(validator.ValidationError, "80"):
            validator.validate_message(title + "3", "english", short=True)
        validator.validate_message("fix: handle C# 12 files", "english", short=True)
        validator.validate_message("fix(theme): use #1a73e8 for links #12", "english", short=True)
        for subject in ("#1", "fix#1", "fix  #1", "fix #0", "fix #01", "fix (#1)",
                        "fix #1 later", "fix #1 #1", "fix #1 #2 #3", "fix owner/repo#1"):
            with self.subTest(subject=subject), self.assertRaisesRegex(validator.ValidationError, "Issue"):
                validator.validate_message("fix: " + subject, "english", short=True)
        with self.assertRaisesRegex(validator.ValidationError, "punctuation"):
            validator.validate_message("fix: handle files. #1", "english", short=True)

    def test_bilingual_issue_order(self) -> None:
        refs = "\n\nReferences:" + "".join(f"\n- https://github.com/example/repo/issues/{n}" for n in (1, 2, 3))
        zh = ZH.replace("提交信息", "提交信息 #1 #2") + refs
        en = EN.replace("validation", "validation #1 #2") + refs
        validator.validate_message(f"{zh}\n\n{SEP}\n\n{en}", "bilingual")
        for suffix in ("", " #1", " #2 #1", " #1 #3"):
            other = en.replace(" #1 #2", suffix)
            with self.subTest(suffix=suffix), self.assertRaisesRegex(validator.ValidationError, "Issue"):
                validator.validate_message(f"{zh}\n\n{SEP}\n\n{other}", "bilingual")

    def test_short_requires_explicit_opt_in_and_no_body(self) -> None:
        title = "docs(readme): fix typo"
        for mode, msg in (("english", title), ("bilingual", f"docs(readme): 修复拼写错误\n\n{SEP}\n\n{title}")):
            validator.validate_message(msg, mode, short=True)
            with self.assertRaisesRegex(validator.ValidationError, "paragraphs"):
                validator.validate_message(msg, mode)
            with self.assertRaisesRegex(validator.ValidationError, "--short"):
                validator.validate_message(msg + "\n\nNote: typo.", mode, short=True)

    def test_paragraphs_and_wrapping(self) -> None:
        en = EN + "\n\nTrade-offs: Keep compatibility.\nThis costs more memory."
        zh = ZH + "\n\n设计取舍：保留兼容性。\n这会增加内存开销。"
        validator.validate_message(f"{zh}\n\n{SEP}\n\n{en}", "bilingual")
        validator.validate_message(EN + "\nSee https://example.org for details.\nlocalhost:8080 is available\nat 12:30 UTC.", "english")
        for local, english in ((ZH, en), (zh, EN)):
            with self.assertRaisesRegex(validator.ValidationError, "section counts"):
                validator.validate_message(f"{local}\n\n{SEP}\n\n{english}", "bilingual")
        for msg in (
            "refactor(cli): simplify parser\n\nRemove redundant branch.",
            EN.replace("Context:", "context:"), EN.replace("Changes:", "Change:"),
            EN.replace("Changes:", "Impact:"), EN.replace("Changes: B.", "Changes:  B."),
            EN.replace("Impact: C.", "Impact: "), EN.replace("Impact: ", "Impact:"),
            EN.replace("\n\nChanges:", "\nChanges:"), EN + "\nNote: extra", EN + "\nImpact:repeated",
            EN + "\n\nVerification: passed", en + "\n\nTrade-offs: repeated",
        ):
            with self.subTest(msg=msg), self.assertRaises(validator.ValidationError):
                validator.validate_message(msg, "english")
        for local in (ZH.replace("影响：", "结果："), ZH.replace("背景：", "Context: "), ZH + "\n验证：通过"):
            with self.assertRaises(validator.ValidationError):
                validator.validate_message(f"{local}\n\n{SEP}\n\n{EN}", "bilingual")

    def test_headers_and_trailers(self) -> None:
        refs = "References:\n- PR: https://github.com/example/repo/pull/1"
        co = "Co-authored-by: Alice <123+alice@users.noreply.github.com>"
        validator.validate_message(f"{ZH}\n\n{refs}\n\n{SEP}\n\n{EN}\n\n{refs}\n\n{co}\n", "bilingual")
        validator.validate_message(f"{EN.replace('fix(agent):', 'feat(api)!:')}\n\nBREAKING CHANGE: Dropped.\n\n{refs}\n\n{co}", "english")

        for mode, msg in (
            ("english", EN.replace("fix(agent):", "badtype(agent):")),
            ("english", EN.replace("validation", "validation.")),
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

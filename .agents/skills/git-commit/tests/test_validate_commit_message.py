#!/usr/bin/env python3
"""In-process unit tests plus CLI stdin smoke test for validate-commit-message.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import subprocess
import sys
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "validate-commit-message.py"
SPEC = importlib.util.spec_from_file_location("validate_commit_message", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
validator = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = validator
SPEC.loader.exec_module(validator)

SEPARATOR = "-" * 70
EN_LABELS = ("context: ", "change: ", "impact: ")
ZH_LABELS = ("背景：", "变更：", "影响：")


def block(
    subject: str = "fix(agent): enforce commit message validation",
    body_count: int = 3,
    footer: str | None = None,
    labels: tuple[str, str, str] = EN_LABELS,
) -> str:
    bodies = [f"{labels[i] if i < len(labels) else ''}Body paragraph {i + 1}." for i in range(body_count)]
    parts = [subject, *bodies, *([footer] if footer else [])]
    return "\n\n".join(parts)


def bilingual(local: str | None = None, english: str | None = None, sep: str = SEPARATOR) -> str:
    loc = local or block("fix(agent): 强制校验提交信息", labels=ZH_LABELS)
    eng = english or block()
    return f"{loc}\n\n{sep}\n\n{eng}\n"


class CommitMessageValidatorTests(unittest.TestCase):
    def assert_valid(self, message: str, mode: str) -> None:
        validator.validate_message(message, mode)

    def assert_invalid(self, message: str, mode: str, expected_fragment: str = "") -> None:
        with self.assertRaises(validator.ValidationError, msg=message[:80]) as ctx:
            validator.validate_message(message, mode)
        if expected_fragment:
            self.assertIn(expected_fragment, str(ctx.exception))

    def test_valid_english_and_bilingual_with_refs_and_co_authors(self) -> None:
        self.assert_valid(block() + "\n", "english")
        self.assert_valid(
            block("feat(api)!: drop legacy endpoint", footer="BREAKING CHANGE: Removed v1 route.") + "\n",
            "english",
        )
        refs = "References:\n- PR: https://github.com/example/repo/pull/1"
        co = "Co-authored-by: Alice <123+alice@users.noreply.github.com>"
        msg = f"{block('fix(agent): 强制校验提交信息', labels=ZH_LABELS)}\n\n{refs}\n\n{SEPARATOR}\n\n{block()}\n\n{refs}\n\n{co}\n"
        self.assert_valid(msg, "bilingual")

    def test_rejects_invalid_headers_and_body_labels(self) -> None:
        for bad in (
            "\n" + block(),
            block("badtype(agent): invalid type"),
            block("fix(agent): trailing period."),
            block("fix(agent): 句末句号。"),
            block("fix(agent): " + "x" * 80),
            block(body_count=2),
            block(labels=("context: ", "result: ", "impact: ")),
            block(footer="Fixes #12"),
            block() + "\n\n```text\ncode\n```",
        ):
            self.assert_invalid(bad, "english")

    def test_rejects_invalid_bilingual_and_trailers(self) -> None:
        self.assert_invalid(bilingual(sep="-" * 10), "bilingual", "70 hyphens")
        self.assert_invalid(bilingual(local=block("feat(agent): 强制校验提交信息", labels=ZH_LABELS)), "bilingual", "matching type")
        self.assert_invalid(bilingual(local=block("fix(agent): enforce commit message validation", labels=ZH_LABELS)), "bilingual", "distinct")
        self.assert_invalid(bilingual(english=block("fix(agent): 包含中文")), "bilingual", "Han")
        self.assert_invalid(bilingual(local=block("fix(agent): english only subject", labels=ZH_LABELS)), "bilingual", "Han")

        r1 = "References:\n- A: https://github.com/example/a"
        r2 = "References:\n- B: https://github.com/example/b"
        self.assert_invalid(f"{block('fix(agent): 中文', labels=ZH_LABELS)}\n\n{r1}\n\n{SEPARATOR}\n\n{block()}\n\n{r2}\n", "bilingual", "References")
        self.assert_invalid(f"{block()}\n\nCo-authored-by: Alice <a@b.com>\nCo-authored-by: Alice2 <a@b.com>\n", "english", "duplicate email")

    def test_cli_stdin_smoke(self) -> None:
        res = subprocess.run(
            [sys.executable, str(SCRIPT), "--file", "-", "--mode", "english"],
            input=block() + "\n", text=True, capture_output=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("ok: valid english commit message", res.stdout)


if __name__ == "__main__":
    unittest.main()

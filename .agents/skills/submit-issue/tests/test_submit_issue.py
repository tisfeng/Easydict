from __future__ import annotations

import argparse
import contextlib
import importlib.util
import io
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

LOG_URL = "https://github.com/user-attachments/files/123/Easydict.log.2026.zip"


SCRIPT_PATH = Path(__file__).resolve().parents[1] / "scripts" / "submit_issue.py"
REPO_ROOT = Path(__file__).resolve().parents[4]
TEMPLATE_DIR = REPO_ROOT / ".github" / "ISSUE_TEMPLATE"

SPEC = importlib.util.spec_from_file_location("submit_issue", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
submit_issue = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = submit_issue
SPEC.loader.exec_module(submit_issue)


def log_zip(name="app/runtime.log", data=b"example") -> io.BytesIO:
    stream = io.BytesIO()
    with ZipFile(stream, "w") as archive:
        archive.writestr(name, data)
    stream.seek(0)
    return stream


def make_args(**overrides: object) -> argparse.Namespace:
    base = {
        "command": "plan",
        "repo": "tisfeng/Easydict",
        "repo_root": None,
        "label": [],
        "no_default_label": False,
        "kind": "bug",
        "lang": "zh",
        "title": "🐞 反馈问题：剪贴板翻译在空白时崩溃",
        "description": "空文本触发崩溃。",
        "reproducible": "可重现",
        "steps": "1. 复制空白文本\n2. 触发剪贴板翻译",
        "expected": "应提示无有效文本而不崩溃。",
        "app_version": "2.28.1",
        "device": "Apple M1 Pro, macOS 15.2",
        "logs": "" if overrides.get("kind") == "feature" else LOG_URL,
        "solution": "",
        "use_case": "",
        "reference": [],
        "has_screenshots": False,
        "screenshot": [],
        "screenshot_note": "",
        "screenshots_incomplete": False,
        "search_query": None,
        "screenshot_file": [],
    }
    base.update(overrides)
    return argparse.Namespace(**base)


def extract_yaml_field_labels(yaml_path: Path) -> list[str]:
    labels: list[str] = []
    for line in yaml_path.read_text(encoding="utf-8").splitlines():
        if m := re.match(r"^ {6}label:\s*(.+?)\s*$", line):
            val = m.group(1).strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in {'"', "'"}:
                val = val[1:-1]
            labels.append(val)
    return labels


class EasydictSubmitIssueTests(unittest.TestCase):
    def test_templates_match_github_issue_forms_and_placeholders(self) -> None:
        form_map = {
            ("bug", "zh"): ("cn_bug_report_zh.yml", ("description", "reproducible", "steps", "screenshots", "logs", "expected", "solution", "app_version", "device")),
            ("bug", "en"): ("en_bug_report.yml", ("description", "reproducible", "steps", "screenshots", "logs", "expected", "solution", "app_version", "device")),
            ("feature", "zh"): ("cn_feature_request.yml", ("description", "use_case", "solution")),
            ("feature", "en"): ("en_feature_request.yml", ("description", "use_case", "solution")),
        }
        for (kind, lang), (yaml_name, placeholders) in form_map.items():
            template_text = (submit_issue.ASSETS_DIR / f"{kind}_{lang}.md").read_text(encoding="utf-8")
            for field in placeholders:
                self.assertIn(f"{{{{{field}}}}}", template_text, f"{kind}_{lang}:{field}")
            yaml_labels = extract_yaml_field_labels(TEMPLATE_DIR / yaml_name)
            self.assertGreaterEqual(len(yaml_labels), len(placeholders))
            for label in yaml_labels:
                self.assertIn(f"### {label}", template_text, f"{kind}_{lang} missing heading for {label!r}")

    def test_render_bug_and_feature_in_zh_and_en(self) -> None:
        zh_bug, _ = submit_issue.render_issue_body(
            make_args(
                reference=["#1231 相关现象"],
                screenshot_note="无截图：问题表现为无 UI 反馈。",
            )
        )
        self.assertIn("### 问题描述", zh_bug)
        self.assertIn("### 应用版本\n\n2.28.1", zh_bug)
        self.assertIn(f"### 运行日志（zip 文件）\n\n[logs.zip]({LOG_URL})", zh_bug)
        self.assertIn("### 截图\n\n无截图：问题表现为无 UI 反馈。", zh_bug)
        self.assertNotIn(" PR ", zh_bug)
        self.assertIn("### 关联上下文\n\n- #1231 — 相关现象", zh_bug)

        en_bug, _ = submit_issue.render_issue_body(
            make_args(
                lang="en",
                title="🐞 Bug Report: Crash on empty pasteboard",
                reproducible="yes",
                app_version="2.28.1-beta.1",
            )
        )
        self.assertIn("### Is the issue consistently reproducible?\n\nReproducible", en_bug)
        self.assertIn("### App version\n\n2.28.1-beta.1", en_bug)
        self.assertIn(f"### Runtime log(zip file)\n\n[logs.zip]({LOG_URL})", en_bug)
        self.assertNotIn(" PR ", en_bug)
        self.assertNotIn("### References", en_bug)

        zh_feat, _ = submit_issue.render_issue_body(
            make_args(
                kind="feature",
                lang="zh",
                title="🚀 功能建议：支持关闭查词历史记录",
                description="增加开关控制是否保存历史。",
                use_case="隐私与磁盘空间管理。",
                reproducible="",
                steps="",
                expected="",
                app_version="",
                device="",
            )
        )
        self.assertIn("### 功能描述", zh_feat)
        self.assertIn("### 使用场景与影响", zh_feat)
        self.assertNotIn(" PR ", zh_feat)
        self.assertNotIn("### 截图", zh_feat)

        en_feat, _ = submit_issue.render_issue_body(
            make_args(
                kind="feature",
                lang="en",
                title="🚀 Feature Request: Toggle query history",
                description="Allow disabling history persistence.",
                use_case="Keep disk usage small.",
                screenshot=[("Settings mockup", "https://example.com/settings.png")],
                reproducible="",
                steps="",
                expected="",
                app_version="",
                device="",
            )
        )
        self.assertIn("### Screenshot\n\n![Settings mockup](<https://example.com/settings.png>)", en_feat)
        self.assertNotIn(" PR ", en_feat)

    def test_app_version_validation_and_cross_kind_rejection(self) -> None:
        for bad_version in ("", "latest", "最新", "最新版本", "unknown", "no version here", "2.28.1\n2.28.2"):
            with self.subTest(app_version=bad_version):
                with self.assertRaises(submit_issue.SubmitIssueError):
                    submit_issue.render_issue_body(make_args(app_version=bad_version))

        for good_version in ("2.28.1", "2.28.1-beta.1", "Easydict 2.28.1 (100)"):
            with self.subTest(app_version=good_version):
                body, _ = submit_issue.render_issue_body(make_args(app_version=good_version))
                self.assertIn(good_version, body)

        for disallowed in ({"app_version": "2.28.1"}, {"device": "Mac15,12"}, {"logs": "err"}):
            with self.subTest(disallowed=disallowed):
                feature_overrides: dict[str, object] = {
                    "kind": "feature",
                    "title": "🚀 功能建议：支持导出",
                    "description": "导出设置",
                    "use_case": "备份配置",
                    "reproducible": "",
                    "steps": "",
                    "expected": "",
                    "app_version": "",
                    "device": "",
                }
                feature_overrides.update(disallowed)
                with self.assertRaises(submit_issue.SubmitIssueError):
                    submit_issue.render_issue_body(make_args(**feature_overrides))

        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                submit_issue.build_parser().parse_args(["plan", "--kind", "dev", "--title", "dev: test"])

    def test_reproducible_normalization_and_validation(self) -> None:
        self.assertEqual(submit_issue.normalize_reproducible("yes", "zh"), "可重现")
        self.assertEqual(submit_issue.normalize_reproducible("no", "en"), "Non-reproducible")
        self.assertEqual(
            submit_issue.normalize_reproducible("可重现（撤销权限后 100% 复现）", "zh"),
            "可重现（撤销权限后 100% 复现）",
        )
        for bad in ("maybe", "可重现步骤", "sometimes"):
            with self.assertRaises(submit_issue.SubmitIssueError):
                submit_issue.normalize_reproducible(bad, "zh")

    def test_bug_requires_zip_before_submission(self) -> None:
        for lang in ("zh", "en"):
            for value in ("", " ", "N/A", "_No response_", "稍后补传", "error", "https://example.org/a.zip",
                          LOG_URL + ".txt", LOG_URL + "?a.zip", "missing.zip"):
                for command in ("plan", "apply"):
                    with self.subTest(lang=lang, value=value, command=command), self.assertRaisesRegex(
                        submit_issue.SubmitIssueError, "--logs"
                    ):
                        submit_issue.render_issue_body(make_args(lang=lang, command=command, logs=value))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "logs.zip"
            path.write_bytes(log_zip().getvalue())
            body, _ = submit_issue.render_issue_body(make_args(logs=str(path)))
            self.assertNotIn(tmp, body)
            with self.assertRaisesRegex(submit_issue.SubmitIssueError, "--logs"):
                submit_issue.apply_command(make_args(command="apply", logs=str(path)), Path.cwd())

    def test_invalid_upload_stops_before_github_write(self) -> None:
        encrypted = bytearray(log_zip().getvalue())
        encrypted[encrypted.index(b"PK\x01\x02") + 8] |= 1  # central directory encryption flag
        for response in (io.BytesIO(b"html"), log_zip("image.png"), log_zip(data=b""), io.BytesIO(encrypted)):
            with (
                patch.object(submit_issue, "urlopen", return_value=response),
                patch.object(submit_issue, "resolve_repository") as resolve,
                self.assertRaisesRegex(submit_issue.SubmitIssueError, "--logs"),
            ):
                submit_issue.apply_command(make_args(command="apply"), Path.cwd())
            resolve.assert_not_called()

    def test_pagination_and_zip_limit(self):
        pages = [dict(data=dict(repository=dict(issues=dict(nodes=[dict(title=title)], pageInfo=dict(hasNextPage=more)))))
                 for title, more in [("other", True), ("exact", False)]]
        with patch.object(submit_issue, "run_json", return_value=pages):
            self.assertEqual(submit_issue.exact_matches(Path.cwd(), "exact"), [dict(title="exact")])
            pages.pop()
            with self.assertRaises(submit_issue.SubmitIssueError):
                submit_issue.exact_matches(Path.cwd(), "exact")
        with patch.object(submit_issue, "MAX_LOG_BYTES", 10), patch.object(submit_issue, "urlopen", return_value=log_zip()):
            with self.assertRaisesRegex(submit_issue.SubmitIssueError, "limit"):
                submit_issue.verify_uploaded_logs(LOG_URL)

    def test_rewrite_only_staged_image_and_count_appended_videos(self):
        path = "attachments/attachment-1.png"
        refs = [("shot", path, False), ("clip", "attachments/attachment-2.mov", True)]
        body = f"Example ./{path}\n\n![shot](./{path})"
        url = "https://github.com/user-attachments/assets/image"
        actual = body.replace(f"](./{path})", f"]({url})")
        self.assertFalse(submit_issue.verify_media(body, actual, refs))
        actual += "\n\nhttps://github.com/user-attachments/assets/video"
        self.assertTrue(submit_issue.verify_media(body, actual, refs))
        with self.assertRaises(submit_issue.SubmitIssueError):
            submit_issue.verify_media(body, actual.replace("./" + path, url), refs)

    def test_media_cannot_bypass_log_readback(self) -> None:
        issue = {"title": "Bug", "state": "OPEN", "labels": [], "body": "Screenshot only"}
        with self.assertRaisesRegex(submit_issue.SubmitIssueError, "log attachment"):
            submit_issue.verify_issue(issue, "Bug", [], "", logs=LOG_URL, lang="en")

    def test_attachment_validation_and_inplace_upload_rendering(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "a.png"
            empty.write_bytes(b"")
            with self.assertRaises(submit_issue.SubmitIssueError):
                submit_issue.attachment_files(make_args(screenshot_file=[("shot", str(empty))]))

            archive = Path(tmp) / "logs.zip"
            archive.write_bytes(b"PK")
            with self.assertRaises(submit_issue.SubmitIssueError) as ctx:
                submit_issue.attachment_files(make_args(screenshot_file=[("logs", str(archive))]))
            self.assertIn("attachment url via --logs", str(ctx.exception).lower())

            shot = Path(tmp) / "shot.png"
            shot.write_bytes(b"png-bytes")
            repo_graphql = {
                "data": {
                    "repository": {
                        "nameWithOwner": "tisfeng/Easydict",
                        "isFork": False,
                        "isArchived": False,
                        "hasIssuesEnabled": True,
                        "labels": {"nodes": [{"name": "bug"}, {"name": "enhancement"}], "pageInfo": {"hasNextPage": False}},
                        "parent": None,
                    }
                }
            }
            captured_upload_body: list[str] = []

            def fake_run_json(cmd: list[str], *, cwd: Path) -> object:
                if cmd[:3] == ["gh", "api", "graphql"]:
                    if "--paginate" in cmd:
                        return [dict(data=dict(repository=dict(issues=dict(nodes=[], pageInfo=dict(hasNextPage=False)))))]
                    return repo_graphql
                if cmd[:3] == ["gh", "issue", "list"]:
                    return []
                if cmd[:3] == ["gh", "issue", "view"]:
                    return {
                        "number": 1500,
                        "url": "https://github.com/tisfeng/Easydict/issues/1500",
                        "title": "🐞 反馈问题：剪贴板翻译在空白时崩溃",
                        "body": captured_upload_body[0].replace("./attachments/attachment-1.png", "https://example.com/image.png"),
                        "state": "OPEN",
                        "labels": [{"name": "bug"}],
                    }
                raise AssertionError(f"unexpected run_json: {cmd}")

            def fake_run_cmd(cmd: list[str], *, cwd: Path, check: bool = True):
                if cmd[:3] == ["gh", "issue", "create"]:
                    body_text = Path(cmd[cmd.index("--body-file") + 1]).read_text(encoding="utf-8")
                    captured_upload_body.append(body_text)
                    return submit_issue.subprocess.CompletedProcess(cmd, 0, "https://github.com/tisfeng/Easydict/issues/1500\n", "")
                raise AssertionError(f"unexpected run_command: {cmd}")

            with (
                patch.object(submit_issue, "run_json", side_effect=fake_run_json),
                patch.object(submit_issue, "run_command", side_effect=fake_run_cmd),
                patch.object(submit_issue, "urlopen", side_effect=lambda *a, **kw: log_zip()),
            ):
                res = submit_issue.apply_command(
                    make_args(command="apply", has_screenshots=True, screenshot_file=[("Crash dialog", str(shot))]),
                    Path.cwd(),
                )
                with patch.object(submit_issue, "exact_matches", return_value=[dict(url=res["issue_url"])]):
                    args = make_args(command="apply", has_screenshots=True, screenshot_file=[("Crash dialog", str(shot))])
                    reused = submit_issue.apply_command(args, Path.cwd())
                    self.assertTrue(reused["needs_screenshots"])
                    self.assertIn("not uploaded", reused["attachment_warning"])
                    args.description = "Different problem"
                    with self.assertRaisesRegex(submit_issue.SubmitIssueError, "body differs"):
                        submit_issue.apply_command(args, Path.cwd())
            self.assertEqual(res["issue_action"], "created")
            self.assertFalse(res["needs_screenshots"])
            self.assertIn("### 截图\n\n![Crash dialog](./attachments/attachment-1.png)", captured_upload_body[0])

    def test_resolve_repository_rejects_archived_and_disabled(self) -> None:
        with patch.object(
            submit_issue,
            "run_json",
            return_value={
                "data": {
                    "repository": {
                        "nameWithOwner": "tisfeng/Easydict",
                        "isFork": False,
                        "isArchived": True,
                        "hasIssuesEnabled": True,
                        "labels": {"nodes": [], "pageInfo": {"hasNextPage": False}},
                        "parent": None,
                    }
                }
            },
        ):
            with self.assertRaises(submit_issue.SubmitIssueError):
                submit_issue.resolve_repository(make_args(), Path.cwd())

        with patch.object(
            submit_issue,
            "run_json",
            return_value={
                "data": {
                    "repository": {
                        "nameWithOwner": "tisfeng/Easydict",
                        "isFork": False,
                        "isArchived": False,
                        "hasIssuesEnabled": False,
                        "labels": {"nodes": [], "pageInfo": {"hasNextPage": False}},
                        "parent": None,
                    }
                }
            },
        ):
            with self.assertRaises(submit_issue.SubmitIssueError):
                submit_issue.resolve_repository(make_args(), Path.cwd())

    def test_plan_and_apply_create_and_idempotent_reuse(self) -> None:
        repo_graphql_payload = {
            "data": {
                "repository": {
                    "nameWithOwner": "tisfeng/Easydict",
                    "isFork": False,
                    "isArchived": False,
                    "hasIssuesEnabled": True,
                    "labels": {"nodes": [{"name": "bug"}, {"name": "enhancement"}], "pageInfo": {"hasNextPage": False}},
                    "parent": None,
                }
            }
        }
        created_issues: list[dict] = []

        def fake_run_json(cmd: list[str], *, cwd: Path) -> object:
            if cmd[:3] == ["gh", "api", "graphql"]:
                if "--paginate" in cmd:
                    return [dict(data=dict(repository=dict(issues=dict(nodes=list(created_issues), pageInfo=dict(hasNextPage=False)))))]
                return repo_graphql_payload
            if cmd[:3] == ["gh", "issue", "list"]:
                return list(created_issues)
            if cmd[:3] == ["gh", "issue", "view"]:
                return created_issues[0]
            raise AssertionError(f"unexpected run_json: {cmd}")

        def fake_run_cmd(cmd: list[str], *, cwd: Path, check: bool = True):
            if cmd[:3] == ["gh", "issue", "create"]:
                body = Path(cmd[cmd.index("--body-file") + 1]).read_text(encoding="utf-8")
                created_issues.append(
                    {
                        "number": 1501,
                        "url": "https://github.com/tisfeng/Easydict/issues/1501",
                        "title": "🐞 反馈问题：剪贴板翻译在空白时崩溃",
                        "body": body,
                        "state": "OPEN",
                        "labels": [{"name": "bug"}],
                    }
                )
                return submit_issue.subprocess.CompletedProcess(cmd, 0, "https://github.com/tisfeng/Easydict/issues/1501\n", "")
            raise AssertionError(f"unexpected run_command: {cmd}")

        with (
            patch.object(submit_issue, "run_json", side_effect=fake_run_json),
            patch.object(submit_issue, "run_command", side_effect=fake_run_cmd),
            patch.object(submit_issue, "urlopen", side_effect=lambda *a, **kw: log_zip()),
        ):
            plan = submit_issue.plan_command(make_args(), Path.cwd())
            self.assertEqual(plan["mode"], "plan")
            self.assertEqual(plan["labels"], ["bug"])
            self.assertTrue(plan["default_label_applied"])

            res1 = submit_issue.apply_command(make_args(command="apply"), Path.cwd())
            self.assertEqual(res1["issue_action"], "created")
            self.assertEqual(res1["issue_verification"]["status"], "passed")

            res2 = submit_issue.apply_command(make_args(command="apply"), Path.cwd())
            self.assertEqual(res2["issue_action"], "reused")

            created_issues[0]["body"] = "edited by maintainer"
            with self.assertRaises(submit_issue.SubmitIssueError):
                submit_issue.apply_command(make_args(command="apply"), Path.cwd())


if __name__ == "__main__":
    unittest.main()

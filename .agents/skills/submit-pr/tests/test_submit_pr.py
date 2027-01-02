from __future__ import annotations

import argparse
from contextlib import ExitStack
import importlib.util
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("submit_pr", Path(__file__).resolve().parents[1] / "scripts" / "submit_pr.py")
assert SPEC and SPEC.loader
sp = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = sp
SPEC.loader.exec_module(sp)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def make_args(update: bool = False, **over: object) -> argparse.Namespace:
    base: dict[str, object] = {
        "command": "plan", "repo": None, "repo_root": None, "base": None, "base_remote": None, "head_remote": None,
        "head_branch": None, "protected_branch": [], "title": None if update else "feat(cli): lean pr",
        "context": None if update else "Ctx.", "changes": None if update else "Chg.", "verification": None if update else "- OK.",
        "manual_verification": None, "historical_pr": [], "issue": [], "related_pr": [], "issue_policy": "neutral", "ui_change": False, "media": [], "media_files": [],
        "screenshots_incomplete": False, "media_incomplete": False, "draft": False, "expected_head_sha": None, "expected_plan_sha256": None,
        "update_existing": update, "pr": None, "body_file": None, "allow_media_change": False, "allow_stale_references": False,
        "expected_base_sha": None, "expected_pr_updated_at": None, "expected_pr_body_sha256": None,
        "expected_pr_title": None, "expected_new_body_sha256": None,
    }
    base.update(over)
    return argparse.Namespace(**base)


def lock_kwargs(plan: dict[str, object], **extra: object) -> dict[str, object]:
    keys = ("expected_head_sha", "expected_base_sha", "expected_pr_updated_at", "expected_pr_body_sha256", "expected_new_body_sha256")
    return {**{k: plan[k] for k in keys if plan.get(k) is not None}, **extra}


def seed_repo(root: Path) -> tuple[Path, Path, str, str]:
    repo, bare = root / "repo", root / "remote.git"
    repo.mkdir()
    git(repo, "init", "-b", "main")
    git(repo, "config", "user.name", "Test")
    git(repo, "config", "user.email", "t@example.invalid")
    (repo / "a.txt").write_text("base\n", encoding="utf-8")
    git(repo, "add", "a.txt")
    git(repo, "commit", "-m", "chore: seed")
    base_sha = git(repo, "rev-parse", "HEAD")
    git(root, "clone", "--bare", str(repo), str(bare))
    git(repo, "remote", "add", "origin", str(bare))
    git(repo, "update-ref", "refs/remotes/origin/main", base_sha)
    git(repo, "checkout", "-b", "feat/demo")
    (repo / "a.txt").write_text("v1\n", encoding="utf-8")
    git(repo, "add", "a.txt")
    git(repo, "commit", "-m", "feat(cli): change a")
    return repo, bare, base_sha, git(repo, "rev-parse", "HEAD")


class SubmitPRTests(unittest.TestCase):
    def test_update_attachment_scope_and_exact_readback(self) -> None:
        args = make_args(True, body_file="body.md", attach=["./a.png"])
        with self.assertRaisesRegex(sp.SubmitPRError, "--allow-media-change"):
            sp.validate_update_flags(args)
        args.allow_media_change = True
        with self.assertRaisesRegex(sp.SubmitPRError, "from inspect"):
            sp.validate_update_flags(args)
        body = "- [x] kept\n\n![A](./a.png)\n\n![](./demo.mp4)"
        uploads = {"./demo.mp4": "video", "./a.png": "image"}
        url = "https://github.com/user-attachments/assets/"
        remote = body.replace("./a.png", url + "abc").replace("![](./demo.mp4)", url + "def")
        self.assertEqual(sp.verify_update_uploads(body, remote, uploads), [])
        for changed in (remote.replace("[x]", "[ ]"), remote.replace("github.com", "example.org"), remote + " extra"):
            with self.assertRaisesRegex(sp.SubmitPRError, "unexpected"):
                sp.verify_update_uploads(body, changed, uploads)

    def test_condense_verification_without_rewriting_legacy_sections(self) -> None:
        history = [
            "✅ abc1234 构建通过", "✅ def5678 再次构建", "✅ 静态检查", "✅ 单测",
            "❌ OCR 冷启动超时", "✅ 重启后恢复", "✅ 截图识别", "✅ 划词翻译",
            "✅ 快捷键取词", "⚠️ 无双屏", "⚠️ 未连接外接键盘",
        ]
        verbose = "\n".join(f"- {result}" for result in history)
        concise = "- ✅ 构建、静态检查和单测通过\n- ✅ 截图 OCR 识别正确\n- ✅ 划词和快捷键取词均能显示译文"
        verbose_body = sp.render_pr_body(sp.prepare_content(make_args(verification=verbose)))
        self.assertTrue(any("verification:" in w for w in sp.quality_warnings(verbose_body, False)))
        manual = "- [x] 保留维护者确认"
        body = sp.render_pr_body(sp.prepare_content(make_args(changes="- OCR", verification=concise, manual_verification=manual)))
        self.assertFalse(sp.quality_warnings(body, False))
        legacy = body.replace("Agent 验证 / Agent Verification", "验证 / Verification") + "## 效果演示 / Demo\n![图](a.png)\n"
        remote = legacy.replace(concise, verbose)
        args = make_args(True, body_file="-")
        edited = remote.replace("Ctx.", "New.")
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(edited.encode()))):
            self.assertEqual(sp.apply_pr_body_updates(remote, args), edited)
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(legacy.encode()))):
            self.assertEqual(sp.apply_pr_body_updates(remote, args), legacy)

    def test_demo_between_manual_steps_and_links(self) -> None:
        args = sp.build_parser().parse_args([
            "plan", "--title", "fix: preserve exports", "--context", "Data loss",
            "--changes", "- **Confirm** before replacing", "--verification", "- ⚠️ Offline",
            "--manual-verification", "- [ ] Cancel and check original",
            "--screenshot-file", "Before", "original.gif", "--video-file", "Cancel", "cancel.mp4",
            "--issue", "#12 Original report", "--historical-pr", "https://github.com/a/b/pull/2", "Earlier UI",
        ])
        content = sp.prepare_content(args)
        upload = sp.render_pr_body(content)
        self.assertNotIn("<!--", upload)
        sections = sp.parse_pr_body(upload).by_key()
        self.assertEqual(list(sections), ["context", "changes", "verification", "manual_verification", "media", "issues"])
        self.assertIn("attachments/attachment-1.gif", sections["media"].content)
        self.assertIn("attachments/attachment-2.mp4", sections["media"].content)
        self.assertIn("Earlier UI", sections["issues"].content)
        remote = upload.replace("[ ]", "[x]").replace("![](attachments/attachment-2.mp4)", "Maintainer note")
        with self.assertRaisesRegex(sp.SubmitPRError, "media section"):
            sp._preserve_media(remote, remote.replace("Maintainer note", ""))
        self.assertEqual(sp._preserve_media(remote, remote.replace("Earlier UI", "Prior UI")),
                         remote.replace("Earlier UI", "Prior UI"))
        args.issue_policy = "forbid"
        args.manual_verification = "- [ ] Fixes #12"
        with self.assertRaisesRegex(sp.SubmitPRError, "auto-closing"):
            sp.render_pr_body(sp.prepare_content(args))

    def test_create_with_body_file_and_guards(self) -> None:
        custom_args = sp.build_parser().parse_args([
            "plan", "--title", "feat(api): adapt repo template", "--body-file", "-", "--ui-change",
        ])
        sp.validate_update_flags(custom_args)
        custom_body = "## Summary\nCustom repo template body.\n"
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(custom_body.encode()))):
            content = sp.prepare_content(custom_args)
        self.assertEqual(sp.render_pr_body(content), custom_body)
        self.assertTrue(content.needs_media)
        custom_body += "\n![Settings](https://example.com/settings.png)\n"
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(custom_body.encode()))):
            self.assertFalse(sp.prepare_content(custom_args).needs_media)
        incomplete_args = sp.build_parser().parse_args([
            "plan", "--title", "feat(api): adapt repo template", "--body-file", "-", "--ui-change", "--media-incomplete",
        ])
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(custom_body.encode()))):
            self.assertTrue(sp.prepare_content(incomplete_args).needs_media)

        conflict_args = sp.build_parser().parse_args([
            "plan", "--title", "feat(api): conflict", "--body-file", "-", "--context", "x",
        ])
        with self.assertRaisesRegex(sp.SubmitPRError, "cannot be combined with --body-file"):
            sp.validate_update_flags(conflict_args)

        forbid_args = sp.build_parser().parse_args([
            "plan", "--title", "fix(api): guard", "--body-file", "-", "--issue-policy", "forbid",
        ])
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(b"Fixes #99\n"))):
            forbid_content = sp.prepare_content(forbid_args)
        with self.assertRaisesRegex(sp.SubmitPRError, "auto-closing"):
            sp.render_pr_body(forbid_content)

    def test_ui_compare_table_folding_attachments_and_warnings(self) -> None:
        # 4 compare groups: first 3 stay visible as intact tables, 4th folds as a whole group.
        cli = [
            "plan", "--title", "fix(ui): align settings", "--context", "Misaligned rows",
            "--changes", "- **Layout** align dark mode labels", "--verification", "- ✅ Verified in Debug build",
            "--manual-verification", "- [ ] Check dark mode settings alignment", "--ui-change",
            "--compare", "Settings | Dark [macOS]", "https://example.com/b1.png", "https://example.com/a1.png",
            "--compare", "Popup", "https://example.com/b2.png", "https://example.com/a2.png",
            "--compare", "Toolbar", "https://example.com/b3.png", "https://example.com/a3.png",
            "--compare", "Popover", "https://example.com/b4.png", "https://example.com/a4.png",
        ]
        body = sp.render_pr_body(sp.prepare_content(sp.build_parser().parse_args(cli)))
        media_text = sp.parse_pr_body(body).by_key()["media"].content
        self.assertIn("**Settings | Dark \\[macOS\\]**", media_text)
        self.assertIn(
            "| ![Settings \\| Dark \\[macOS\\] - Before](<https://example.com/b1.png>) | "
            "![Settings \\| Dark \\[macOS\\] - After](<https://example.com/a1.png>) |",
            media_text,
        )
        before_details, details = media_text.split("<details>", 1)
        self.assertIn("a3.png", before_details)
        self.assertNotIn("b4.png", before_details)
        self.assertIn("b4.png", details)
        self.assertIn("a4.png", details)
        self.assertFalse(any("Before/After" in w for w in sp.quality_warnings(body, ui_change=True)))

        # Protected media check on comparison table in update mode.
        self.assertEqual(sp._preserve_media(body, body.replace("Misaligned rows", "Fixed rows")), body.replace("Misaligned rows", "Fixed rows"))
        with self.assertRaisesRegex(sp.SubmitPRError, "media"):
            sp._preserve_media(body, body.replace("https://example.com/b1.png", "https://example.com/other.png"))

        # Identical before/after URLs, pipe character in URL, and update-existing rejection.
        dup_url = make_args(media=[sp.MediaAttachment("compare", "Same", "https://example.com/x.png", "https://example.com/x.png")])
        with self.assertRaisesRegex(sp.SubmitPRError, "differ"):
            sp.render_pr_body(sp.prepare_content(dup_url))
        pipe_url = make_args(media=[sp.MediaAttachment("compare", "Pipe", "https://example.com/x.png?s=1|2", "https://example.com/y.png")])
        with self.assertRaisesRegex(sp.SubmitPRError, "HTTPS URL"):
            sp.render_pr_body(sp.prepare_content(pipe_url))
        with self.assertRaisesRegex(sp.SubmitPRError, "--compare"):
            sp.validate_update_flags(make_args(True, media=[sp.MediaAttachment("compare", "C", "https://example.com/b.png", "https://example.com/a.png")]))

        # Quality warning: single GitHub asset screenshot still warns; standalone video & --media-incomplete exempt.
        single_img = sp.render_pr_body(sp.prepare_content(make_args(
            ui_change=True,
            media=[sp.MediaAttachment("screenshot", "Settings", "https://github.com/user-attachments/assets/abc-123")],
        )))
        self.assertTrue(any("Before/After" in w for w in sp.quality_warnings(single_img, ui_change=True)))
        video_only = sp.render_pr_body(sp.prepare_content(make_args(
            ui_change=True,
            media=[sp.MediaAttachment("video", "Animation", "https://github.com/user-attachments/assets/abc-123")],
        )))
        self.assertFalse(any("Before/After" in w for w in sp.quality_warnings(video_only, ui_change=True)))
        incomplete = sp.render_pr_body(sp.prepare_content(make_args(ui_change=True, media_incomplete=True)))
        self.assertFalse(any("Before/After" in w for w in sp.quality_warnings(incomplete, ui_change=True)))

        # --compare-file expands to 2 attachments and stages both with gh pr create --attach.
        with tempfile.TemporaryDirectory() as tmp:
            before_f = Path(tmp) / "before.png"
            after_f = Path(tmp) / "after.jpg"
            before_f.write_bytes(b"png")
            after_f.write_bytes(b"jpg")
            file_args = sp.build_parser().parse_args([
                "plan", "--title", "fix(ui): contrast", "--context", "Low contrast",
                "--changes", "- **Theme** boost contrast", "--verification", "- ✅ Verified",
                "--ui-change", "--compare-file", "Query Window", str(before_f), str(after_f),
            ])
            file_body = sp.render_pr_body(sp.prepare_content(file_args))
            self.assertIn("![Query Window - Before](attachments/attachment-1.png)", file_body)
            self.assertIn("![Query Window - After](attachments/attachment-2.jpg)", file_body)
            expanded = sp.expand_attachment_files(sp.prepare_content(file_args).media_files)
            self.assertEqual([f.label for f in expanded], ["Query Window - Before", "Query Window - After"])
            sp.validate_attachments(expanded)
            # Identical before/after path is rejected at prepare_content (plan) time and validate_attachments.
            with self.assertRaisesRegex(sp.SubmitPRError, "differ"):
                sp.prepare_content(make_args(media_files=[sp.MediaAttachment("compare", "Dup", str(before_f), str(before_f))]))
            same_file = sp.expand_attachment_files([sp.MediaAttachment("compare", "Dup", str(before_f), str(before_f))])
            with self.assertRaisesRegex(sp.SubmitPRError, "twice"):
                sp.validate_attachments(same_file)

    def test_body_media_forbid_and_branch_guards(self) -> None:
        # Render + issue_policy=forbid in body and title.
        body = sp.render_pr_body(sp.prepare_content(make_args(
            issue=["#12 Fix"], ui_change=True,
            media=[sp.MediaAttachment("video", "Demo", "https://github.com/user-attachments/assets/abc-123")],
        )))
        self.assertIn("https://github.com/user-attachments/assets/abc-123", body)
        for bad in (make_args(context="Fixes #9", issue_policy="forbid"), make_args(title="fix: Fixes #9", issue_policy="forbid")):
            with self.assertRaises(sp.SubmitPRError):
                sp.render_pr_body(sp.prepare_content(bad))

        # Protected branch and empty attachment checks.
        ctx = sp.RepositoryContext("o/r", "origin", "main", "o/r", "origin", "https://github.com/o/r.git", "main", "main", "WRITE")
        with self.assertRaises(sp.SubmitPRError):
            sp.preflight_branch_safety(ctx, make_args(head_branch="feat/x"), validated=set())
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "e.png"
            empty.write_bytes(b"")
            with self.assertRaisesRegex(sp.SubmitPRError, "empty"):
                sp.validate_attachments([sp.MediaAttachment("screenshot", "E", str(empty))])

            # Flag separation + CRLF/media parsing + protected media rejections + explicit override.
            for bad_args in (make_args(body_file="/tmp/x"), make_args(pr=7), make_args(True, manual_verification="x"), make_args(True, changes="x"), make_args(True, allow_media_change=True)):
                with self.assertRaises(sp.SubmitPRError):
                    sp.validate_update_flags(bad_args)

            tricky = "## 背景 / Context\r\n\r\n```md\r\n## 变更内容 / Changes\r\n```\r\n<!-- ## 验证 / Verification -->\r\n## 变更内容 / Changes\r\n\r\nOld.\r\n\r\n## 截图 / Screenshots\r\n\r\n![Kept](<https://example.com/a.png>)\r\n"
            self.assertEqual([s.key for s in sp.parse_pr_body(tricky).sections], ["context", "changes", "media"])
            bf = Path(tmp) / "body.md"
            updated = tricky.replace("Old.", "New.")
            bf.write_bytes(updated.encode("utf-8"))
            self.assertEqual(sp.apply_pr_body_updates(tricky, make_args(True, body_file=str(bf))), updated)
            with patch.object(sys, "stdin", io.TextIOWrapper(io.BytesIO(updated.encode("utf-8")), encoding="utf-8")):
                self.assertEqual(sp.apply_pr_body_updates(tricky, make_args(True, body_file="-")), updated)

            bf.write_bytes(updated.replace("\r\n", "\n").encode())
            preserved = sp.apply_pr_body_updates(tricky, make_args(True, body_file=str(bf)))
            self.assertEqual(preserved.split("## 截图 / Screenshots")[1], tricky.split("## 截图 / Screenshots")[1])
            self.assertIn("New.", preserved)
            no_media = "## 背景 / Context\n\nCtx\n\n## 变更内容 / Changes\n\nOld\n"
            ref_doc = "## 变更内容 / Changes\n\nOld\n\n## 截图 / Screenshots\n\n![A][r]\n\n[r]: https://example.com/r.png\n"
            for remote_txt, bad_txt in (
                (tricky, tricky.replace("![Kept](<https://example.com/a.png>)", "")),
                (no_media, no_media + "\n![Added](https://example.com/x.png)\n"),
                ("S\n\n![P](https://example.com/p.png)\n", "S\n\n<!-- ![P](https://example.com/p.png) -->\n"),
                ("S\n\n![P](https://example.com/p.png)\n", "S\n\n\\![P](https://example.com/p.png)\n"),
                (ref_doc, "## 变更内容 / Changes\n\n[r]: https://evil.example/x.png\n\nNew\n\n## 截图 / Screenshots\n\n![A][r]\n\n[r]: https://example.com/r.png\n"),
            ):
                bf.write_text(bad_txt, encoding="utf-8")
                with self.assertRaises(sp.SubmitPRError):
                    sp.apply_pr_body_updates(remote_txt, make_args(True, body_file=str(bf)))

            bf.write_text(tricky.replace("![Kept](<https://example.com/a.png>)", "N/A"), encoding="utf-8")
            self.assertNotIn("a.png", sp.apply_pr_body_updates(tricky, make_args(True, body_file=str(bf), allow_media_change=True)))

    def test_create_reuse_and_detached_head(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo, bare, _, head_sha = seed_repo(Path(tmp))
            prs: list[dict] = []
            info = sp.RepositoryInfo("acme/project", "main", False, None, "WRITE")

            def fake_json(cmd: list[str], *, cwd: Path) -> object:
                return list(prs) if cmd[2] == "list" else prs[0]

            def fake_run(cmd: list[str], *, cwd: Path, check: bool = True) -> subprocess.CompletedProcess[str]:
                if cmd == ["gh", "pr", "create", "--help"]:
                    return subprocess.CompletedProcess(cmd, 0, "  --attach file", "")
                if cmd[:3] == ["gh", "pr", "create"]:
                    prs.append({
                        "number": 7, "url": "https://github.com/acme/project/pull/7", "state": "OPEN", "baseRefName": "main",
                        "headRefName": cmd[cmd.index("--head") + 1], "headRefOid": head_sha, "title": "feat(cli): lean pr",
                        "body": Path(cmd[cmd.index("--body-file") + 1]).read_text(encoding="utf-8"), "isDraft": False,
                        "isCrossRepository": False, "closingIssuesReferences": [], "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
                    })
                    return subprocess.CompletedProcess(cmd, int("--attach" in cmd), "https://github.com/acme/project/pull/7\n", "")
                return subprocess.run(cmd, cwd=cwd, check=False, capture_output=True, text=True)

            with ExitStack() as st:
                st.enter_context(patch.object(sp, "inspect_remotes", return_value=({"origin": "acme/project"}, {"origin": "acme/project"}, {"origin": str(bare)})))
                st.enter_context(patch.object(sp, "github_repo_info", return_value=info))
                st.enter_context(patch.object(sp, "run_json", side_effect=fake_json))
                st.enter_context(patch.object(sp, "run_command", side_effect=fake_run))

                plan = sp.plan_command(make_args(), repo)
                self.assertTrue(plan["quality_warnings"])
                self.assertNotIn("media", sp.parse_pr_body(plan["body"]).by_key())
                self.assertEqual(plan["planned_branch_action"], "current")
                with self.assertRaisesRegex(sp.SubmitPRError, "expected-plan-sha256"):
                    sp.apply_command(make_args(command="apply"), repo)
                create = make_args(command="apply", expected_head_sha=head_sha, expected_plan_sha256=plan["plan_sha256"])
                self.assertEqual(sp.apply_command(create, repo)["pr_action"], "created")
                self.assertEqual(sp.apply_command(create, repo)["pr_action"], "reused")

                prs.clear()
                video = make_args(ui_change=True, media=[sp.MediaAttachment("video", "Demo", "https://example.org/watch/123")])
                video.expected_plan_sha256 = sp.plan_command(video, repo)["plan_sha256"]
                for action in ("created", "reused"):
                    result = sp.apply_command(video, repo)
                    self.assertEqual((result["pr_action"], result["needs_media"]), (action, False))

                prs[0]["title"] = "changed on github"
                with self.assertRaises(sp.SubmitPRError):
                    sp.apply_command(video, repo)

                prs.clear()
                git(repo, "checkout", "--detach", "HEAD")
                args = make_args(head_branch="feat/detached")
                args.expected_plan_sha256 = sp.plan_command(args, repo)["plan_sha256"]
                # A sibling commit appears remotely between preview and apply.
                sibling = git(repo, "commit-tree", "HEAD^{tree}", "-p", "main", "-m", "parallel")
                git(repo, "push", "origin", f"{sibling}:refs/heads/feat/detached")
                with self.assertRaisesRegex(sp.SubmitPRError, "changed after preview"):
                    sp.apply_command(args, repo)
                self.assertFalse(prs)
                self.assertEqual(git(repo, "branch", "--list", "feat/detached*"), "")
                self.assertEqual(git(bare, "rev-parse", "feat/detached"), sibling)
                self.assertEqual(git(bare, "branch", "--list", "feat/detached-2"), "")
                image = Path(tmp) / "shot.png"
                image.write_bytes(b"png")
                args.media_files = [sp.MediaAttachment("screenshot", "Shot", str(image))]
                refreshed = sp.plan_command(args, repo)
                self.assertEqual(refreshed["head_branch"], "feat/detached-2")
                args.expected_plan_sha256 = refreshed["plan_sha256"]
                args.media_incomplete = True
                with self.assertRaisesRegex(sp.SubmitPRError, "changed after preview"):
                    sp.apply_command(args, repo)
                self.assertFalse(prs)
                self.assertEqual(git(bare, "branch", "--list", "feat/detached-2"), "")
                args.media_incomplete = False
                res = sp.apply_command(args, repo)
                self.assertTrue(res["needs_media"])
                self.assertEqual(res["pr_verification"]["attachments_status"], "partial_failure")
                reused = sp.apply_command(args, repo)
                self.assertTrue(reused["needs_media"])
                self.assertEqual(reused["pr_verification"]["attachments_status"], "skipped_reused_pr")
                self.assertEqual((res["branch_action"], git(repo, "branch", "--show-current")), ("created", ""))

    def test_public_fork_requires_confirmed_visibility_owner_and_parent(self) -> None:
        context = sp.RepositoryContext("up/p", "upstream", "main", "me/p", "origin", "", "main", None, "READ")
        active = dict(visibility="PUBLIC", isArchived=False, isDisabled=False)
        base = dict(active, nameWithOwner="up/p", databaseId=11, viewerPermission="READ")
        head = dict(active, nameWithOwner="me/p", databaseId=22, viewerPermission="WRITE", isFork=True, parent={"databaseId": 11})
        data = dict(viewer={"login": "me"}, base=base, head=head)
        with patch.object(sp, "github_post", return_value={"data": data}):
            self.assertEqual(sp.public_fork_target(context, "test")["repository_id"], 22)
            for obj, changes in (
                (base, dict(visibility="PRIVATE")), (base, dict(viewerPermission=None)),
                (head, dict(visibility="INTERNAL")), (head, dict(viewerPermission="READ")),
                (head, dict(parent={"databaseId": 12})), (head, dict(isFork=False)),
                (head, dict(isArchived=True)), (head, dict(databaseId=None)), (data, dict(viewer={"login": "other"})),
            ):
                with self.subTest(changes=changes), patch.dict(obj, changes), self.assertRaisesRegex(sp.SubmitPRError, "HTTPS"):
                    sp.public_fork_target(context, "test")

    def test_fork_create_resume_and_concurrent_edit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
            root = Path(tmp)
            repo, bare, base, head = seed_repo(root)
            pr = dict(number=7, url="https://github.com/up/p/pull/7", state="OPEN", baseRefName="main", baseRefOid=base,
                      headRefName="feat/demo", headRefOid=head, headRepositoryOwner={"login": "me"}, headRepository={"name": "p"},
                      isDraft=False, isCrossRepository=True, closingIssuesReferences=[], title="feat(cli): lean pr",
                      updatedAt="2027-01-01T00:00:00Z", commits=[], files=[])
            target = dict(method="public_head_fork", repository="me/p", repository_id=22, viewer="me", base="up/p", base_id=11)
            asset = "https://github.com/user-attachments/assets/"
            writes = []
            receipts = io.StringIO()
            def read(cmd, *, cwd):
                if cmd[:3] == ["gh", "repo", "view"]:
                    fork = cmd[3] == "me/p"
                    return dict(nameWithOwner=cmd[3], defaultBranchRef={"name": "main"}, isFork=fork,
                                parent={"name": "p", "owner": {"login": "up"}} if fork else None,
                                viewerPermission="WRITE" if fork else "READ")
                if cmd[:2] == ["gh", "api"]:
                    return [{"number": 7, "base": {"ref": "main"}, "head": {"sha": head, "repo": {"full_name": "me/p"}}}] if writes else []
                self.assertEqual(cmd[:3], ["gh", "pr", "view"])
                return dict(pr)

            def run(cmd, *, cwd, check=True):
                if cmd[0] == "git":
                    return subprocess.run(cmd, cwd=cwd, check=check, capture_output=True, text=True)
                self.assertIn(cmd[2], ("create", "edit"))
                self.assertNotIn("--attach", cmd)
                writes.append(cmd[2])
                pr["body"] = Path(cmd[cmd.index("--body-file") + 1]).read_text()
                return subprocess.CompletedProcess(cmd, 0, pr["url"], "")

            stack.enter_context(patch.object(sp, "inspect_remotes", return_value=({"origin": "up/p"}, {"origin": "me/p"}, {"origin": str(bare)})))
            stack.enter_context(patch.object(sp, "run_json", side_effect=read))
            stack.enter_context(patch.object(sp, "run_command", side_effect=run))
            stack.enter_context(patch.object(sp, "github_token", return_value="test"))
            stack.enter_context(patch.object(sp, "public_fork_target", return_value=target))
            post = stack.enter_context(patch.object(sp, "github_post", side_effect=[
                {"url": asset + "a"}, sp.SubmitPRError("HTTP 415"), {"url": asset + "b"}]))
            stack.enter_context(patch("sys.stderr", receipts))
            a, b = root / "a.png", root / "b.png"
            a.write_bytes(b"a")
            b.write_bytes(b"b")
            args = make_args(media_files=[sp.MediaAttachment("compare", "UI", str(a), str(b))])
            plan = sp.plan_command(args, repo)
            self.assertEqual(plan["upload_target"], target)
            post.assert_not_called()
            args.expected_plan_sha256 = plan["plan_sha256"]
            with patch.dict(target, repository_id=33), self.assertRaisesRegex(sp.SubmitPRError, "changed after preview"):
                sp.apply_command(args, repo)
            a.write_bytes(b"changed")
            with self.assertRaisesRegex(sp.SubmitPRError, "changed after preview"):
                sp.apply_command(args, repo)
            a.write_bytes(b"a")
            post.assert_not_called()
            with self.assertRaisesRegex(sp.SubmitPRError, "HTTP 415"):
                sp.apply_command(args, repo)
            self.assertFalse(writes)
            receipt = receipts.getvalue().split("--reuse-asset ")[1].split()
            self.assertEqual(receipt, [plan["attachments"]["attachments/attachment-1.png"], asset + "a"])
            args.reuse_asset = [receipt]
            args.expected_plan_sha256 = sp.plan_command(args, repo)["plan_sha256"]
            self.assertEqual(sp.apply_command(args, repo)["pr_verification"]["body_checked"], "full")
            self.assertIn(asset + "a", pr["body"])
            self.assertIn(asset + "b", pr["body"])
            self.assertEqual(sp.apply_command(args, repo)["pr_action"], "reused")
            self.assertEqual(post.call_count, 3)

            body = root / "body.md"
            pr["body"] += "\n- [x] checked\n"
            body.write_text(pr["body"] + "\n![new](./a.png)\n")
            update = make_args(True, body_file=str(body), attach=["./a.png"], allow_media_change=True,
                               expected_pr_updated_at=pr["updatedAt"], expected_pr_body_sha256=sp.body_fingerprint(pr["body"]))
            update.__dict__.update(lock_kwargs(sp.plan_command(update, repo)))
            def upload(token, path, stream, *, size):
                self.assertIn("repository_id=22", path)
                self.assertIn("content_type=image%2Fpng", path)
                self.assertEqual((stream.read(), size), (b"a", 1))
                pr["body"] += "new note"
                return {"url": asset + "c"}
            post.side_effect = upload
            with self.assertRaisesRegex(sp.SubmitPRError, "body changed concurrently"):
                sp.apply_command(update, repo)
            self.assertEqual(writes, ["create"])
            body.write_text(pr["body"] + "\n![new](./a.png)\n")
            update.expected_pr_body_sha256 = sp.body_fingerprint(pr["body"])
            update.reuse_asset = [receipts.getvalue().rsplit("--reuse-asset ", 1)[1].split()]
            update.__dict__.update(lock_kwargs(sp.plan_command(update, repo)))
            self.assertEqual(sp.apply_command(update, repo)["pr_verification"]["attachments_status"], "uploaded")
            self.assertIn("[x] checked\nnew note", pr["body"])
            self.assertIn(asset + "c", pr["body"])
            self.assertEqual(writes, ["create", "edit"])

    def test_update_existing_drift_locks_pagination_and_recovery(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo, bare, base_sha, first_sha = seed_repo(root)
            (repo / "OldHelper.swift").write_text("final class LegacyFooManager {}\n", encoding="utf-8")
            git(repo, "add", "OldHelper.swift")
            git(repo, "commit", "-m", "feat(core): add LegacyFooManager")
            pushed_sha = git(repo, "rev-parse", "HEAD")
            git(repo, "push", "origin", "feat/demo")

            (repo / "OldHelper.swift").unlink()
            (repo / "NewService.swift").write_text("final class NewBarService {}\n", encoding="utf-8")
            git(repo, "add", "-A")
            git(repo, "commit", "-m", "refactor(core): replace LegacyFooManager")

            remote_body = "## 背景 / Context\n\nIntro.\n\n## 变更内容 / Changes\n\n- Added `LegacyFooManager` in `OldHelper.swift`.\n\n## 验证 / Verification\n\n- Ran 5 tests.\n\n## 截图 / Screenshots\n\n![Kept](<https://example.com/kept.png>)\n"
            pr: dict[str, object] = {
                "number": 7, "url": "https://github.com/acme/project/pull/7", "state": "OPEN", "baseRefName": "main",
                "baseRefOid": base_sha, "headRefName": "feat/demo", "headRefOid": pushed_sha, "title": "feat(core): old",
                "body": remote_body, "updatedAt": "2026-12-11T08:00:00Z", "isDraft": True, "isCrossRepository": False,
                "closingIssuesReferences": [], "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
                "commits": [{"oid": first_sha, "messageHeadline": "v1"}, {"oid": pushed_sha, "messageHeadline": "old"}],
                "files": [{"path": "OldHelper.swift", "additions": 1, "deletions": 0, "changeType": "ADDED"}],
            }
            state: dict[str, object] = {"capped": False, "stale_after_push": False, "mutate_on_push": None, "edits": 0, "pushes": 0, "pushed_once": False}

            def fake_json(cmd: list[str], *, cwd: Path) -> object:
                if cmd[:3] == ["gh", "pr", "list"]:
                    if state["capped"]:
                        # Exactly 100 unrelated entries so PR #8 is only discoverable via REST page 2.
                        return [{"number": 900 + i, "baseRefName": "main", "headRefName": "feat/demo", "headRefOid": "dead", "isCrossRepository": False, "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": f"f{i}"}} for i in range(100)]
                    return [dict(pr)]
                if cmd[:4] == ["gh", "api", "-X", "GET"] and "pulls" in cmd[4]:
                    if "page=1" in cmd:
                        return [{"number": 900 + i, "base": {"ref": "main"}, "head": {"sha": "dead", "repo": {"full_name": f"f{i}/project"}}} for i in range(100)]
                    return [{"number": 8, "base": {"ref": "release"}, "head": {"sha": pushed_sha, "repo": {"full_name": "acme/project"}}}]
                if cmd[:3] == ["gh", "pr", "view"]:
                    res = dict(pr)
                    if state["stale_after_push"] and state["pushed_once"]:
                        state["stale_after_push"] = False
                        res["headRefOid"] = pushed_sha
                    return res
                raise AssertionError(cmd)

            def fake_run(cmd: list[str], *, cwd: Path, check: bool = True) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["git", "push"]:
                    state["pushes"] = int(state["pushes"]) + 1
                    res = subprocess.run(cmd, cwd=cwd, check=False, capture_output=True, text=True)
                    if res.returncode == 0:
                        state["pushed_once"] = True
                        pr["headRefOid"] = cmd[-1].split(":", 1)[0]
                        pr["updatedAt"] = "2026-12-11T08:05:00Z"
                        if state["mutate_on_push"] == "body":
                            pr["body"] = str(pr["body"]) + "\n"
                        elif state["mutate_on_push"] == "base":
                            tip = git(repo, "commit-tree", "main^{tree}", "-p", "main", "-m", "advance again")
                            git(repo, "push", "origin", f"{tip}:refs/heads/main")
                    return res
                if cmd == ["gh", "pr", "edit", "--help"]:
                    return subprocess.CompletedProcess(cmd, 0, "  --attach file" if not state.get("legacy") else "--body-file", "")
                if cmd[:3] == ["gh", "pr", "edit"]:
                    state["edits"] = int(state["edits"]) + 1
                    pr["body"] = Path(cmd[cmd.index("--body-file") + 1]).read_bytes().decode("utf-8")
                    paths = [Path(cmd[i + 1]) for i, flag in enumerate(cmd) if flag == "--attach"]
                    for i, path in enumerate(paths):
                        self.assertEqual(path.parent, Path(cmd[cmd.index("--body-file") + 1]).parent)
                        self.assertEqual(path.read_bytes(), path.name.encode())
                        if i:
                            raise sp.SubmitPRError("upload interrupted")
                        url = "https://github.com/user-attachments/assets/" + path.stem
                        pr["body"] = str(pr["body"]).replace("./" + path.name, url)
                    if "--title" in cmd:
                        pr["title"] = cmd[cmd.index("--title") + 1]
                    pr["updatedAt"] = "2026-12-11T08:05:05Z"
                    return subprocess.CompletedProcess(cmd, 0, str(pr["url"]) + "\n", "")
                return subprocess.run(cmd, cwd=cwd, check=False, capture_output=True, text=True)

            with ExitStack() as st:
                st.enter_context(patch.object(sp, "POLL_DELAY_SECONDS", 0))
                st.enter_context(patch.object(sp, "inspect_remotes", return_value=({"origin": "acme/project"}, {"origin": "acme/project"}, {"origin": str(bare)})))
                st.enter_context(patch.object(sp, "github_repo_info", return_value=sp.RepositoryInfo("acme/project", "main", False, None, "WRITE")))
                st.enter_context(patch.object(sp, "run_json", side_effect=fake_json))
                st.enter_context(patch.object(sp, "run_command", side_effect=fake_run))

                pr["closingIssuesReferences"] = [{"number": 9}]
                with self.assertRaisesRegex(sp.SubmitPRError, "auto-closing"):
                    sp.inspect_command(make_args(command="inspect", issue_policy="forbid"), repo)
                pr["closingIssuesReferences"] = []
                insp = sp.inspect_command(make_args(command="inspect"), repo)
                tokens = {i["token"] for i in insp["drift_signals"]["stale_reference_candidates"]}
                self.assertTrue({"OldHelper.swift", "LegacyFooManager"} <= tokens)

                bf = root / "body.md"
                clean_body = remote_body.replace("- Added `LegacyFooManager` in `OldHelper.swift`.", "- Added `NewBarService` in `NewService.swift`.").replace("Ran 5 tests.", "Ran 12 tests.")
                bf.write_text(clean_body, encoding="utf-8")
                plan = sp.plan_command(make_args(True, command="plan", title="refactor(core): new", body_file=str(bf)), repo)

                # 1) Prose-only tampering after preview triggers SHA-256 lock (not media guard) before any push.
                bf.write_text(clean_body.replace("Ran 12 tests.", "Ran 99 tests."), encoding="utf-8")
                with self.assertRaisesRegex(sp.SubmitPRError, "proposed PR body changed after preview"):
                    sp.apply_command(make_args(True, command="apply", body_file=str(bf), **lock_kwargs(plan)), repo)
                self.assertEqual((state["pushes"], state["edits"]), (0, 0))
                bf.write_text(clean_body, encoding="utf-8")

                # 2) Capped 100-item pr list falls back to REST page 2 and catches cross-base sibling PR #8 before push.
                state["capped"] = True
                with self.assertRaisesRegex(sp.SubmitPRError, "PR #8"):
                    sp.apply_command(make_args(True, command="apply", pr=7, base="main", body_file=str(bf), **lock_kwargs(plan)), repo)
                self.assertEqual(state["pushes"], 0)
                state["capped"] = False

                # The target advances independently, including a conflict and a target-only file.
                git(repo, "checkout", "main")
                (repo / "a.txt").write_text("conflict\n")
                (repo / "BaseOnly.swift").write_text("struct BaseOnly {}\n")
                git(repo, "add", "-A")
                git(repo, "commit", "-m", "advance base")
                advanced = git(repo, "rev-parse", "HEAD")
                git(repo, "push", "origin", "main")
                # Model a stale tracking ref explicitly, independent of Git's push-side updates.
                git(repo, "update-ref", "refs/remotes/origin/main", base_sha, advanced)
                self.assertEqual(git(bare, "rev-parse", "main"), advanced)
                git(repo, "checkout", "feat/demo")
                stale = sp.inspect_command(make_args(command="inspect"), repo)
                self.assertTrue(stale["drift_signals"]["base_moved_remotely"])
                self.assertEqual((stale["base_sha"], stale["remote_base_sha"]), (base_sha, advanced))
                # The PR metadata need not match either the live tip or the merge base.
                pr.update(baseRefOid=first_sha, mergeable="CONFLICTING")
                with self.assertRaisesRegex(sp.SubmitPRError, "base moved after preview"):
                    sp.apply_command(make_args(True, command="apply", body_file=str(bf), **lock_kwargs(plan)), repo)
                self.assertEqual((state["pushes"], state["edits"]), (0, 0))
                with self.assertRaisesRegex(sp.SubmitPRError, "HEAD does not contain"):
                    sp.plan_command(make_args(), repo)
                insp = sp.inspect_command(make_args(command="inspect"), repo)
                self.assertEqual((insp["base_sha"], insp["merge_base_sha"]), (advanced, base_sha))
                self.assertEqual(insp["remote_pr"]["baseRefOid"], first_sha)
                self.assertFalse(insp["drift_signals"]["base_moved_remotely"])
                self.assertEqual(set(insp["local_range"]["files"]), {"a.txt", "NewService.swift"})
                self.assertEqual(set(insp["drift_signals"]["incremental_files"]), {"OldHelper.swift", "NewService.swift"})
                clean_body = clean_body.replace("Intro.", "See `BaseOnly.swift` on main.")
                bf.write_text(clean_body)
                plan = sp.plan_command(make_args(True, title="refactor(core): new", body_file=str(bf)), repo)
                self.assertFalse(plan["proposed_drift_signals"]["stale_reference_candidates"])

                # Stop on post-push base drift. Recover without another push.
                state["mutate_on_push"] = "base"
                with self.assertRaisesRegex(sp.SubmitPRError, "base tip moved"):
                    sp.apply_command(make_args(True, command="apply", title="refactor(core): new", body_file=str(bf), **lock_kwargs(plan)), repo)
                self.assertEqual((state["pushes"], state["edits"], pr["body"]), (1, 0, remote_body))
                git(repo, "fetch", "origin", "main")
                plan = sp.plan_command(make_args(True, title="refactor(core): new", body_file=str(bf)), repo)
                res = sp.apply_command(make_args(True, command="apply", title="refactor(core): new", body_file=str(bf), expected_pr_title=plan["expected_pr_title"], **lock_kwargs(plan)), repo)
                self.assertEqual((res["pr_action"], res["pr_verification"]["status"], state["edits"]), ("updated", "passed", 1))

                self.assertEqual((res["base_is_ancestor"], res["mergeable"]), (False, "CONFLICTING"))
                bf.write_text(clean_body.replace("Ran 12", "Ran 13"))
                body_plan = sp.plan_command(make_args(True, body_file=str(bf)), repo)
                self.assertEqual(body_plan["proposed_drift_signals"]["incremental_files"], [])
                res = sp.apply_command(make_args(True, command="apply", body_file=str(bf), **lock_kwargs(body_plan)), repo)
                self.assertEqual((res["push_action"], state["pushes"], state["edits"]), ("reused", 1, 2))
                self.assertIn("kept.png", str(pr["body"]))

                # Complete a push and edit in one apply with unchanged, non-tip PR metadata.
                (repo / "NewService.swift").write_text("final class NewBarService { let v = 2 }\n", encoding="utf-8")
                git(repo, "add", "NewService.swift")
                git(repo, "commit", "-m", "chore: v2")
                bf.write_text(clean_body.replace("Ran 12 tests.", "Ran 15 tests."), encoding="utf-8")
                plan2 = sp.plan_command(make_args(True, command="plan", body_file=str(bf)), repo)
                state["mutate_on_push"] = None
                state["pushed_once"] = False
                state["stale_after_push"] = True
                res = sp.apply_command(make_args(True, command="apply", body_file=str(bf), **lock_kwargs(plan2)), repo)
                self.assertEqual((res["push_action"], res["body_updated"], res["pr_verification"]["status"]),
                                 ("updated", True, "passed"))
                self.assertEqual(git(bare, "rev-parse", "feat/demo"), res["head_sha"])
                self.assertEqual(pr["body"], bf.read_text())
                self.assertFalse(state["stale_after_push"])

                # A settings screenshot alone cannot demonstrate the resulting UI.
                git(repo, "commit", "--allow-empty", "-m", "adjust result view")
                flags = dict(ui_change=True, media_incomplete=True)
                push_plan = sp.plan_command(make_args(True, **flags), repo)
                self.assertTrue(push_plan["needs_media"])
                res = sp.apply_command(make_args(True, command="apply", **flags, **lock_kwargs(push_plan)), repo)
                self.assertEqual((res["push_action"], res["needs_media"], state["edits"]), ("updated", True, 3))
                self.assertEqual(pr["body"], bf.read_text())

                # Concurrent remote body edit during push aborts before gh pr edit.
                git(repo, "commit", "--allow-empty", "-m", "retry verification")
                bf.write_text(clean_body.replace("Ran 12 tests.", "Ran 16 tests."))
                plan2 = sp.plan_command(make_args(True, command="plan", body_file=str(bf)), repo)
                state["mutate_on_push"] = "body"
                with self.assertRaisesRegex(sp.SubmitPRError, "body changed concurrently"):
                    sp.apply_command(make_args(True, command="apply", body_file=str(bf), **lock_kwargs(plan2)), repo)
                self.assertEqual(state["edits"], 3)
                # Retry a partial edit from the latest remote body, without another text change.
                state["mutate_on_push"] = None
                refs = ["./after.png", "./word.png"]
                for ref in refs:
                    (bf.parent / ref).write_bytes(Path(ref).name.encode())
                bf.write_text(str(pr["body"]) + "\n![A](./after.png) | ![B](./word.png)\n")
                options = dict(body_file=str(bf), attach=refs, allow_media_change=True,
                               expected_pr_body_sha256=sp.body_fingerprint(pr["body"]), expected_pr_updated_at=pr["updatedAt"])
                state["legacy"] = True
                with self.assertRaisesRegex(sp.SubmitPRError, "HTTPS"):
                    sp.plan_command(make_args(True, **options), repo)
                state["legacy"] = False
                with self.assertRaisesRegex(sp.SubmitPRError, "no --attach: ./word.png"):
                    sp.plan_command(make_args(True, **(options | {"attach": refs[:1]})), repo)
                preview = sp.plan_command(make_args(True, **options), repo)
                edit = make_args(True, command="apply", **(options | lock_kwargs(preview)))
                (bf.parent / refs[0]).write_bytes(b"changed")
                with self.assertRaisesRegex(sp.SubmitPRError, "changed after preview"):
                    sp.apply_command(edit, repo)
                self.assertEqual(state["edits"], 3)
                (bf.parent / refs[0]).write_bytes(b"after.png")
                partial = sp.apply_command(edit, repo)
                self.assertEqual(partial["missing_attachments"], ["./word.png"])
                self.assertTrue(partial["needs_media"])
                self.assertIn("upload interrupted", partial["attachment_warning"])
                with self.assertRaisesRegex(sp.SubmitPRError, "body changed concurrently"):
                    sp.apply_command(edit, repo)
                bf.write_text(str(pr["body"]))
                options["attach"] = refs[1:]
                options.update(expected_pr_body_sha256=partial["pr_body_sha256"], expected_pr_updated_at=partial["pr_updated_at"])
                retry = sp.plan_command(make_args(True, **options), repo)
                self.assertFalse(retry["has_body_drift"])
                done = sp.apply_command(make_args(True, command="apply", **(options | lock_kwargs(retry))), repo)
                self.assertEqual(done["pr_verification"]["attachments_status"], "uploaded")
                self.assertEqual(state["edits"], 5)
                self.assertIn("kept.png", pr["body"])
                self.assertIn("assets/after", pr["body"])
                self.assertIn("assets/word", pr["body"])
                sibling = git(repo, "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "other contributor")
                git(repo, "push", "origin", f"{sibling}:refs/heads/feat/demo")
                pr["headRefOid"] = sibling
                git(repo, "commit", "--allow-empty", "-m", "local change")
                with self.assertRaisesRegex(sp.SubmitPRError, "diverged"):
                    sp.plan_command(make_args(True), repo)
                self.assertEqual(git(bare, "rev-parse", "feat/demo"), sibling)


    def test_resolve_context_skips_unrelated_contributor_remotes_and_allows_mixed_case_scope(self) -> None:
        self.assertEqual(sp.validate_title_text("feat(SwiftUI): add panel"), "feat(SwiftUI): add panel")
        with tempfile.TemporaryDirectory() as tmp:
            repo, bare, _, head_sha = seed_repo(Path(tmp))
            queried: list[str] = []

            def fake_repo_info(_root: Path, repository: str) -> sp.RepositoryInfo:
                queried.append(repository)
                if repository == "acme/project":
                    return sp.RepositoryInfo("acme/project", "main", False, None, "WRITE")
                raise sp.SubmitPRError(f"deleted fork: {repository}")

            remotes = {
                "origin": "acme/project",
                "contrib1": "contrib1/project",
                "deleted-fork": "ghost/project",
            }
            push_urls = {"origin": str(bare), "contrib1": "https://github.com/contrib1/project.git", "deleted-fork": "https://github.com/ghost/project.git"}
            with (
                patch.object(sp, "inspect_remotes", return_value=(remotes, dict(remotes), push_urls)),
                patch.object(sp, "github_repo_info", side_effect=fake_repo_info),
            ):
                ctx = sp.resolve_repository_context(make_args(), repo)
            self.assertEqual((ctx.base_repository, ctx.base_remote, ctx.head_remote), ("acme/project", "origin", "origin"))
            self.assertEqual(queried, ["acme/project"])

            # Contributor with read-only origin + branch tracking origin/main still discovers writable fork.
            git(repo, "config", "branch.feat/demo.remote", "origin")
            fork_remotes = {"origin": "acme/project", "fork": "alice/project"}
            fork_urls = {"origin": str(bare), "fork": "https://github.com/alice/project.git"}

            def fake_fork_info(_root: Path, repository: str) -> sp.RepositoryInfo:
                if repository == "acme/project":
                    return sp.RepositoryInfo("acme/project", "main", False, None, "READ")
                return sp.RepositoryInfo("alice/project", "main", True, "acme/project", "ADMIN")

            with (
                patch.object(sp, "inspect_remotes", return_value=(fork_remotes, dict(fork_remotes), fork_urls)),
                patch.object(sp, "github_repo_info", side_effect=fake_fork_info),
            ):
                ctx_fork = sp.resolve_repository_context(make_args(), repo)
            self.assertEqual((ctx_fork.base_remote, ctx_fork.head_remote, ctx_fork.head_repository), ("origin", "fork", "alice/project"))

            # Non-priority custom remote failure surfaces original error without duplicate queries.
            git(repo, "config", "--unset", "branch.feat/demo.remote")
            custom_calls: list[str] = []

            def fail_once(_root: Path, repository: str) -> sp.RepositoryInfo:
                custom_calls.append(repository)
                raise sp.SubmitPRError("gh auth failed")

            with (
                patch.object(sp, "inspect_remotes", return_value=({"github": "acme/project"}, {"github": "acme/project"}, {"github": str(bare)})),
                patch.object(sp, "github_repo_info", side_effect=fail_once),
                self.assertRaisesRegex(sp.SubmitPRError, "gh auth failed"),
            ):
                sp.resolve_repository_context(make_args(), repo)
            self.assertEqual(custom_calls, ["acme/project"])

            # _existing_git_objects isolates CR-containing specs and rejects ambiguous outputs.
            found = sp._existing_git_objects(repo, [f"{head_sha}:bad\rpath", f"{head_sha}:a.txt", f"{head_sha}:missing.txt"])
            self.assertEqual(found, {f"{head_sha}:a.txt"})
            fake_ambig = subprocess.CompletedProcess([], 0, b"blob\nfoo ambiguous\n", b"")
            with patch.object(sp.subprocess, "run", return_value=fake_ambig):
                self.assertEqual(sp._existing_git_objects(repo, ["ok", "ambig"]), {"ok"})

            # Overlapping identifiers (e.g. ReviewAPI + ReviewAPIError) must not false-positive as stale.
            (repo / "api.py").write_text("class ReviewAPIError(Exception): pass\n# old ReviewAPI note\n", encoding="utf-8")
            git(repo, "add", "api.py")
            git(repo, "commit", "-m", "feat: add api")
            base_api = git(repo, "rev-parse", "HEAD")
            (repo / "api.py").write_text("class ReviewAPIError(Exception): pass\n", encoding="utf-8")
            git(repo, "add", "api.py")
            git(repo, "commit", "-m", "chore: trim comment")
            head_api = git(repo, "rev-parse", "HEAD")
            drift = sp.analyze_pr_drift(
                repo, base_api, {"headRefOid": base_api, "baseRefOid": base_api, "commits": [], "files": []},
                head_api, [{"hash": head_api, "subject": "chore: trim comment"}], ["api.py"],
                "## 变更内容 / Changes\n\nKeep `ReviewAPI` and `ReviewAPIError`.\n", "chore: trim", merge_base=base_api, remote_base_sha=base_api,
            )
            self.assertEqual(drift["stale_reference_candidates"], [])

            # verify_pr with ignore_media_section allows media updates but still catches non-media tampering.
            base_plan = {
                "repository": "acme/project", "base": "main", "head_branch": "feat/demo", "head_repository": "acme/project",
                "head_sha": head_sha, "title": "feat(cli): lean pr", "draft": False, "is_cross_repository": False,
                "issue_policy": "neutral",
                "body": "## 背景 / Context\n\nCtx\n\n## 变更内容 / Changes\n\nChg\n\n## 截图 / Screenshots\n\nN/A\n",
            }
            pr_ok = {
                "number": 7, "url": "https://github.com/acme/project/pull/7", "state": "OPEN", "baseRefName": "main",
                "headRefName": "feat/demo", "headRefOid": head_sha, "title": "feat(cli): lean pr", "isDraft": False,
                "isCrossRepository": False, "closingIssuesReferences": [],
                "headRepository": {"name": "project"}, "headRepositoryOwner": {"login": "acme"},
                "body": "## 背景 / Context\n\nCtx\n\n## 变更内容 / Changes\n\nChg\n\n## 截图 / Screenshots\n\n![Img](https://example.com/1.png)\n",
            }
            sp.verify_pr(pr_ok, base_plan, ignore_media_section=True)
            pr_tampered = {**pr_ok, "body": pr_ok["body"].replace("Chg", "Tampered")}
            with self.assertRaisesRegex(sp.SubmitPRError, "non-media body sections"):
                sp.verify_pr(pr_tampered, base_plan, ignore_media_section=True)


if __name__ == "__main__":
    unittest.main()

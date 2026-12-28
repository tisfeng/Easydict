"""Tests for zero-dependency Markdown renderer, notes validation, PR policy, and plumbing sync-notes."""
from __future__ import annotations
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from helpers import appcast_document, appcast_item_xml, commit_remote_branch, create_template_repo, run_cmd  # noqa: E402
from release_pkg import notes  # noqa: E402

class ReleaseNotesAndSyncTests(unittest.TestCase):
    def test_structured_notes_and_historical_rendering(self):
        directory = Path(__file__).resolve().parents[4] / "docs/changelog"
        text = (directory / "2.31.0.md").read_text()
        def validate(body):
            return notes.validate_layout(body, "2.31.0", "tisfeng/Easydict")
        self.assertEqual(validate(text), ["2.30.0", "2.29.0", "2.28.0"])
        for invalid in (text.replace("## ✨ 主要更新", "## 👋 新贡献者"),
                        text.replace("## 🛠 其他改进与修复", ""),
                        text.replace("2.29.0", "2.30.0"),
                        text.replace("/releases/tag/2.29.0", "/releases/tag/2.31.0"),
                        text.replace("**Full Changelog**", "**Changes**")):
            with self.assertRaises(notes.ReleaseNotesError):
                validate(invalid)
        old = (directory / "2.30.0.md").read_text()
        self.assertEqual(len(notes.render_appcast_descriptions(old, "https://example.org")), 3)

    def test_release_highlight_without_bullet(self):
        text = "Fix DeepL by @author in [#1468](https://github.com/tisfeng/Easydict/pull/1468)"
        parsed = notes.parse_release_notes_entries(text, "tisfeng/Easydict")
        self.assertEqual([row["pr_number"] for row in parsed["entries"]], [1468])

    def test_strict_bilingual_headings(self) -> None:
        def validate(en: str, zh: str, shared: str = "Screenshot") -> None:
            notes.parse_notes_sections(
                f"{notes.EN_START_MARKER}\n{en}\n{notes.EN_END_MARKER}\n"
                f"{notes.ZH_START_MARKER}\n{zh}\n{notes.ZH_END_MARKER}\n"
                f"{notes.SHARED_START_MARKER}\n{shared}\n{notes.SHARED_END_MARKER}",
                require_bilingual=True,
            )

        for icon, kind, label in (
            ("✨", "feat", "新功能"), ("🐞", "fix", "修复"), ("🔒", "security", "安全"),
            ("🚀", "perf", "性能"), ("🔧", "chore", "维护"),
        ):
            validate(f"# {icon} {kind}: change\n## Details", f"# {icon} {label}：更新")

        en, zh = "# ✨ feat: add translation", "# ✨ 新功能：新增翻译"
        validate(en, zh, "```sh\n# example\n```")
        for args in (
            ("No heading", zh), (en, "无标题"), ("# ✨ Antigravity translation", zh),
            ("# 🐞 feat: change", zh), ("# ✨ feat：change", zh), ("# ✨ feat: ", zh),
            ("# ✨ feat: ###", zh), (en, "# ✨ 新功能："),
            (en, "# ✨ 新功能: 更新"), (en, "# 🐞 修复：更新"), (en, "# ✨ 新功能： 更新"),
            (en + "\n# Another", zh), (en, zh + "\n# 重复"), (en, zh, "# Shared"),
        ):
            with self.subTest(args=args), self.assertRaisesRegex(notes.ReleaseNotesError, "heading"):
                validate(*args)

    def test_appcast_release_link_next_to_compare(self) -> None:
        url = "https://github.com/example/project/releases/tag/2.29.0"
        compare = "[changes](https://github.com/example/project/compare/2.28.1...2.29.0)"
        text = (f"{notes.EN_START_MARKER}\n**Full Changelog**: {compare}\n{notes.EN_END_MARKER}\n"
                f"{notes.ZH_START_MARKER}\n**完整更新日志**：{compare}\n{notes.ZH_END_MARKER}")
        for _, body in notes.render_appcast_descriptions(text, url):
            self.assertIn(f'changes</a> · <a href="{url}">', body)
        for _, body in notes.render_appcast_descriptions(text.replace(compare, f"[release]({url})"), url):
            self.assertEqual(body.count(url), 1)

    def test_shared_screenshot_contract(self) -> None:
        img = '<img alt="Translation result" src="https://example.com/result.png" />'
        def render(shared, local=""):
            return notes.render_appcast_descriptions(
                f"{notes.EN_START_MARKER}\n# ✨ feat: translation\n{local}\n{notes.EN_END_MARKER}\n"
                f"{notes.ZH_START_MARKER}\n# ✨ 新功能：翻译\n{notes.ZH_END_MARKER}\n"
                f"{notes.SHARED_START_MARKER}\n{shared}\n{notes.SHARED_END_MARKER}",
                "https://github.com/tisfeng/Easydict/releases/tag/2.29.0", require_bilingual=True)
        for _, html in render(img):
            self.assertEqual(html.count(img), 1)
        second = img.replace("result.png", "other.png")
        for _, html in render(img + "\n" + second):
            self.assertEqual(html.count("<img"), 2)
        render("`![example](url)`")
        for bad in (img.replace("<img", "<IMG"), "![t][shot]\n\n[shot]: https://example.com/result.png",
                    img.replace("https:", "http:"), img.replace("Translation result", ""),
                    img + img, img + second + img.replace("result.png", "third.png"), "![image](https://example.com/a)"):
            with self.subTest(bad=bad), self.assertRaises(notes.ReleaseNotesError):
                render(bad)
        with self.assertRaises(notes.ReleaseNotesError):
            render("caption", img)

    def test_stdlib_markdown_renderer_and_validation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "2.28.0.md"
            p.write_text(
                "# ✨ feat: math OCR\n\n## What's Changed\n\n"
                "* Add `Explain` by @tisfeng in [#1407](https://github.com/tisfeng/Easydict/pull/1407)\n"
                "* See https://example.com/a_(b). and `https://raw.example.com/skip`\n\n"
                "**Full Changelog**: https://github.com/tisfeng/Easydict/compare/2.27.0...2.28.0\n",
                encoding="utf-8",
            )
            html = notes.render_markdown(notes.read_notes(p, "2.28.0"))
            self.assertIn("<h1>✨ feat: math OCR</h1>", html)
            self.assertIn("<code>Explain</code>", html)
            self.assertIn('<a href="https://github.com/tisfeng/Easydict/pull/1407">#1407</a>', html)
            self.assertIn('<a href="https://example.com/a_(b)">https://example.com/a_(b)</a>.', html)
            self.assertIn("<code>https://raw.example.com/skip</code>", html)
            self.assertNotIn('<a href="https://raw.example.com/skip">', html)
            # Bilingual notes with trailing shared screenshot block render 3 locale descriptions
            pb = Path(td) / "2.28.1.md"
            pb.write_text(
                "<!-- release-notes:en:start -->\n# ✨ feat: OCR\n\n* Fix OCR by @tisfeng in [#1](https://github.com/tisfeng/Easydict/pull/1)\n<!-- release-notes:en:end -->\n\n---\n\n"
                "<!-- release-notes:zh:start -->\n# ✨ 新功能：OCR\n\n* 修复 OCR，由 @tisfeng 贡献于 [#1](https://github.com/tisfeng/Easydict/pull/1)\n<!-- release-notes:zh:end -->\n\n"
                "<!-- release-notes:shared:start -->\n<img width=\"400\" alt=\"OCR\" src=\"https://github.com/user-attachments/assets/abc\" />\n<!-- release-notes:shared:end -->\n",
                encoding="utf-8",
            )
            url = "https://github.com/example/project/releases/tag/2.28.1"
            descs = notes.render_appcast_descriptions(notes.read_notes(pb, "2.28.1"), url, require_bilingual=True)
            for lang, body in descs:
                label = "View release on GitHub" if lang == "en" else "在 GitHub 查看此版本"
                self.assertIn(f'<p><a href="{url}">{label} ↗</a></p>\n<p><img', body)
            args = ["--file", str(pb), "--version", "2.28.1"]
            with patch.dict("os.environ", RELEASE_REPOSITORY="example/project"):
                with redirect_stdout(StringIO()) as preview:
                    self.assertEqual(notes.notes_cli(["render", *args, "--lang", "zh"]), 0)
                with redirect_stdout(StringIO()) as metadata:
                    self.assertEqual(notes.notes_cli(["validate", *args]), 0)
            self.assertEqual(preview.getvalue().strip(), descs[1][1])
            self.assertEqual(json.loads(metadata.getvalue())["html_sha256"], notes.descriptions_sha256(descs))
            self.assertEqual([l for l, _ in descs], ["en", "zh-Hans", "zh-Hant"])
            self.assertEqual(descs[1][1], descs[2][1])
            self.assertIn('<img width="400" alt="OCR" src="https://github.com/user-attachments/assets/abc" />', descs[0][1])
            self.assertEqual(notes.parse_release_notes_entries(pb.read_text(encoding="utf-8"), "tisfeng/Easydict")["all_pr_numbers"], [1])
            for bad in ("---\ntitle: x\n---\nhi\n", "\ufeffhi\n", "a\r\nb\n"):
                p.write_bytes(bad.encode("utf-8"))
                with self.assertRaises(notes.ReleaseNotesError):
                    notes.read_notes(p, "2.28.0")
    def test_pr_policy_bot_filtering_and_sync_notes_plumbing(self) -> None:
        self.assertEqual(notes.classify_release_pr({"author": {"login": "dependabot[bot]", "is_bot": True}, "title": "deps"})["decision"], "ignored")
        self.assertEqual(notes.classify_release_pr({"author": {"login": "tisfeng", "is_bot": False}, "title": "chore: clean"})["decision"], "included")
        with tempfile.TemporaryDirectory() as td:
            repo, remote, _ = create_template_repo(Path(td))
            app_xml = appcast_document(appcast_item_xml("7.8.8", "40", "", "10", "prev"))
            notes_body = "# ✨ feat: improve\n\n* Improve OCR by @tisfeng in [#10](https://github.com/tisfeng/Easydict/pull/10)\n"
            for br in ("main", "dev"):
                commit_remote_branch(remote, br, {"appcast.xml": app_xml, "docs/changelog/7.8.8.md": notes_body}, "seed 7.8.8")
            run_cmd(["git", "fetch", "origin"], cwd=repo)
            run_cmd(["git", "merge", "--ff-only", "origin/dev"], cwd=repo)
            run_cmd(["git", "branch", "-f", "main", "origin/main"], cwd=repo)
            (repo / "docs/changelog/7.8.8.md").write_text("# ✨ feat: improve!\n\n* Updated notes by @tisfeng in [#10](https://github.com/tisfeng/Easydict/pull/10)\n", encoding="utf-8")
            rel_payload = {"databaseId": 77, "tagName": "7.8.8", "isDraft": False, "isPrerelease": False, "body": notes_body, "url": "https://github.com/tisfeng/Easydict/releases/tag/7.8.8"}
            with patch.object(notes, "_gh_json", return_value=rel_payload):
                prev = notes.sync_notes("7.8.8", notes_file=repo / "docs/changelog/7.8.8.md", execute=False, source_root=repo)
                self.assertTrue(prev["release_body_changed"])
                self.assertTrue(prev["branches"]["main"]["changed"])
            # Fail-closed if local dev is ahead of origin/dev on --execute
            (repo / "local.txt").write_text("unpushed\n", encoding="utf-8")
            run_cmd(["git", "add", "local.txt"], cwd=repo)
            run_cmd(["git", "commit", "-m", "unpushed"], cwd=repo)
            with patch.object(notes, "_gh_json", return_value=rel_payload), patch.object(notes, "validate_remote_url_matches_repository"):
                with self.assertRaises(notes.NotesSyncError):
                    notes.sync_notes("7.8.8", notes_file=repo / "docs/changelog/7.8.8.md", execute=True, source_root=repo)
            # Reset local dev to origin/dev, pass clean updated notes file, and execute plumbing sync
            run_cmd(["git", "reset", "--hard", "origin/dev"], cwd=repo)
            ext_notes = Path(td) / "7.8.8.md"
            ext_notes.write_text("# ✨ feat: improve!\n\n* Updated notes by @tisfeng in [#10](https://github.com/tisfeng/Easydict/pull/10)\n", encoding="utf-8")
            real_run = notes.subprocess.run
            gh_calls = []
            def selective_run(cmd, **kw):
                if cmd[:3] == ["gh", "api", "--method"]:
                    gh_calls.append(cmd)
                    rel_payload["body"] = cmd[-1].removeprefix("body=")
                    return notes.subprocess.CompletedProcess(cmd, 0, "{}", "")
                return real_run(cmd, **kw)
            with patch.object(notes, "_gh_json", return_value=rel_payload), patch.object(notes, "validate_remote_url_matches_repository"), patch.object(notes.subprocess, "run", side_effect=selective_run):
                linked = Path(td) / "linked-wt"
                real_run(["git", "-C", str(repo), "worktree", "add", "--detach", str(linked), "origin/dev"], check=True, capture_output=True)
                with patch.object(notes, "_checked_out_worktrees", side_effect=InterruptedError):
                    with self.assertRaises(InterruptedError):
                        notes.sync_notes("7.8.8", notes_file=ext_notes, execute=True, source_root=linked)
                with patch.object(notes, "_gh_json", side_effect=[rel_payload, dict(rel_payload, body="manual edit")]):
                    with self.assertRaisesRegex(notes.NotesSyncError, "Release changed"):
                        notes.sync_notes("7.8.8", notes_file=ext_notes, execute=True, source_root=linked)
                self.assertFalse(gh_calls)
                with patch.object(notes, "_gh_json", return_value=dict(rel_payload, body="manual edit")):
                    with self.assertRaisesRegex(notes.NotesSyncError, "drifted"):
                        notes.sync_notes("7.8.8", notes_file=ext_notes, execute=True, source_root=linked)
                res = notes.sync_notes("7.8.8", notes_file=ext_notes, execute=True, source_root=linked)
            self.assertFalse(res["branches"]["main"]["changed"])  # Git already succeeded before interruption
            for br in ("main", "dev"):
                self.assertEqual(run_cmd(["git", "rev-parse", br], cwd=repo).stdout.strip(), res["branches"][br]["remote_oid"])
            self.assertEqual(len(gh_calls), 1)
            main_xml = run_cmd(["git", "--git-dir", str(remote), "cat-file", "-p", "refs/heads/main:appcast.xml"]).stdout
            self.assertIn("Updated notes", main_xml)
            self.assertEqual(notes.sync_notes_cli(["7.8.8", "--repo", "bad"]), 1)
if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Tests for canonical release notes rendering, worktree checks, content capture, PR policy, and sync-notes."""

from __future__ import annotations

import base64
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
ROOT = TESTS_DIR.parents[3]
APPCAST = ROOT / "appcast.xml"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import helpers  # noqa: E402
from release_pkg import notes_sync  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, atomic_write_json  # noqa: E402


class ReleaseNotesAndSyncTests(unittest.TestCase):
    def test_notes_validation_rendering_and_requirements(self) -> None:
        self.assertEqual((SCRIPTS_DIR / "requirements.txt").read_text(encoding="utf-8").strip(), f"Markdown=={notes_sync.EXPECTED_MARKDOWN_VERSION}")
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            notes = tmp / "2.22.0.md"
            notes.write_text("## What's Changed\n\n* Fix Unicode: 简体中文 🎉\n", encoding="utf-8")
            with_nl = notes_sync.read_notes(notes, "2.22.0")
            digest = notes_sync.notes_sha256(with_nl)
            notes.write_text(with_nl.rstrip("\n"), encoding="utf-8")
            self.assertEqual(notes_sync.notes_sha256(notes_sync.read_notes(notes, "2.22.0")), digest)
            for bad_name, content, pat in (("notes.md", b"notes\n", "filename must be"), ("2.22.0.md", b"notes\r\n", "LF"), ("2.22.0.md", b"---\ntitle: x\n---\n", "front matter")):
                p = tmp / bad_name
                p.write_bytes(content)
                with self.assertRaisesRegex(notes_sync.ReleaseNotesError, pat):
                    notes_sync.read_notes(p, "2.22.0")
            notes.write_text("## What's Changed\n\n* Item\n", encoding="utf-8")
            state = tmp / "release-notes.json"
            atomic_write_json(state, notes_sync.notes_metadata(notes, "2.22.0"))
            notes_sync.validate_state(notes, "2.22.0", state)
            notes.write_text("## Edited\n", encoding="utf-8")
            with self.assertRaisesRegex(notes_sync.ReleaseNotesError, "changed after snapshot"):
                notes_sync.validate_state(notes, "2.22.0", state)
            self.assertEqual(notes_sync.verify_release(notes, "2.22.0", {"tagName": "2.22.0", "body": "## Edited".replace("\n", "\r\n")}), notes_sync.notes_sha256("## Edited"))
            with self.assertRaisesRegex(notes_sync.ReleaseNotesError, "differs from canonical"):
                notes_sync.verify_release(notes, "2.22.0", {"tagName": "2.22.0", "body": "## Wrong"})
            md = (
                "![Image](https://example.com/image.png)\n\nBare https://example.com/page.\n\n```text\nhttps://example.com/code\n```\n\n"
                "[https://example.com](https://example.org)\n\n* Fix by @a in [#1285](https://github.com/tisfeng/Easydict/pull/1285)\n\n"
                "**Full Changelog**: [2.22.0...2.23.0](https://github.com/tisfeng/Easydict/compare/2.22.0...2.23.0)\n\nRead https://en.wikipedia.org/wiki/Sparkle_(software)\n\n"
                '<a href="https://example.com">https://example.org</a>\n<code>https://example.com/c</code>\n<pre>https://example.com/p</pre>\n'
            )
            html = notes_sync.render_markdown(md)
            for yes in ('src="https://example.com/image.png"', '<a href="https://example.com/page">https://example.com/page</a>.', '<a href="https://example.org">https://example.com</a>', '<a href="https://github.com/tisfeng/Easydict/pull/1285">#1285</a>', '<a href="https://github.com/tisfeng/Easydict/compare/2.22.0...2.23.0">2.22.0...2.23.0</a>', '<a href="https://en.wikipedia.org/wiki/Sparkle_(software)">https://en.wikipedia.org/wiki/Sparkle_(software)</a>'):
                self.assertIn(yes, html)
            for nope in ('https://example.com/code"', 'https://example.com/c"', 'https://example.com/p"'):
                self.assertNotIn(nope, html)

    def test_bilingual_notes_parsing_rendering_and_validation(self) -> None:
        bilingual_md = (
            "<!-- release-notes:en:start -->\n"
            "# ✨ feat: bilingual test\n\n"
            "## What's Changed\n\n"
            "* Add feature by @alice in [#1285](https://github.com/tisfeng/Easydict/pull/1285)\n"
            "<!-- release-notes:en:end -->\n\n"
            "---\n\n"
            "<!-- release-notes:zh:start -->\n"
            "# ✨ 新功能：双语测试\n\n"
            "## 更新内容\n\n"
            "* 新增功能，由 @alice 贡献于 [#1285](https://github.com/tisfeng/Easydict/pull/1285)\n"
            "<!-- release-notes:zh:end -->\n"
        )
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            notes = tmp / "2.29.0.md"
            notes.write_text(bilingual_md, encoding="utf-8")
            parsed = notes_sync.parse_notes_sections(bilingual_md, require_bilingual=True)
            self.assertEqual(parsed["mode"], "bilingual")
            descs = notes_sync.render_appcast_descriptions(bilingual_md, require_bilingual=True)
            self.assertEqual([lang for lang, _ in descs], ["en", "zh-Hans", "zh-Hant"])
            self.assertIn("What's Changed", descs[0][1])
            self.assertIn("更新内容", descs[1][1])
            self.assertEqual(descs[1][1], descs[2][1])

            meta = notes_sync.notes_metadata(notes, "2.29.0", require_bilingual=True)
            self.assertEqual(meta["mode"], "bilingual")
            self.assertEqual(set(meta["localized_html_sha256"]), {"en", "zh-Hans", "zh-Hant"})
            state = tmp / "release-notes.json"
            atomic_write_json(state, meta)
            notes_sync.validate_state(notes, "2.29.0", state)
            notes.write_text(bilingual_md.replace("新增功能", "调整功能"), encoding="utf-8")
            with self.assertRaisesRegex(notes_sync.ReleaseNotesError, "changed after snapshot"):
                notes_sync.validate_state(notes, "2.29.0", state)

            # Reject legacy when require_bilingual=True, and reject malformed bilingual markers/stray prose
            legacy = "## What's Changed\n\n* Legacy item\n"
            with self.assertRaisesRegex(notes_sync.ReleaseNotesError, "must include bilingual"):
                notes_sync.parse_notes_sections(legacy, require_bilingual=True)
            bad_cases = (
                ("<!-- release-notes:en:start -->\n# EN\n<!-- release-notes:en:end -->\n", "order"),
                ("<!-- release-notes:zh:start -->\n# ZH\n<!-- release-notes:zh:end -->\n<!-- release-notes:en:start -->\n# EN\n<!-- release-notes:en:end -->\n", "order"),
                ("<!-- release-notes:en:start -->\n# EN\n", "order"),
                ("<!-- release-notes:en:start -->\n# EN\n<!-- release-notes:en:end -->\nstray text\n<!-- release-notes:zh:start -->\n# ZH\n<!-- release-notes:zh:end -->\n", "outside"),
                ("<!-- release-notes:en:start -->\n   \n<!-- release-notes:en:end -->\n<!-- release-notes:zh:start -->\n# ZH\n<!-- release-notes:zh:end -->\n", "empty"),
                ("<!-- release-notes:ja:start -->\n# JA\n<!-- release-notes:ja:end -->\n", "invalid release-notes marker"),
            )
            for bad_md, pat in bad_cases:
                with self.assertRaisesRegex(notes_sync.ReleaseNotesError, pat):
                    notes_sync.parse_notes_sections(bad_md)

            # CLI smoke for validate --require-bilingual and render --lang zh
            notes.write_text(bilingual_md, encoding="utf-8")
            res_val = subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "release_notes.py"), "validate", "--file", str(notes), "--version", "2.29.0", "--require-bilingual"],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(res_val.returncode, 0, res_val.stderr)
            res_zh = subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "release_notes.py"), "render", "--file", str(notes), "--version", "2.29.0", "--lang", "zh"],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(res_zh.returncode, 0, res_zh.stderr)
            self.assertIn("更新内容", res_zh.stdout)

            # Optional trailing shared block is appended to both EN and ZH Sparkle HTML and preserves parity checks
            bilingual_shared_md = (
                bilingual_md
                + "\n<!-- release-notes:shared:start -->\n"
                + '<img width="406" height="573" alt="image" src="https://github.com/user-attachments/assets/example" />\n'
                + "<!-- release-notes:shared:end -->\n"
            )
            shared_parsed = notes_sync.parse_notes_sections(bilingual_shared_md, require_bilingual=True)
            self.assertIn("https://github.com/user-attachments/assets/example", shared_parsed["shared"])
            shared_descs = notes_sync.render_appcast_descriptions(bilingual_shared_md, require_bilingual=True)
            self.assertEqual([lang for lang, _ in shared_descs], ["en", "zh-Hans", "zh-Hant"])
            for _, html_part in shared_descs:
                self.assertIn('<img width="406" height="573" alt="image" src="https://github.com/user-attachments/assets/example"', html_part)
            shared_entries = notes_sync.parse_release_notes_entries(bilingual_shared_md, "tisfeng/Easydict")
            self.assertEqual([e["pr_number"] for e in shared_entries["entries"]], [1285])

            for bad_shared, pat in (
                (bilingual_md + "\n<!-- release-notes:shared:start -->\n   \n<!-- release-notes:shared:end -->\n", "shared section must not be empty"),
                (bilingual_md + "\n<!-- release-notes:shared:start -->\n<img src=\"x\" />\n", "order"),
                (
                    "<!-- release-notes:en:start -->\n# EN\n<!-- release-notes:en:end -->\n"
                    "<!-- release-notes:shared:start -->\n<img>\n<!-- release-notes:shared:end -->\n"
                    "<!-- release-notes:zh:start -->\n# ZH\n<!-- release-notes:zh:end -->\n",
                    "order",
                ),
            ):
                with self.assertRaisesRegex(notes_sync.ReleaseNotesError, pat):
                    notes_sync.parse_notes_sections(bad_shared)

    def test_worktree_notes_snapshot_and_drift_detection(self) -> None:
        version, orig = "7.8.9", "## What's Changed\n\n* Test release\n"
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d) / "repo"
            wt = repo / f".tmp/release/{version}/worktree"
            notes = wt / f"changelog/{version}.md"
            notes.parent.mkdir(parents=True)
            helpers.run_cmd(["git", "init", "-b", "release", str(wt)])
            helpers.configure_git_repo(wt)
            notes.write_text(orig, encoding="utf-8")
            ctx = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": version, "CHANNEL": "beta"})
            with self.assertRaisesRegex(ReleaseError, "release notes are not tracked"):
                ctx.verify_notes_worktree()
            helpers.run_cmd(["git", "add", str(notes.relative_to(wt))], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", "notes"], cwd=wt)
            atomic_write_json(ctx.notes_metadata_path, notes_sync.notes_metadata(notes, version))
            ctx.verify_notes_snapshot()
            notes.write_text("## Staged\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", str(notes)], cwd=wt)
            notes.write_text(orig, encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "staged release notes differ"):
                ctx.verify_notes_worktree()
            helpers.run_cmd(["git", "reset", "HEAD", "--", str(notes)], cwd=wt)
            notes.write_text("## Unstaged\n", encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "unstaged release notes differ"):
                ctx.verify_notes_snapshot()

    def test_content_capture_pr_policy_and_direct_commit_ancestry(self) -> None:
        fixture = json.loads((TESTS_DIR / "fixtures/release.json").read_text(encoding="utf-8"))
        self.assertEqual([e["pr_number"] for e in notes_sync.capture_payload("tisfeng/Easydict", "2.22.0", fixture)["entries"]], [1203, 1212])
        notes_sync.validate_release_title("2.22.0", "2.22.0")
        for bad in ("2.22.0 ✨ feat: x", "2.21.0", ""):
            with self.assertRaisesRegex(notes_sync.ReleaseContentError, "release title must equal version '2.22.0'"):
                notes_sync.validate_release_title("2.22.0", bad)
        notes_sync.validate_draft({"tagName": "2.22.0", "isDraft": True, "body": "a\r\nb"}, "2.22.0", "a\nb\n")
        with self.assertRaisesRegex(notes_sync.ReleaseContentError, "expected Draft"):
            notes_sync.validate_draft({"tagName": "2.22.0", "isDraft": False, "body": "x"}, "2.22.0", "x")
        self.assertEqual(notes_sync.parse_change_entries("## Changes\n* fix by @a in [#1285](https://github.com/tisfeng/Easydict/pull/1285)\n")[0]["pr_number"], 1285)
        with self.assertRaisesRegex(notes_sync.ReleaseContentError, "does not match URL"):
            notes_sync.parse_change_entries("## Changes\n* fix by @a in [#1284](https://github.com/tisfeng/Easydict/pull/1285)\n")
        self.assertEqual(notes_sync.classify_release_pr({"title": "chore(star-history)", "author": {"login": "app/github-actions", "is_bot": True}})["decision"], "ignored")
        self.assertEqual(notes_sync.classify_release_pr({"title": "fix", "author": {"login": "tisfeng", "is_bot": False}})["decision"], "included")
        with self.assertRaisesRegex(notes_sync.ReleaseContentError, "expected target repository"):
            notes_sync.parse_release_notes_entries("## What's Changed\n* fix by @a in https://github.com/evil/other/pull/9\n", "tisfeng/Easydict")
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d)
            helpers.run_cmd(["git", "init", "-b", "main", str(repo)])
            helpers.configure_git_repo(repo)
            for fname, msg in (("a.txt", "init"), ("b.txt", "in")):
                (repo / fname).write_text("1\n", encoding="utf-8")
                helpers.run_cmd(["git", "add", "."], cwd=repo)
                helpers.run_cmd(["git", "commit", "-m", msg], cwd=repo)
                if fname == "a.txt":
                    base_sha = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            inc_sha = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            helpers.run_cmd(["git", "tag", "2.50.0"], cwd=repo)
            helpers.run_cmd(["git", "checkout", "-b", "side", base_sha], cwd=repo)
            (repo / "s.txt").write_text("s\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "."], cwd=repo)
            helpers.run_cmd(["git", "commit", "-m", "side"], cwd=repo)
            side_sha = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            rel = {"databaseId": 1001, "tagName": "2.50.0", "name": "2.50.0", "body": f"## What's Changed\n\n* feat: direct by @tisfeng in https://github.com/tisfeng/Easydict/commit/{inc_sha}\n", "isDraft": True, "isPrerelease": True, "url": "u"}
            self.assertEqual(notes_sync.capture_payload("tisfeng/Easydict", "2.50.0", rel, version_commit=inc_sha, git_dir=repo, release_ref="refs/tags/2.50.0")["direct_commits"][0]["commit_sha"], inc_sha)
            with self.assertRaisesRegex(notes_sync.ReleaseContentError, "not an ancestor"):
                notes_sync.capture_payload("tisfeng/Easydict", "2.50.0", dict(rel, body=f"## What's Changed\n\n* bad by @t in https://github.com/tisfeng/Easydict/commit/{side_sha}\n"), version_commit=inc_sha, git_dir=repo, release_ref="refs/tags/2.50.0")
            notes_md = repo / "2.23.0.md"
            notes_md.write_text("## What's Changed\n* Fix by @a in https://github.com/tisfeng/Easydict/pull/1201\n\n## New Contributors\n* @bot made in https://github.com/tisfeng/Easydict/pull/1280\n", encoding="utf-8")
            ns = type("Args", (), {"repo": "tisfeng/Easydict", "version": "2.23.0", "notes": notes_md})()
            with mock.patch.object(notes_sync, "fetch_pr_policy", side_effect=lambda _r, n: {"decision": "ignored", "reason": "bot"} if n == 1280 else {"decision": "included", "reason": "ok"}), self.assertRaisesRegex(notes_sync.ReleaseContentError, "#1280"):
                notes_sync.validate_pr_policy_command(ns)
            unmerged = subprocess.CompletedProcess(["gh"], 0, json.dumps({"number": 99, "title": "x", "state": "OPEN", "mergedAt": None, "url": "https://github.com/tisfeng/Easydict/pull/99"}), "")
            with mock.patch.object(notes_sync.subprocess, "run", return_value=unmerged), self.assertRaisesRegex(notes_sync.ReleaseContentError, "is not merged"):
                notes_sync.fetch_pr_policy("tisfeng/Easydict", 99)

            # Bilingual PR/commit extraction and EN/ZH reference parity checks
            bilingual_entries_body = (
                "<!-- release-notes:en:start -->\n"
                "## What's Changed\n\n"
                "* Fix A by @alice in [#1201](https://github.com/tisfeng/Easydict/pull/1201)\n"
                f"* Direct B by @tisfeng in [`{inc_sha[:7]}`](https://github.com/tisfeng/Easydict/commit/{inc_sha})\n"
                "<!-- release-notes:en:end -->\n\n---\n\n"
                "<!-- release-notes:zh:start -->\n"
                "## 更新内容\n\n"
                "* 修复 A，由 @alice 贡献于 [#1201](https://github.com/tisfeng/Easydict/pull/1201)\n"
                f"* 直接提交 B，由 @tisfeng 贡献于 [`{inc_sha[:7]}`](https://github.com/tisfeng/Easydict/commit/{inc_sha})\n"
                "<!-- release-notes:zh:end -->\n"
            )
            parsed_bi = notes_sync.parse_release_notes_entries(bilingual_entries_body, "tisfeng/Easydict")
            self.assertEqual([e["pr_number"] for e in parsed_bi["entries"]], [1201])
            self.assertEqual(parsed_bi["all_pr_numbers"], [1201])
            self.assertEqual(parsed_bi["all_commit_shas"], [inc_sha])

            mismatch_pr_body = bilingual_entries_body.replace(
                "由 @alice 贡献于 [#1201](https://github.com/tisfeng/Easydict/pull/1201)",
                "由 @alice 贡献于 [#1202](https://github.com/tisfeng/Easydict/pull/1202)",
            )
            with self.assertRaisesRegex(notes_sync.ReleaseContentError, "bilingual PR references do not match"):
                notes_sync.parse_release_notes_entries(mismatch_pr_body, "tisfeng/Easydict")

            mismatch_commit_body = bilingual_entries_body.replace(
                f"[`{inc_sha[:7]}`](https://github.com/tisfeng/Easydict/commit/{inc_sha})\n<!-- release-notes:zh:end -->",
                f"[`{side_sha[:7]}`](https://github.com/tisfeng/Easydict/commit/{side_sha})\n<!-- release-notes:zh:end -->",
            )
            with self.assertRaisesRegex(notes_sync.ReleaseContentError, "bilingual commit references do not match"):
                notes_sync.parse_release_notes_entries(mismatch_commit_body, "tisfeng/Easydict")

            bilingual_bot_md = repo / "2.24.0.md"
            bilingual_bot_md.write_text(bilingual_entries_body, encoding="utf-8")
            ns_bi = type("Args", (), {"repo": "tisfeng/Easydict", "version": "2.24.0", "notes": bilingual_bot_md})()
            with mock.patch.object(notes_sync, "fetch_pr_policy", return_value={"decision": "ignored", "reason": "bot"}), self.assertRaisesRegex(notes_sync.ReleaseContentError, "#1201"):
                notes_sync.validate_pr_policy_command(ns_bi)

    def test_sync_notes_preview_journal_recovery_and_drift_aborts(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d) / "repo"
            helpers.run_cmd(["git", "init", "-b", "dev", str(repo)])
            helpers.configure_git_repo(repo)
            (repo / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            appcast_bytes = helpers.appcast_document(helpers.appcast_item_xml("2.23.0", "66", "beta", "10", "sig"), helpers.appcast_item_xml("2.22.0", "65", "", "10", "old")).encode("utf-8")
            (repo / "appcast.xml").write_bytes(appcast_bytes)
            notes_p = repo / "changelog/2.23.0.md"
            notes_p.parent.mkdir()
            notes_p.write_text("## What's Changed\n\n- Updated note\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", "."], cwd=repo)
            helpers.run_cmd(["git", "commit", "-m", "2.23.0"], cwd=repo)
            helpers.run_cmd(["git", "branch", "main"], cwd=repo)
            head_sha = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            for br in ("main", "dev"):
                helpers.run_cmd(["git", "update-ref", f"refs/remotes/origin/{br}", head_sha], cwd=repo)
            helpers.run_cmd(["git", "remote", "add", "origin", "https://github.com/tisfeng/Easydict.git"], cwd=repo)
            helpers.run_cmd(["git", "remote", "set-url", "--add", "--push", "origin", "https://github.com/evil/fork.git"], cwd=repo)
            with self.assertRaisesRegex(notes_sync.NotesSyncError, "push remote"):
                notes_sync.validate_origin_repository(repo, "tisfeng/Easydict")
            rendered = notes_sync.render_markdown(notes_p.read_text(encoding="utf-8"))
            cand, build = notes_sync.build_appcast_candidate(appcast_bytes, "2.23.0", rendered)
            self.assertEqual(build, "66")
            self.assertIn(rendered, ET.fromstring(cand).findtext("./channel/item[1]/description") or "")
            state_p = repo / ".tmp/release/2.23.0/state/notes-sync.json"
            self.assertTrue(notes_sync.create_preview_file_exclusive(state_p, {"status": "preview"}))
            self.assertFalse(notes_sync.create_preview_file_exclusive(state_p, {"status": "overwrite"}))
            state_p.unlink()
            snap = {"branch": "main", "head": head_sha, "appcast_sha": notes_sync.git_blob_sha1(appcast_bytes), "appcast_content": appcast_bytes, "appcast_content_sha256": hashlib.sha256(appcast_bytes).hexdigest()}
            rel = {"id": 123, "tag_name": "2.23.0", "draft": False, "prerelease": True, "body": "old", "html_url": "u"}
            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                ns_prev = type("A", (), {"version": "2.23.0", "repo": "tisfeng/Easydict", "notes_file": notes_p, "state": state_p, "execute": False})()
                with mock.patch.object(notes_sync, "fetch_release", return_value=(rel, "beta")), mock.patch.object(notes_sync, "fetch_branch_snapshot", side_effect=lambda _r, b: dict(snap, branch=b)), mock.patch.object(notes_sync, "update_release_body") as upd, mock.patch("sys.stdout", new=io.StringIO()):
                    notes_sync.sync_notes(ns_prev)
                self.assertFalse(upd.called)
                self.assertTrue(json.loads(state_p.read_text(encoding="utf-8"))["preview"]["release_update_required"])
                state_p.unlink()
                patch_cmds: list[list[str]] = []
                main_q = 0

                def fake_run(cmd: list[str], input_text: str | None = None) -> subprocess.CompletedProcess[str]:
                    nonlocal main_q
                    if cmd[:2] == ["gh", "api"]:
                        if "PATCH" in cmd:
                            patch_cmds.append(cmd)
                        ep = cmd[-1]
                        if ep.endswith("/releases/tags/2.23.0"):
                            return subprocess.CompletedProcess(cmd, 0, json.dumps(rel), "")
                        if ep.endswith("/git/ref/heads/main"):
                            main_q += 1
                            return subprocess.CompletedProcess(cmd, 0, json.dumps({"object": {"sha": head_sha if main_q == 1 else "f" * 40}}), "")
                        if ep.endswith("/git/ref/heads/dev"):
                            return subprocess.CompletedProcess(cmd, 0, json.dumps({"object": {"sha": head_sha}}), "")
                        if "contents/appcast.xml" in ep:
                            return subprocess.CompletedProcess(cmd, 0, json.dumps({"encoding": "base64", "content": base64.b64encode(appcast_bytes).decode(), "sha": snap["appcast_sha"]}), "")
                    return subprocess.run(cmd, cwd=repo, input=input_text, capture_output=True, text=True, check=True)

                ns_exec = type("A", (), {"version": "2.23.0", "repo": "tisfeng/Easydict", "notes_file": notes_p, "state": state_p, "execute": True})()
                with mock.patch.object(notes_sync, "run_command", side_effect=fake_run), mock.patch.object(notes_sync, "validate_origin_repository"), mock.patch.object(notes_sync, "fetch_git_branches"), mock.patch.object(notes_sync, "verify_fetched_heads"), mock.patch.object(notes_sync, "push_branches"), mock.patch.object(notes_sync, "update_local_branch", return_value="updated"):
                    with self.assertRaisesRegex(notes_sync.NotesSyncError, "drifted"):
                        notes_sync.sync_notes(ns_exec)
                self.assertEqual(patch_cmds, [])
                self.assertEqual(json.loads(state_p.read_text(encoding="utf-8"))["failed_stage"], "release")
                (repo / "unpushed.txt").write_text("u\n", encoding="utf-8")
                helpers.run_cmd(["git", "add", "."], cwd=repo)
                helpers.run_cmd(["git", "commit", "-m", "unpushed"], cwd=repo)
                unpushed_head = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
                with mock.patch.object(notes_sync, "fetch_git_branches"), mock.patch.object(notes_sync, "verify_fetched_heads"), self.assertRaisesRegex(notes_sync.NotesSyncError, "unpushed commits"):
                    notes_sync.prepare_git_sync(repo, "2.23.0", {"main": snap, "dev": dict(snap, branch="dev")}, {"main": head_sha, "dev": unpushed_head}, rendered)

                # Legacy -> bilingual appcast upgrade preview via build_preview & build_appcast_candidate
                bilingual_text = (
                    "<!-- release-notes:en:start -->\n## What's Changed\n\n* EN note\n<!-- release-notes:en:end -->\n\n---\n\n"
                    "<!-- release-notes:zh:start -->\n## 更新内容\n\n* 中文说明\n<!-- release-notes:zh:end -->\n"
                )
                bi_descs = notes_sync.render_appcast_descriptions(bilingual_text, require_bilingual=True)
                legacy_snap = dict(snap, appcast_content=cand, appcast_content_sha256=hashlib.sha256(cand).hexdigest())
                preview_bi = notes_sync.build_preview(
                    "tisfeng/Easydict", "2.23.0", rel, {"main": legacy_snap, "dev": dict(legacy_snap, branch="dev")},
                    {"main": head_sha, "dev": head_sha}, bilingual_text, bi_descs,
                )
                self.assertTrue(preview_bi["targets"]["main"]["appcast_update_required"])
                self.assertEqual(preview_bi["targets"]["main"]["appcast_languages_before"], ["default"])
                self.assertEqual(preview_bi["targets"]["main"]["appcast_languages_after"], ["en", "zh-Hans", "zh-Hant"])
                bi_cand, _ = notes_sync.build_appcast_candidate(cand, "2.23.0", bi_descs)
                bi_item = notes_sync.target_item(ET.ElementTree(ET.fromstring(bi_cand)), "2.23.0")
                self.assertEqual(notes_sync.read_item_descriptions(bi_item), bi_descs)
            finally:
                os.chdir(prev_cwd)

    def test_cli_shims_help_smoke(self) -> None:
        for script in ("release_notes.py", "release_content.py", "release_issues.py"):
            res = subprocess.run([sys.executable, str(SCRIPTS_DIR / script), "--help"], capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, f"{script}: {res.stderr}")


if __name__ == "__main__":
    unittest.main()

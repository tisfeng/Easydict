"""Tests for Git sync/isolation, Draft/Publish ref safety, HTTP asset checks, workflow resume, and cleanup."""
from __future__ import annotations
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from helpers import FakeRunner, appcast_document, appcast_item_xml, build_assets_payload, build_signed_zip, commit_remote_branch, create_template_repo, run_cmd  # noqa: E402
from release_pkg import build, git_appcast, github, promote  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, file_sha256  # noqa: E402

class ReleaseGitAndGitHubTests(unittest.TestCase):
    def test_symbols_require_verified_publication_and_do_not_repeat(self) -> None:
        for action, steps in github.WORKFLOW_STEPS.items():
            names = [name for name, _ in steps]
            if action in ("publish", "release"):
                self.assertGreater(names.index("sentry_upload"), names.index("verify_remote_release"))
            else:
                self.assertNotIn("sentry_upload", names)
        with tempfile.TemporaryDirectory() as td:
            repo, _, _ = create_template_repo(Path(td))
            ctx = ReleaseContext(repo, version="8.8.9", env={"PATH": os.environ["PATH"]})
            vc = ctx.resolve_local_ref_or_raise("HEAD")
            dwarf = ctx.archive_path / build.SYMBOLS_DWARF
            dwarf.parent.mkdir(parents=True)
            dwarf.write_bytes(b"symbols")
            ctx.state.section("release")["version_commit"] = vc
            ctx.state.section("build").update(version_commit=vc, symbols_sha256=file_sha256(dwarf))
            ctx.state.section("run")["workflow"] = "publish"
            with self.assertRaisesRegex(ReleaseError, "verified public release"):
                build.step_upload_symbols(ctx)
            ctx.state.data["completed_steps"] = ["verify_remote_release"]
            # Run real local Git commands, intercept only the external upload.
            uploads = FakeRunner(lambda _: (0, "", ""))
            ctx.runner = lambda cmd, **kw: subprocess.run(cmd, **kw) if cmd[0] == "git" else uploads(cmd, **kw)
            with patch.object(build.shutil, "which", return_value="sentry-cli"):
                dwarf.write_bytes(b"other archive")
                build.step_upload_symbols(ctx)
                self.assertFalse(uploads.calls)
                dwarf.write_bytes(b"symbols")
                build.step_upload_symbols(ctx)
                build.step_upload_symbols(ctx)
            self.assertEqual(len(uploads.calls), 1)
            self.assertEqual(uploads.calls[0][0], "sentry-cli")
            self.assertEqual(uploads.calls[0][-1], str(dwarf))

    def test_review_only_command_and_legacy_resume(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ctx = ReleaseContext(root, version="2.31.0")
            # No project, signing environment or build state exists here.
            with self.assertRaisesRegex(ReleaseError, "review-only"):
                github.run_workflow(ReleaseContext(root, version=ctx.version, build_override="77"), "draft")
            self.assertFalse(ctx.release_dir.exists())
            with self.assertRaisesRegex(ReleaseError, "rerun draft"):
                github.run_workflow(ReleaseContext(root, version=ctx.version, run_mode="resume"), "draft")
            self.assertEqual([name for name, _ in github.WORKFLOW_STEPS["draft"]], ["review_draft"])
            self.assertFalse(ctx.release_dir.exists())

    def test_interrupted_notarization_freezes_review(self):
        with tempfile.TemporaryDirectory() as td:
            ctx = ReleaseContext(Path(td), version="7.8.9")
            ctx.ensure_layout()
            ctx.state.data.update(run={"run_id": "release-1", "workflow": "release"},
                                  completed_steps=["archive_application", "export_application"])
            ctx.state.save()
            with self.assertRaisesRegex(ReleaseError, "resume release-1"):
                github.run_workflow(ctx, "draft")

    def test_review_detects_remote_edits_and_recovers_pending_patch(self):
        ctx = ReleaseContext(Path.cwd(), version="2.31.0")
        snap = dict(databaseId=17, name=ctx.version, tagName=ctx.version, isDraft=True,
                    isPrerelease=True, assets=[], body="first", url="https://example.org/draft")
        record = dict(id=17, name=ctx.version, digest=github.notes.notes_sha256("first"),
                      pending=github.notes.notes_sha256("second"))
        self.assertEqual(github._check_review(ctx, snap, record), record["digest"])
        self.assertEqual(github._check_review(ctx, dict(snap, body="second"), record), record["pending"])
        for change in (dict(databaseId=18), dict(body="manual"), dict(isDraft=False),
                       dict(isPrerelease=False), dict(assets=[{"name": "archive"}])):
            with self.assertRaises(ReleaseError):
                github._check_review(ctx, dict(snap, **change), record)

    def test_reviewed_source_allows_only_version_edits(self):
        with tempfile.TemporaryDirectory() as td:
            repo, _, _ = create_template_repo(Path(td))
            ctx = ReleaseContext(repo, version="7.8.9")
            ctx.ensure_layout()
            ctx.git("worktree", "add", "--detach", str(ctx.worktree), "HEAD")
            project = ctx.worktree / "Easydict.xcodeproj/project.pbxproj"
            project.parent.mkdir()
            for number in (40, 41, 42):
                project.write_text(f"  CURRENT_PROJECT_VERSION = {number};\n")
                if number == 42:
                    (ctx.worktree / "base.txt").write_text("changed")
                ctx.git("add", ".", repo=ctx.worktree)
                ctx.git("commit", "-m", "update", repo=ctx.worktree)
                head = ctx.resolve_local_ref_or_raise("HEAD", repo=ctx.worktree)
                ctx.state.section("release")["version_commit"] = head
                if number == 40:
                    ctx.state.data["review"] = {"source": {"tree": ctx.resolve_local_ref_or_raise(f"{head}^{{tree}}")}}
                    git_appcast.verify_review_tree(ctx)
                elif number == 41:
                    git_appcast.verify_review_tree(ctx, versioned=True)
                else:
                    with self.assertRaisesRegex(ReleaseError, "reviewed source"):
                        git_appcast.verify_review_tree(ctx)
                    with self.assertRaisesRegex(ReleaseError, "unexpected files"):
                        git_appcast.verify_review_tree(ctx, versioned=True)

    def test_completed_draft_preserves_run(self):
        with tempfile.TemporaryDirectory() as td:
            ctx = ReleaseContext(Path(td), version="7.8.9")
            ctx.ensure_layout()
            ctx.state.data.update(run={"run_id": "first", "workflow": "draft"},
                                  completed_steps=["create_github_draft"])
            ctx.state.save()
            before = ctx.state_path.read_bytes()
            for action in ("prepare", "release", "draft"):
                with self.assertRaisesRegex(ReleaseError, "existing Draft"):
                    github.run_workflow(ctx, action, run_id="next")
                self.assertEqual(ctx.state_path.read_bytes(), before)
                self.assertFalse((ctx.release_root / "runs/next.json").exists())

    def test_promote_rechecks_cached_assets_and_identity(self):
        with tempfile.TemporaryDirectory() as td:
            def download(cmd):
                folder = Path(cmd[-1])
                for name, _ in github.EXPECTED_ASSETS:
                    (folder / name).write_bytes(b"abc")
                return 0, "", ""
            runner = FakeRunner(download)
            ctx = ReleaseContext(Path(td), version="7.8.9", runner=runner)
            download([td])
            assets = [dict(a, id=i) for i, a in enumerate(build_assets_payload(Path(td)), 1)]
            snap = dict(databaseId=17, tagName=ctx.version, name=ctx.version, body="notes",
                        url=ctx.notes_url, isDraft=False, isPrerelease=True, assets=assets)
            for i, count in enumerate((1, 1, 2, 3)):
                if i == 2:
                    next(ctx.release_dir.rglob("Easydict.zip")).write_bytes(b"bad")
                if i == 3:
                    assets[0]["id"] = 42
                with tempfile.TemporaryDirectory(dir=td) as folder:
                    promote._assets(ctx, snap, Path(folder))
                    self.assertEqual((Path(folder) / "Easydict.zip").read_bytes(), b"abc")
                self.assertEqual(len(runner.calls), count)

    def test_public_attachment_response(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ctx = ReleaseContext(Path(td), version="2.29.0", public_verify_attempts=1)
            ctx.artifact_dir.mkdir(parents=True)
            ctx.checksum_path.write_bytes(b"abc")
            ctx.verify_dir.mkdir(parents=True, exist_ok=True)

            def verify(mime="application/octet-stream", status=200, length=3, body=b"abc", name="SHA256SUMS.txt"):
                (ctx.verify_dir / f"public-{name}.hdr").write_text(
                    f"HTTP/2 302\n\nHTTP/2 {status}\nContent-Type: {mime}\nContent-Length: {length}\nContent-Range: bytes 0-0/3\n\n")
                (ctx.verify_dir / f"public-{name}").write_bytes(body)
                with patch.object(ReleaseContext, "run", return_value=subprocess.CompletedProcess([], 0)):
                    github._verify_public_asset_url(ctx, name, 3)

            for mime in ("text/plain", "text/plain; charset=utf-8", "application/octet-stream"):
                verify(mime)
            for args, reason in ((dict(mime="text/html"), "content-type"), (dict(status=206), "HTTP 200"),
                                 (dict(length=4), "content-length"), (dict(body=b"abd"), "bytes differ")):
                with self.subTest(args=args), self.assertRaisesRegex(ReleaseError, reason):
                    verify(**args)
            for name in ("Easydict.zip", "Easydict.dmg"):
                verify(name=name, status=206, length=1)
                with self.assertRaisesRegex(ReleaseError, "content-type"):
                    verify("text/plain", name=name, status=206, length=1)

    def test_draft_isolates_equivalent_appcast_history_only(self) -> None:
        with tempfile.TemporaryDirectory() as td, patch.object(ReleaseContext, "validate_remote_urls"):
            repo, remote, _ = create_template_repo(Path(td))
            ctx = ReleaseContext(source_root=repo, version="7.8.9", channel="beta")
            local = ctx.resolve_local_ref_or_raise("dev")
            xml = {"appcast.xml": "<rss/>"}
            main = commit_remote_branch(remote, "main", xml, "sync notes")
            dev = commit_remote_branch(remote, "dev", {**xml, "feature.txt": "keep"}, "dev with synced notes")
            git_appcast.step_sync_local_dev(ctx)
            source = ctx.state.section("source")["commit"]
            self.assertTrue(ctx.is_ancestor(main, source))
            self.assertTrue(ctx.is_ancestor(dev, source))
            self.assertEqual(ctx.git("diff", "--no-ext-diff", dev, source).stdout, "")
            self.assertEqual(ctx.resolve_local_ref_or_raise("dev"), local)
            self.assertEqual(ctx.remote_refs("refs/heads/dev", "refs/heads/main"),
                             {"refs/heads/dev": dev, "refs/heads/main": main})

            commit_remote_branch(remote, "main", {"appcast.xml": "<rss>new</rss>"}, "different notes")
            with self.assertRaisesRegex(ReleaseError, "does not contain"):
                git_appcast.step_sync_local_dev(ctx)
            commit_remote_branch(remote, "main", {**xml, "other.txt": "unreleased"}, "unrelated changes")
            with self.assertRaisesRegex(ReleaseError, "does not contain"):
                git_appcast.step_sync_local_dev(ctx)

    def test_sync_local_dev_fast_path_and_publish_unpushed_dev_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, remote, _ = create_template_repo(Path(td))
            (repo / "docs/changelog/7.8.9.md").parent.mkdir(parents=True, exist_ok=True)
            (repo / "docs/changelog/7.8.9.md").write_text(
                "<!-- release-notes:en:start -->\n# ✨ feat: new\n<!-- release-notes:en:end -->\n"
                "<!-- release-notes:zh:start -->\n# ✨ 新功能：更新\n<!-- release-notes:zh:end -->\n",
                encoding="utf-8",
            )
            run_cmd(["git", "add", "docs/changelog/7.8.9.md"], cwd=repo)
            run_cmd(["git", "commit", "-m", "docs: add 7.8.9 changelog"], cwd=repo)
            # Fast-path when remote_dev == local_dev creates zero dev-sync worktree
            ctx = ReleaseContext(source_root=repo, version="7.8.9", channel="beta")
            with patch.object(ReleaseContext, "validate_remote_urls"):
                git_appcast.step_sync_local_dev(ctx)
                self.assertFalse(ctx.dev_sync_worktree.exists())
                git_appcast.step_prepare_release_worktree(ctx)
                self.assertTrue(ctx.worktree.is_dir())
                vc = ctx.git("rev-parse", "HEAD", repo=ctx.worktree).stdout.strip()
                ctx.state.section("release").update({"version": "7.8.9", "build_number": "41", "channel": "beta", "version_commit": vc})
                shutil_appcast = appcast_document(appcast_item_xml("7.8.9", "41", "beta", "10", "sig"), appcast_item_xml("7.8.8", "40", "", "10", "prev"))
                (ctx.worktree / "appcast.xml").write_text(shutil_appcast, encoding="utf-8")
                ctx.git("add", "appcast.xml", repo=ctx.worktree)
                ctx.git("commit", "-m", "build(release): add 7.8.9 appcast entry", repo=ctx.worktree)
                git_appcast.step_push_draft_refs(ctx)
                # Draft did NOT mutate origin/dev or origin/main
                self.assertNotEqual(
                    run_cmd(["git", "--git-dir", str(remote), "rev-parse", "refs/heads/main"]).stdout.strip(),
                    ctx.state.section("draft_refs")["appcast_commit"],
                )
                # Adding unpushed local dev commit after Draft blocks step_prepare_publish_git
                (repo / "extra.txt").write_text("unpushed\n", encoding="utf-8")
                run_cmd(["git", "add", "extra.txt"], cwd=repo)
                run_cmd(["git", "commit", "-m", "extra"], cwd=repo)
                with self.assertRaises(ReleaseError):
                    git_appcast.step_prepare_publish_git(ctx)
                # Cleanly push dev & prepare publish + push published refs (including diverged main reconciliation)
                run_cmd(["git", "reset", "--hard", ctx.state.section("source")["local_base"]], cwd=repo)
                sig, _ = build_signed_zip(ctx.zip_path, "7.8.9", "41", "13.0")
                ctx.dmg_path.parent.mkdir(parents=True, exist_ok=True)
                ctx.dmg_path.write_bytes(b"dmg")
                ctx.checksum_path.write_text("sum", encoding="utf-8")
                final_xml = appcast_document(appcast_item_xml("7.8.9", "41", "beta", str(ctx.zip_path.stat().st_size), sig), appcast_item_xml("7.8.8", "40", "", "10", "prev"))
                (ctx.worktree / "appcast.xml").write_text(final_xml, encoding="utf-8")
                ctx.git("add", "appcast.xml", repo=ctx.worktree)
                ctx.git("commit", "-m", "build(release): signed 7.8.9", repo=ctx.worktree)
                git_appcast.step_push_draft_refs(ctx)
                git_appcast.step_prepare_publish_git(ctx)
                # An approved Draft must not follow a replaced tag or rewind a concurrent release commit.
                tag_ref = f"refs/tags/{ctx.version}"
                original = ctx.state.section("draft_refs")["tag_oid"]
                remote_git = ["git", "--git-dir", str(remote), "update-ref"]
                run_cmd(remote_git + [tag_ref, ctx.state.section("draft_refs")["appcast_commit"]])
                with self.assertRaisesRegex(ReleaseError, "remote tag"):
                    git_appcast.step_prepare_publish_git(ctx)
                run_cmd(remote_git + [tag_ref, original])
                moved = commit_remote_branch(remote, ctx.release_branch, {"extra": "other work"}, "concurrent")
                rel_ref = f"refs/heads/{ctx.release_branch}"
                with self.assertRaisesRegex(ReleaseError, "release branch moved"):
                    git_appcast.step_push_published_refs(ctx)
                self.assertEqual(ctx.remote_refs(rel_ref)[rel_ref], moved)
                run_cmd(remote_git + [rel_ref, ctx.state.section("draft_refs")["appcast_commit"], moved])
                # Simulate external commit landing on remote main AFTER prepare_publish_git
                commit_remote_branch(remote, "main", {"docs/changelog/7.8.8.md": "ok\n"}, "external changelog")
                git_appcast.step_push_published_refs(ctx)
                self.assertEqual(
                    run_cmd(["git", "--git-dir", str(remote), "cat-file", "-p", "refs/heads/main:docs/changelog/7.8.8.md"]).stdout,
                    "ok\n",
                )
    def test_preview_recovery_pins_identity_and_only_uploads_missing_assets(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ctx = ReleaseContext(root, version="7.8.9", channel="beta")
            ctx.ensure_layout()
            ctx.state.data.update(preview_id=17, run={"run_id": "draft-1", "workflow": "draft"},
                                  completed_steps=["preview_draft"])
            ctx.state.save()
            with self.assertRaisesRegex(ReleaseError, "resume draft-1"):
                github.run_workflow(ctx, "publish")
            self.assertEqual(ctx.state.data["run"]["run_id"], "draft-1")
            ctx.worktree.mkdir()
            run_cmd(["git", "init", "-q"], cwd=ctx.worktree)
            ctx.notes_file.parent.mkdir(parents=True)
            body = ("<!-- release-notes:en:start -->\n# 🐞 fix: results\n<!-- release-notes:en:end -->\n"
                    "<!-- release-notes:zh:start -->\n# 🐞 修复：查询结果\n<!-- release-notes:zh:end -->\n")
            ctx.notes_file.write_text(body, encoding="utf-8")
            run_cmd(["git", "add", "."], cwd=ctx.worktree)
            run_cmd(["git", "-c", "user.name=Test", "-c", "user.email=test@example.com",
                     "commit", "-m", "notes"], cwd=ctx.worktree)
            for path in (ctx.zip_path, ctx.dmg_path, ctx.checksum_path):
                path.write_bytes(path.name.encode())
            assets = build_assets_payload(ctx.artifact_dir)
            draft = dict(databaseId=17, tagName=ctx.version, name=ctx.version, isDraft=True,
                         isPrerelease=True, body=body, assets=assets[:1], url="https://example.org/draft")
            with self.assertRaises(ReleaseError):
                github._validate_snapshot_and_notes(ctx, draft, expected_draft=True)
            with self.assertRaisesRegex(ReleaseError, "ID changed"):
                github._validate_metadata(ctx, dict(draft, databaseId=18), expected_draft=True)
            with self.assertRaisesRegex(ReleaseError, "digest mismatch"):
                github._missing_assets(dict(draft, assets=[dict(assets[0], digest="stale")]), ctx.artifact_dir)
            self.assertEqual(github._missing_assets(draft, ctx.artifact_dir), [ctx.dmg_path.name, ctx.checksum_path.name])

    def test_http_headers_assets_dry_run_and_cleanup_safety(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            art = root / "artifacts"
            art.mkdir()
            for n in ("Easydict.zip", "Easydict.dmg", "SHA256SUMS.txt"):
                (art / n).write_bytes(n.encode("utf-8"))
            github.validate_release_assets({"assets": build_assets_payload(art)}, art)
            with self.assertRaises(ReleaseError):
                github.validate_release_assets({"assets": build_assets_payload(art)[:-1]}, art)
            assets = build_assets_payload(art)
            next(a for a in assets if a["name"] == "SHA256SUMS.txt")["contentType"] = "application/octet-stream"
            with self.assertRaises(ReleaseError):
                github.validate_release_assets({"assets": assets}, art)
            github.validate_http_headers("HTTP/2 206\r\ncontent-length: 1\r\ncontent-type: application/octet-stream\r\ncontent-range: bytes 0-0/12\r\n\r\n", status_code="206", length="1", content_type="application/octet-stream", range_total="12")
            # Dry-run produces plan without creating .tmp/
            ctx = ReleaseContext(source_root=root, version="9.9.9", channel="beta")
            github.run_workflow(ctx, "release", dry_run=True)
            self.assertFalse((root / ".tmp").exists())
            # Cleanup refuses dirty worktree
            vdir = root / ".tmp/release/7.8.9"
            wt = vdir / "worktree"
            wt.mkdir(parents=True)
            run_cmd(["git", "init", str(wt)])
            (wt / "dirty.txt").write_text("dirty", encoding="utf-8")
            with self.assertRaises(ReleaseError):
                github.cleanup("7.8.9", execute=False, source_root=root)
            # Resume skips completed steps while new run clears stale completed_steps
            called = []
            with patch.object(github, "WORKFLOW_STEPS", {"prepare": [("s1", lambda c: called.append("s1")), ("s2", lambda c: called.append("s2"))]}):
                ctx2 = ReleaseContext(source_root=root, version="8.8.8", channel="beta", run_mode="resume")
                first = ReleaseContext(source_root=root, version="8.8.8", channel="beta")
                with patch.dict(github.WORKFLOW_STEPS, prepare=[("s1", lambda c: None)]):
                    github.run_workflow(first, "prepare", run_id="prepare-1")
                github.run_workflow(ctx2, "prepare", run_id="prepare-1")
                ctx_new = ReleaseContext(source_root=root, version="8.8.8", channel="beta", run_mode="new")
                github.run_workflow(ctx_new, "prepare", run_id="prepare-0")
                with self.assertRaisesRegex(ReleaseError, "stale run"):
                    github.run_workflow(ReleaseContext(root, version="8.8.8", run_mode="resume"), "prepare", run_id="prepare-1")
            self.assertEqual(called, ["s2", "s1", "s2"])
            with self.assertRaisesRegex(ReleaseError, "completed publication"):
                github.cleanup("8.8.8", execute=True, source_root=root)
            self.assertTrue(ctx_new.state_path.exists())
            # A failed follow-up must remain resumable until its own completion receipt exists.
            run_cmd(["git", "init", str(root)])
            run_cmd(["git", "-c", "user.name=Test", "-c", "user.email=test@example.com",
                     "commit", "--allow-empty", "-m", "seed"], cwd=root)
            run_cmd(["git", "tag", "8.8.9"], cwd=root)
            oid = run_cmd(["git", "rev-parse", "HEAD"], cwd=root).stdout.strip()
            ctx3 = ReleaseContext(source_root=root, version="8.8.9", channel="beta")
            snapshot = {"databaseId": 1, "tagName": "8.8.9", "name": "8.8.9", "isDraft": False,
                        "isPrerelease": True, "url": ctx3.notes_url,
                        "body": f"* Update by @tisfeng in https://github.com/tisfeng/Easydict/commit/{oid}"}
            with patch.object(github, "WORKFLOW_STEPS", {"publish": [("publish_github_release", lambda c: None)]}), \
                 patch.object(github, "fetch_release_snapshot", side_effect=[ReleaseError("offline"), snapshot]), \
                 patch.object(github.issues, "fetch_open_labeled_issue_numbers", return_value=set()), \
                 patch.object(github.issues, "_run_json", return_value=snapshot):
                with self.assertRaisesRegex(ReleaseError, "offline"):
                    github.run_workflow(ctx3, "publish", run_id="pub-1")
                with self.assertRaisesRegex(ReleaseError, "resume pub-1"):
                    github.run_workflow(ctx3, "publish", run_id="pub-2")
                with self.assertRaisesRegex(ReleaseError, "completed publication"):
                    github.cleanup("8.8.9", execute=True, source_root=root)
                ctx3.run_mode = "resume"
                github.run_workflow(ctx3, "publish", run_id="pub-1")
            self.assertFalse(ctx3.release_dir.exists())
            # Linked worktree merge fallback preserves base_a commits even when existing worktree held another commit
            wt_repo, _, _ = create_template_repo(root / "mrepo")
            (wt_repo / "a.txt").write_text("a\n", encoding="utf-8")
            run_cmd(["git", "add", "a.txt"], cwd=wt_repo)
            run_cmd(["git", "commit", "-m", "a"], cwd=wt_repo)
            base_b = run_cmd(["git", "rev-parse", "HEAD"], cwd=wt_repo).stdout.strip()
            run_cmd(["git", "reset", "--hard", "HEAD~1"], cwd=wt_repo)
            (wt_repo / "b.txt").write_text("b\n", encoding="utf-8")
            run_cmd(["git", "add", "b.txt"], cwd=wt_repo)
            run_cmd(["git", "commit", "-m", "b"], cwd=wt_repo)
            base_a = run_cmd(["git", "rev-parse", "HEAD"], cwd=wt_repo).stdout.strip()
            fb = root / "mrepo/.tmp/release/1.0.0/publish-integration"
            run_cmd(["git", "worktree", "add", "--detach", str(fb), base_b], cwd=wt_repo)
            ctx_m = ReleaseContext(source_root=wt_repo, version="1.0.0")
            merged = git_appcast._merge_tree_or_worktree(ctx_m, base_a, base_b, "m", fb, "pub")
            self.assertTrue(ctx_m.is_ancestor(base_a, merged, repo=fb))
            self.assertTrue(ctx_m.is_ancestor(base_b, merged, repo=fb))
if __name__ == "__main__":
    unittest.main()

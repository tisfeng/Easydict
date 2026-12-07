#!/usr/bin/env python3
"""In-process tests for GitHub Release lifecycle, Draft replacement, and local/public/remote verification."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

TESTS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = TESTS_DIR.parent / "scripts"
for p in (str(TESTS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import helpers  # noqa: E402
import release_notes  # noqa: E402
from release_pkg import github_verify as gv  # noqa: E402
from release_pkg.core import ReleaseContext, ReleaseError, atomic_write_json  # noqa: E402
from release_pkg.locks import ReleaseLockError, acquire_python_version_writer, set_active_publication  # noqa: E402


class ReleaseGitHubAndVerifyTests(unittest.TestCase):
    _tpl_dir: tempfile.TemporaryDirectory[str]
    _tpl_repo: Path
    _tpl_remote: Path
    _pub_b64: str

    @classmethod
    def setUpClass(cls) -> None:
        cls._tpl_dir = tempfile.TemporaryDirectory(prefix="easydict-tpl-gv-")
        cls._tpl_repo, cls._tpl_remote, cls._pub_b64 = helpers.create_template_repo(Path(cls._tpl_dir.name))

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tpl_dir.cleanup()

    def test_http_headers_assets_and_appcast_compare_contracts(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            for name in ("Easydict.zip", "Easydict.dmg", "SHA256SUMS.txt"):
                (tmp / name).write_bytes(name.encode("utf-8"))
            gv.validate_http_headers("HTTP/2 200\r\ncontent-length: 12\r\ncontent-type: application/octet-stream\r\n", length="12", content_type="application/octet-stream")
            gv.validate_http_headers("HTTP/2 206\r\ncontent-length: 1\r\ncontent-type: application/octet-stream\r\ncontent-range: bytes 0-0/99\r\n", status_code="206", length="1", content_type="application/octet-stream", range_total="99")
            with self.assertRaisesRegex(ReleaseError, "Content-Range"):
                gv.validate_http_headers("HTTP/2 206\r\ncontent-length: 1\r\ncontent-type: application/octet-stream\r\ncontent-range: bytes 0-0/10\r\n", status_code="206", length="1", content_type="application/octet-stream", range_total="99")
            assets = helpers.build_assets_payload(tmp)
            gv.validate_release_assets({"assets": assets}, tmp)
            for bad, msg in (
                ([*assets, assets[0]], "exactly one"),
                ([dict(assets[0], state="starter"), *assets[1:]], "not uploaded"),
                ([dict(assets[0], digest="sha256:" + "0" * 64), *assets[1:]], "digest mismatch"),
            ):
                with self.assertRaisesRegex(ReleaseError, msg):
                    gv.validate_release_assets({"assets": bad}, tmp)
            a1, a2 = tmp / "a1.xml", tmp / "a2.xml"
            xml_ok = helpers.appcast_document(helpers.appcast_item_xml("7.8.9", "42", "beta", "12", "sig"))
            a1.write_text(xml_ok, encoding="utf-8")
            a2.write_text(xml_ok, encoding="utf-8")
            gv.compare_appcast(a1, a2, "7.8.9", "42")
            a2.write_text(xml_ok.replace("sig", "other"), encoding="utf-8")
            with self.assertRaisesRegex(ReleaseError, "mismatch"):
                gv.compare_appcast(a1, a2, "7.8.9", "42")
            bi_item = helpers.appcast_item_xml("7.8.9", "42", "beta", "12", "sig").replace(
                "<pubDate>Mon, 24 Aug 2026 00:00:00 +0800</pubDate>",
                '<pubDate>Mon, 24 Aug 2026 00:00:00 +0800</pubDate>\n      <description xml:lang="en">&lt;p&gt;EN&lt;/p&gt;</description>\n      <description xml:lang="zh-Hans">&lt;p&gt;ZH&lt;/p&gt;</description>\n      <description xml:lang="zh-Hant">&lt;p&gt;ZH&lt;/p&gt;</description>',
            )
            a1.write_text(helpers.appcast_document(bi_item), encoding="utf-8")
            a2.write_text(helpers.appcast_document(bi_item), encoding="utf-8")
            gv.compare_appcast(a1, a2, "7.8.9", "42")
            a2.write_text(
                helpers.appcast_document(bi_item.replace('<description xml:lang="zh-Hant">&lt;p&gt;ZH&lt;/p&gt;</description>', '<description xml:lang="zh-Hant">&lt;p&gt;DIFF&lt;/p&gt;</description>')),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ReleaseError, "mismatch"):
                gv.compare_appcast(a1, a2, "7.8.9", "42")

    def test_draft_verify_publish_and_drift_guards_in_process(self) -> None:
        version = "7.8.9"
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            repo, _ = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, tmp)
            rel_dir = repo / f".tmp/release/{version}"
            wt, state, artifacts, appcast_dir = rel_dir / "worktree", rel_dir / "state", rel_dir / "artifacts", rel_dir / "appcast"
            for p in (state, artifacts, appcast_dir):
                p.mkdir(parents=True, exist_ok=True)
            helpers.run_cmd(["git", "worktree", "add", "-b", f"release/sync-{version}", str(wt), "dev"], cwd=repo)
            notes = wt / f"changelog/{version}.md"
            notes.parent.mkdir(parents=True, exist_ok=True)
            notes_text = "## What's Changed\n\n* In-process verify check\n"
            notes.write_text(notes_text, encoding="utf-8")
            helpers.run_cmd(["git", "add", str(notes.relative_to(wt))], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", "notes"], cwd=wt)
            vc = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
            helpers.run_cmd(["git", "tag", "-a", version, vc, "-m", f"Easydict {version}"], cwd=wt)
            tag_oid = helpers.run_cmd(["git", "rev-parse", f"refs/tags/{version}"], cwd=wt).stdout.strip()
            sig_b64, _ = helpers.build_signed_zip(artifacts / "Easydict.zip", version=version, build="42")
            (artifacts / "Easydict.dmg").write_text("dmg", encoding="utf-8")
            (artifacts / "SHA256SUMS.txt").write_text("sums\n", encoding="utf-8")
            (appcast_dir / "appcast.xml").write_text(helpers.appcast_document(helpers.appcast_item_xml(version, "42", "beta", str((artifacts / "Easydict.zip").stat().st_size), sig_b64)), encoding="utf-8")
            from release_pkg.appcast import set_release_notes_link
            set_release_notes_link(appcast_dir / "appcast.xml", version, "42", f"https://github.com/tisfeng/Easydict/releases/tag/{version}", notes, SCRIPTS_DIR)
            (wt / "appcast.xml").write_bytes((appcast_dir / "appcast.xml").read_bytes())
            helpers.run_cmd(["git", "add", "appcast.xml"], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", "appcast"], cwd=wt)
            appcast_commit = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
            (state / "release.env").write_text(f"RELEASE_SAVED_VERSION={version}\nRELEASE_SAVED_BUILD=42\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={vc}\n", encoding="utf-8")
            (state / "channel-transition.env").write_text(f"RELEASE_TRANSITION_VERSION={version}\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n", encoding="utf-8")
            (state / "draft-refs.env").write_text(f"DRAFT_REFS_VERSION={version}\nDRAFT_RELEASE_BRANCH=release/sync-{version}\nDRAFT_VERSION_COMMIT={vc}\nDRAFT_APPCAST_COMMIT={appcast_commit}\nDRAFT_TAG_OID={tag_oid}\n", encoding="utf-8")
            (state / "publish-git.env").write_text(f"PUBLISH_GIT_VERSION={version}\nPUBLISH_VERSION_COMMIT={vc}\nPUBLISH_PREPARED_HEAD={appcast_commit}\nPUBLISH_LOCAL_DEV_BASE={vc}\nPUBLISH_REMOTE_DEV_BASE={vc}\nPUBLISH_REMOTE_MAIN_BASE={vc}\nPUBLISH_REMOTE_RELEASE_BASE={appcast_commit}\n", encoding="utf-8")
            atomic_write_json(state / "release-notes.json", release_notes.notes_metadata(notes, version))
            snap = {"databaseId": 100, "tagName": version, "name": version, "isDraft": True, "isPrerelease": True, "body": notes_text.rstrip("\n"), "assets": helpers.build_assets_payload(artifacts), "url": "https://example.invalid"}
            gh_calls: list[list[str]] = []

            def runner(cmd: list[str], **kw) -> subprocess.CompletedProcess[str]:
                if cmd[:3] == ["gh", "release", "view"]:
                    gh_calls.append(list(cmd))
                    return subprocess.CompletedProcess(cmd, 0, json.dumps(snap), "")
                if cmd[:3] == ["gh", "api", "--method"] and "PATCH" in cmd:
                    gh_calls.append(list(cmd))
                    snap["isDraft"] = False
                    return subprocess.CompletedProcess(cmd, 0, "{}", "")
                if cmd[0] == "curl":
                    url = cmd[-1]
                    if "--output" in cmd:
                        Path(cmd[cmd.index("--output") + 1]).write_bytes((artifacts / "SHA256SUMS.txt").read_bytes())
                        return subprocess.CompletedProcess(cmd, 0, "", "")
                    size = (artifacts / url.rsplit("/", 1)[-1]).stat().st_size
                    if "Range: bytes=0-0" in cmd:
                        hdr = f"HTTP/2 206\r\ncontent-length: 1\r\ncontent-type: application/octet-stream\r\ncontent-range: bytes 0-0/{size}\r\n"
                        if "-D" in cmd:
                            Path(cmd[cmd.index("-D") + 1]).write_text(hdr, encoding="utf-8")
                        return subprocess.CompletedProcess(cmd, 0, hdr, "")
                    return subprocess.CompletedProcess(cmd, 0, f"HTTP/2 200\r\ncontent-length: {size}\r\ncontent-type: application/octet-stream\r\n", "")
                return subprocess.run(cmd, **kw)

            env = {"RELEASE_SOURCE_ROOT": str(repo), "VERSION": version, "CHANNEL": "beta", "RELEASE_SPARKLE_PUBLIC_KEY": self._pub_b64}
            ctx = ReleaseContext.from_env(env, runner=runner)
            gv.step_verify_github_draft(ctx)
            self.assertEqual(len(gh_calls), 1)
            snap["name"] = f"{version}\t"
            with self.assertRaisesRegex(ReleaseError, "must equal"):
                gv.step_publish_github_release(ctx, baseline_verifier=lambda _c: None)
            self.assertFalse(any("PATCH" in c for c in gh_calls))
            snap["name"] = version
            with self.assertRaisesRegex(ReleaseLockError, "missing global publication lock token"):
                set_active_publication(repo, version, "publishing", release_id=100, env_map=env)
            with acquire_python_version_writer(repo, version, "publish", global_publish=True) as held:
                pub_ctx = ReleaseContext.from_env({**env, **held["child_env"]}, runner=runner)
                gv.step_publish_github_release(pub_ctx, baseline_verifier=lambda _c: None)
                self.assertTrue(any("releases/100" in " ".join(c) for c in gh_calls))
                gv.step_verify_public_release_assets(pub_ctx)

            # Verify predecessor draft check runs BEFORE publication PATCH & _find_release_id_in_list handles --slurp pages
            snap["isDraft"] = True
            (state / "channel-transition.env").write_text(f"RELEASE_TRANSITION_VERSION={version}\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=7.8.8\n", encoding="utf-8")
            patch_before = sum(1 for c in gh_calls if "PATCH" in c)
            def prev_draft_runner(cmd: list[str], **kw) -> subprocess.CompletedProcess[str]:
                if cmd[:4] == ["gh", "release", "view", "7.8.8"]:
                    return subprocess.CompletedProcess(cmd, 0, json.dumps({"tagName": "7.8.8", "isDraft": True, "isPrerelease": True}), "")
                return runner(cmd, **kw)
            with self.assertRaisesRegex(ReleaseError, "previous beta release is still a draft"):
                gv.step_publish_github_release(ReleaseContext.from_env(env, runner=prev_draft_runner), baseline_verifier=lambda _c: None)
            self.assertEqual(sum(1 for c in gh_calls if "PATCH" in c), patch_before)

    def test_redraft_snapshot_and_idempotent_delete_by_frozen_id(self) -> None:
        version = "9.9.0"
        with tempfile.TemporaryDirectory() as d:
            repo, _ = helpers.clone_template_repo(self._tpl_repo, self._tpl_remote, Path(d))
            rel_dir = repo / f".tmp/release/{version}"
            wt = rel_dir / "worktree"
            (rel_dir / "state").mkdir(parents=True)
            helpers.run_cmd(["git", "worktree", "add", "-b", f"release/sync-{version}", str(wt), "dev"], cwd=repo)
            notes = wt / f"changelog/{version}.md"
            notes.parent.mkdir(parents=True, exist_ok=True)
            notes.write_text("## What's Changed\n\n* Replacement test\n", encoding="utf-8")
            helpers.run_cmd(["git", "add", str(notes.relative_to(wt))], cwd=wt)
            helpers.run_cmd(["git", "commit", "-m", "notes"], cwd=wt)
            vc = helpers.run_cmd(["git", "rev-parse", "HEAD"], cwd=wt).stdout.strip()
            helpers.run_cmd(["git", "tag", "-a", version, vc, "-m", version], cwd=wt)
            helpers.run_cmd(["git", "push", "origin", f"refs/tags/{version}"], cwd=wt)
            (rel_dir / "state/release.env").write_text(f"RELEASE_SAVED_VERSION={version}\nRELEASE_SAVED_BUILD=41\nRELEASE_SAVED_CHANNEL=beta\nRELEASE_VERSION_COMMIT={vc}\n", encoding="utf-8")
            atomic_write_json(rel_dir / "state/release-notes.json", release_notes.notes_metadata(notes, version))
            top = {"id": 444, "node_id": "N1", "tag_name": version, "draft": True, "prerelease": True, "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"}
            deleted = False

            def runner(cmd: list[str], **kw) -> subprocess.CompletedProcess[str]:
                nonlocal deleted
                if cmd[:2] == ["gh", "api"]:
                    ep = cmd[-1]
                    if "--method" in cmd and "DELETE" in cmd:
                        deleted = True
                        return subprocess.CompletedProcess(cmd, 0, "", "")
                    if ep.endswith("releases?per_page=1"):
                        return subprocess.CompletedProcess(cmd, 0, json.dumps([] if deleted else [top]), "")
                    if ep.endswith("releases/444"):
                        return subprocess.CompletedProcess(cmd, 1 if deleted else 0, "" if deleted else json.dumps(top), "Not Found" if deleted else "")
                    if "releases?per_page=100" in ep:
                        return subprocess.CompletedProcess(cmd, 0, json.dumps([] if deleted else [[{"id": 1}], [top]]), "")
                    if "contents/appcast.xml" in ep:
                        return subprocess.CompletedProcess(cmd, 0, (repo / "appcast.xml").read_text(encoding="utf-8"), "")
                if cmd[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(cmd, 1 if deleted else 0, "", "not found")
                return subprocess.run(cmd, **kw)

            ctx = ReleaseContext.from_env({"RELEASE_SOURCE_ROOT": str(repo), "VERSION": version, "CHANNEL": "beta", "DRAFT_MODE": "replace"}, runner=runner)
            gv.step_snapshot_draft_replacement(ctx)
            self.assertTrue((rel_dir / "replacement/metadata.env").is_file())
            ctx.mark_replacement_complete("refs-replaced")
            gv.step_delete_replaced_github_draft(ctx)
            self.assertTrue(deleted)
            self.assertTrue(ctx.replacement_is_complete("draft-deleted"))
            gv.step_delete_replaced_github_draft(ctx)


if __name__ == "__main__":
    unittest.main()

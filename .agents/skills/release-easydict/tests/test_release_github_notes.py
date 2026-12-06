#!/usr/bin/env python3
"""Behavior tests for canonical notes in GitHub Draft creation."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[4]
GITHUB = ROOT / ".agents/skills/release-easydict/scripts/release-github.sh"
PUBLISH_GIT = ROOT / ".agents/skills/release-easydict/scripts/release-publish-git.sh"
NOTES = ROOT / ".agents/skills/release-easydict/scripts/release_notes.py"
APPCAST_PY = ROOT / ".agents/skills/release-easydict/scripts/release-appcast.py"
APPCAST_TESTS_PATH = Path(__file__).resolve().with_name("test_release_appcast.py")
_SPEC = importlib.util.spec_from_file_location("release_appcast_tests_helper", APPCAST_TESTS_PATH)
assert _SPEC is not None and _SPEC.loader is not None
_APPCAST_HELPERS = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_APPCAST_HELPERS)


class ReleaseGitHubNotesTests(unittest.TestCase):
    def test_draft_uses_only_frozen_changelog(self) -> None:
        version = "7.8.9"
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            repository = temporary / "repository"
            tools = temporary / "tools"
            release_dir = repository / f".tmp/release/{version}"
            worktree = release_dir / "worktree"
            state = release_dir / "state"
            artifacts = release_dir / "artifacts"
            notes = worktree / f"changelog/{version}.md"
            for path in (tools, state, artifacts, notes.parent):
                path.mkdir(parents=True, exist_ok=True)
            notes.write_text("## What's Changed\n\n* One change\n", encoding="utf-8")
            subprocess.run(
                ["git", "init", "-b", "release", str(worktree)],
                check=True,
                capture_output=True,
                text=True,
            )
            subprocess.run(
                ["git", "config", "user.name", "Release Test"],
                cwd=worktree,
                check=True,
            )
            subprocess.run(
                ["git", "config", "user.email", "release@example.com"],
                cwd=worktree,
                check=True,
            )
            subprocess.run(
                ["git", "add", str(notes.relative_to(worktree))],
                cwd=worktree,
                check=True,
            )
            subprocess.run(
                ["git", "commit", "-m", "release notes"],
                cwd=worktree,
                check=True,
                capture_output=True,
                text=True,
            )
            for name in ("Easydict.zip", "Easydict.dmg", "SHA256SUMS.txt"):
                (artifacts / name).write_text(name, encoding="utf-8")
            (state / "release.env").write_text(
                "\n".join(
                    [
                        f"RELEASE_SAVED_VERSION={version}",
                        "RELEASE_SAVED_BUILD=42",
                        "RELEASE_SAVED_CHANNEL=beta",
                        f"RELEASE_VERSION_COMMIT={'1' * 40}",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            snapshot = subprocess.run(
                [
                    "python3",
                    str(NOTES),
                    "snapshot",
                    "--file",
                    str(notes),
                    "--version",
                    version,
                    "--state",
                    str(state / "release-notes.json"),
                ],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(snapshot.returncode, 0, snapshot.stderr)

            calls = temporary / "gh-calls.log"
            existing_release = temporary / "existing-release.json"
            fake_gh = tools / "gh"
            fake_gh.write_text(
                """#!/usr/bin/env python3
import os
from pathlib import Path
import sys

with open(os.environ["GH_CALLS"], "a", encoding="utf-8") as handle:
    handle.write(" ".join(sys.argv[1:]) + "\\n")

state = Path(os.environ["EXISTING_RELEASE"])
if sys.argv[1:3] == ["release", "view"]:
    if state.exists():
        print(state.read_text(encoding="utf-8"))
        raise SystemExit(0)
    raise SystemExit(1)
if sys.argv[1:3] in (["release", "create"], ["release", "edit"]):
    raise SystemExit(0)
if sys.argv[1] == "api" and "PATCH" in sys.argv:
    raise SystemExit(0)
raise SystemExit(2)
""",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            env = os.environ.copy()
            env.update(
                {
                    "PATH": f"{tools}:{env['PATH']}",
                    "GH_CALLS": str(calls),
                    "EXISTING_RELEASE": str(existing_release),
                    "RELEASE_SOURCE_ROOT": str(repository),
                    "RELEASE_REPOSITORY": "example/repository",
                    "VERSION": version,
                    "CHANNEL": "beta",
                    "DRAFT_MODE": "normal",
                }
            )
            result = subprocess.run(
                [str(GITHUB), "draft"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            logged = calls.read_text(encoding="utf-8")
            self.assertIn(f"--notes-file {notes}", logged)
            self.assertNotIn("--generate-notes", logged)

            existing_release.write_text(
                json.dumps(
                    {
                        "databaseId": 100,
                        "tagName": version,
                        "name": version,
                        "isDraft": True,
                        "isPrerelease": True,
                        "body": "drifted",
                        "assets": [],
                        "url": "https://example.invalid",
                    }
                ),
                encoding="utf-8",
            )
            calls.write_text("", encoding="utf-8")
            remote_drift = subprocess.run(
                [str(GITHUB), "draft"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(remote_drift.returncode, 0)
            self.assertIn(
                "GitHub Release body differs from canonical changelog",
                remote_drift.stderr,
            )
            remote_drift_calls = calls.read_text(encoding="utf-8")
            self.assertNotIn("release upload", remote_drift_calls)

            calls.write_text("", encoding="utf-8")
            notes.write_text("## Drifted\n", encoding="utf-8")
            drifted = subprocess.run(
                [str(GITHUB), "draft"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(drifted.returncode, 0)
            self.assertIn(
                "unstaged release notes differ from the frozen release commit",
                drifted.stderr,
            )
            self.assertEqual(calls.read_text(encoding="utf-8"), "")

    def test_verify_draft_checks_title_and_digest_in_single_gh_call(self) -> None:
        version = "7.8.9"
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            repository = temporary / "repository"
            remote = temporary / "origin.git"
            tools = temporary / "tools"
            release_dir = repository / f".tmp/release/{version}"
            worktree = release_dir / "worktree"
            state = release_dir / "state"
            artifacts = release_dir / "artifacts"
            appcast_dir = release_dir / "appcast"
            for path in (tools, state, artifacts, appcast_dir):
                path.mkdir(parents=True, exist_ok=True)
            notes_text = "## What's Changed\n\n* One change\n"
            subprocess.run(["git", "init", "--bare", str(remote)], check=True, capture_output=True)
            subprocess.run(["git", "init", "-b", "dev", str(repository)], check=True, capture_output=True)
            subprocess.run(["git", "config", "user.name", "Release Test"], cwd=repository, check=True)
            subprocess.run(["git", "config", "user.email", "release@example.com"], cwd=repository, check=True)
            subprocess.run(["git", "config", "commit.gpgsign", "false"], cwd=repository, check=True)
            (repository / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            (repository / "README.md").write_text("base\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repository, check=True)
            subprocess.run(["git", "commit", "-m", "base"], cwd=repository, check=True, capture_output=True)
            subprocess.run(["git", "branch", "main"], cwd=repository, check=True)
            subprocess.run(["git", "remote", "add", "origin", str(remote)], cwd=repository, check=True)
            subprocess.run(["git", "push", "origin", "dev", "main"], cwd=repository, check=True, capture_output=True)
            subprocess.run(["git", "worktree", "add", "-b", f"release/sync-{version}", str(worktree), "dev"], cwd=repository, check=True, capture_output=True)
            notes = worktree / f"changelog/{version}.md"
            notes.parent.mkdir(parents=True, exist_ok=True)
            notes.write_text(notes_text, encoding="utf-8")
            subprocess.run(["git", "add", str(notes.relative_to(worktree))], cwd=worktree, check=True)
            subprocess.run(["git", "commit", "-m", "release notes"], cwd=worktree, check=True, capture_output=True)
            version_commit = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=worktree, check=True, capture_output=True, text=True
            ).stdout.strip()
            subprocess.run(["git", "tag", version, version_commit], cwd=worktree, check=True, capture_output=True)

            private_key, public_key_b64 = _APPCAST_HELPERS.generate_ed25519_keypair(temporary)
            signature_b64 = _APPCAST_HELPERS.build_signed_zip(
                artifacts / "Easydict.zip", private_key, public_key_b64
            )
            (artifacts / "Easydict.dmg").write_text("Easydict.dmg", encoding="utf-8")
            (artifacts / "SHA256SUMS.txt").write_text("SHA256SUMS.txt", encoding="utf-8")

            appcast_xml = _APPCAST_HELPERS.appcast_document(
                f"""
        <item>
            <title>{version}</title>
            <sparkle:channel>beta</sparkle:channel>
            <pubDate>Sun, 23 Aug 2026 00:00:00 +0800</pubDate>
            <sparkle:version>42</sparkle:version>
            <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
            <sparkle:releaseNotesLink>https://github.com/example/repository/releases/tag/{version}</sparkle:releaseNotesLink>
            <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
            <enclosure url="https://github.com/example/repository/releases/download/{version}/Easydict.zip"
                length="{(artifacts / 'Easydict.zip').stat().st_size}" type="application/octet-stream"
                sparkle:edSignature="{signature_b64}" />
        </item>
                """
            )
            staged_appcast = appcast_dir / "appcast.xml"
            staged_appcast.write_text(appcast_xml, encoding="utf-8")
            subprocess.run(
                [
                    "python3",
                    str(APPCAST_PY),
                    "set-link",
                    "--appcast",
                    str(staged_appcast),
                    "--version",
                    version,
                    "--build",
                    "42",
                    "--url",
                    f"https://github.com/example/repository/releases/tag/{version}",
                    "--notes-file",
                    str(notes),
                ],
                check=True,
                capture_output=True,
            )
            (worktree / "appcast.xml").write_bytes(staged_appcast.read_bytes())
            subprocess.run(["git", "add", "appcast.xml"], cwd=worktree, check=True)
            subprocess.run(["git", "commit", "-m", "appcast"], cwd=worktree, check=True, capture_output=True)
            appcast_commit = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=worktree, check=True, capture_output=True, text=True
            ).stdout.strip()
            subprocess.run(
                ["git", "push", "origin", f"refs/heads/release/sync-{version}", f"refs/tags/{version}"],
                cwd=repository,
                check=True,
                capture_output=True,
            )

            expected_types = {
                "Easydict.zip": "application/zip",
                "Easydict.dmg": "application/x-apple-diskimage",
                "SHA256SUMS.txt": "text/plain; charset=utf-8",
            }
            assets = []
            for name, content_type in expected_types.items():
                artifact = artifacts / name
                digest = hashlib.sha256(artifact.read_bytes()).hexdigest()
                assets.append(
                    {
                        "name": name,
                        "state": "uploaded",
                        "size": artifact.stat().st_size,
                        "contentType": content_type,
                        "digest": f"sha256:{digest}",
                    }
                )
            (state / "release.env").write_text(
                "\n".join(
                    [
                        f"RELEASE_SAVED_VERSION={version}",
                        "RELEASE_SAVED_BUILD=42",
                        "RELEASE_SAVED_CHANNEL=beta",
                        f"RELEASE_VERSION_COMMIT={version_commit}",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            (state / "channel-transition.env").write_text(
                f"RELEASE_TRANSITION_VERSION={version}\nRELEASE_TRANSITION_CHANNEL=beta\nRELEASE_PREVIOUS_BETA_VERSION=\n",
                encoding="utf-8",
            )
            (state / "draft-refs.env").write_text(
                "\n".join(
                    [
                        f"DRAFT_REFS_VERSION={version}",
                        f"DRAFT_RELEASE_BRANCH=release/sync-{version}",
                        f"DRAFT_VERSION_COMMIT={version_commit}",
                        f"DRAFT_APPCAST_COMMIT={appcast_commit}",
                        f"DRAFT_TAG_OID={version_commit}",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            subprocess.run(
                [
                    "python3",
                    str(NOTES),
                    "snapshot",
                    "--file",
                    str(notes),
                    "--version",
                    version,
                    "--state",
                    str(state / "release-notes.json"),
                ],
                check=True,
                capture_output=True,
                text=True,
            )

            calls = temporary / "gh-calls.log"
            snapshot = temporary / "release-snapshot.json"
            fake_gh = tools / "gh"
            fake_gh.write_text(
                """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

with open(os.environ["GH_CALLS"], "a", encoding="utf-8") as handle:
    handle.write(" ".join(sys.argv[1:]) + "\\n")
if sys.argv[1:3] == ["release", "view"]:
    print(Path(os.environ["RELEASE_SNAPSHOT"]).read_text(encoding="utf-8"))
    raise SystemExit(0)
if sys.argv[1:3] == ["release", "edit"]:
    raise SystemExit(0)
if sys.argv[1] == "api" and "PATCH" in sys.argv:
    snap_path = Path(os.environ["RELEASE_SNAPSHOT"])
    data = json.loads(snap_path.read_text(encoding="utf-8"))
    if "draft=false" in sys.argv:
        data["isDraft"] = False
        snap_path.write_text(json.dumps(data), encoding="utf-8")
    raise SystemExit(0)
raise SystemExit(2)
""",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            real_git = shutil.which("git")
            fake_git = tools / "git"
            fake_git.write_text(
                f"""#!/usr/bin/env python3
import os, sys
real_git = {real_git!r}
args = sys.argv[1:]
for idx in range(len(args) - 1):
    if args[idx] == "remote" and args[idx + 1] == "get-url":
        print("https://github.com/example/repository.git")
        raise SystemExit(0)
os.execv(real_git, [real_git, *args])
""",
                encoding="utf-8",
            )
            fake_git.chmod(0o755)
            env = os.environ.copy()
            env.update(
                {
                    "PATH": f"{tools}:{env['PATH']}",
                    "GH_CALLS": str(calls),
                    "RELEASE_SNAPSHOT": str(snapshot),
                    "RELEASE_SOURCE_ROOT": str(repository),
                    "RELEASE_REPOSITORY": "example/repository",
                    "RELEASE_SPARKLE_PUBLIC_KEY": public_key_b64,
                    "VERSION": version,
                    "CHANNEL": "beta",
                    "DRAFT_MODE": "normal",
                }
            )
            subprocess.run([str(PUBLISH_GIT), "prepare"], cwd=repository, env=env, check=True, capture_output=True)

            payload = {
                "databaseId": 100,
                "tagName": version,
                "name": version,
                "isDraft": True,
                "isPrerelease": True,
                "body": notes_text.rstrip("\n"),
                "assets": assets,
                "url": "https://example.invalid",
            }
            snapshot.write_text(json.dumps(payload), encoding="utf-8")
            ok = subprocess.run(
                [str(GITHUB), "verify-draft"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertEqual(len(calls.read_text(encoding="utf-8").splitlines()), 1)

            # Wrong Release title must fail before publish.
            bad_title = dict(payload, name=f"{version} ✨ feat: legacy")
            snapshot.write_text(json.dumps(bad_title), encoding="utf-8")
            calls.write_text("", encoding="utf-8")
            title_res = subprocess.run(
                [str(GITHUB), "publish"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(title_res.returncode, 0)
            self.assertIn("must equal", title_res.stderr)
            self.assertNotIn("release edit", calls.read_text(encoding="utf-8"))

            # Trailing tab in JSON title must NOT be normalized away by Bash read.
            tab_title = dict(payload, name=f"{version}\t")
            snapshot.write_text(json.dumps(tab_title), encoding="utf-8")
            calls.write_text("", encoding="utf-8")
            tab_res = subprocess.run(
                [str(GITHUB), "publish"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(tab_res.returncode, 0)
            self.assertIn("must equal", tab_res.stderr)
            self.assertNotIn("PATCH", calls.read_text(encoding="utf-8"))

            # Equal-size wrong-digest asset must fail before publish.
            bad_assets = [dict(item) for item in assets]
            bad_assets[0]["digest"] = "sha256:" + ("0" * 64)
            bad_digest = dict(payload, assets=bad_assets)
            snapshot.write_text(json.dumps(bad_digest), encoding="utf-8")
            calls.write_text("", encoding="utf-8")
            digest_res = subprocess.run(
                [str(GITHUB), "publish"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(digest_res.returncode, 0)
            self.assertIn("GitHub asset digest mismatch", digest_res.stderr)
            self.assertNotIn("PATCH", calls.read_text(encoding="utf-8"))
            timings_payload = json.loads((state / "timings.json").read_text(encoding="utf-8"))
            failed_events = [
                event
                for event in timings_payload.get("events", [])
                if event.get("step") == "publish_github_release"
            ]
            self.assertGreaterEqual(len(failed_events), 1)
            self.assertEqual(failed_events[-1]["status"], "failed")

            # Stale frozen notes snapshot must fail publish even if GitHub body matches local notes.
            snapshot.write_text(json.dumps(payload), encoding="utf-8")
            (state / "release-notes.json").write_text('{"notes_sha256":"stale"}\n', encoding="utf-8")
            calls.write_text("", encoding="utf-8")
            stale_notes = subprocess.run(
                [str(GITHUB), "publish"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(stale_notes.returncode, 0)
            self.assertIn("differs", stale_notes.stderr)
            self.assertNotIn("PATCH", calls.read_text(encoding="utf-8"))

            # Restore valid snapshot; valid publish must target verified databaseId 100.
            (state / "release-notes.json").unlink()
            subprocess.run(
                [
                    "python3",
                    str(NOTES),
                    "snapshot",
                    "--file",
                    str(notes),
                    "--version",
                    version,
                    "--state",
                    str(state / "release-notes.json"),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            calls.write_text("", encoding="utf-8")
            published = subprocess.run(
                [str(GITHUB), "publish"],
                cwd=repository,
                env=env,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(published.returncode, 0, published.stderr)
            patch_log = calls.read_text(encoding="utf-8")
            self.assertIn("releases/100", patch_log)
            self.assertNotIn("release edit", patch_log)


if __name__ == "__main__":
    unittest.main()

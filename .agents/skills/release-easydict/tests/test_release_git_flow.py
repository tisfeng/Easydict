import base64
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[4]
BRANCH_SYNC = ROOT / ".agents/skills/release-easydict/scripts/release-branch-sync.sh"
PUBLISH_GIT = ROOT / ".agents/skills/release-easydict/scripts/release-publish-git.sh"
VERIFY = ROOT / ".agents/skills/release-easydict/scripts/release-verify.sh"
RELEASE_NOTES = ROOT / ".agents/skills/release-easydict/scripts/release_notes.py"
RELEASE_APPCAST = ROOT / ".agents/skills/release-easydict/scripts/release-appcast.py"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def run(command, *, cwd=None, env=None, check=True):
    result = subprocess.run(
        command,
        cwd=cwd,
        env=env,
        check=False,
        text=True,
        capture_output=True,
    )
    if check and result.returncode != 0:
        raise AssertionError(
            f"command failed: {command}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


def configure_repository(repository):
    run(["git", "config", "user.name", "Release Test"], cwd=repository)
    run(
        ["git", "config", "user.email", "release@example.com"],
        cwd=repository,
    )
    run(["git", "config", "commit.gpgsign", "false"], cwd=repository)


def install_remote_url_shim(temporary, env):
    bin_dir = temporary / "git-shim"
    bin_dir.mkdir(exist_ok=True)
    real_git = shutil.which("git")
    shim = bin_dir / "git"
    shim.write_text(
        f"""#!/usr/bin/env python3
import os
import sys

real_git = {real_git!r}
args = sys.argv[1:]
for idx in range(len(args) - 1):
    if args[idx] == "remote" and args[idx + 1] == "get-url":
        print("https://github.com/tisfeng/Easydict.git")
        raise SystemExit(0)
os.execv(real_git, [real_git, *args])
""",
        encoding="utf-8",
    )
    shim.chmod(0o755)
    env["PATH"] = f"{bin_dir}:{env['PATH']}"


class ReleaseGitFlowTests(unittest.TestCase):
    def test_release_branch_uses_shared_naming_without_creating_files(self):
        common = ROOT / ".agents/skills/release-easydict/scripts/release-common.sh"
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            for version, expected in (("2.25.0", "release/sync-2.25.0"), ("2.25.0-beta.1", "release/sync-2.25.0-beta.1")):
                env = dict(os.environ, VERSION=version, RELEASE_SOURCE_ROOT=str(temporary))
                result = run(
                    ["bash", "-c", 'source "$1"; printf "%s" "$RELEASE_BRANCH"', "bash", str(common)],
                    cwd=temporary, env=env,
                )
                self.assertEqual(result.stdout, expected)
                self.assertEqual(list(temporary.iterdir()), [])
            result = run(
                ["bash", "-c", 'source "$1"', "bash", str(common)],
                cwd=temporary, env=dict(os.environ, VERSION="../main", RELEASE_SOURCE_ROOT=str(temporary)), check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Branch naming failed", result.stderr)
            self.assertEqual(list(temporary.iterdir()), [])

    def test_draft_is_isolated_and_publish_merges_into_local_dev(self):
        version = "7.8.9"
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            repository = temporary / "repository"
            remote = temporary / "origin.git"
            remote_worker = temporary / "remote-worker"

            openssl_bin = shutil.which("openssl") or "/opt/homebrew/bin/openssl"
            if Path("/opt/homebrew/opt/openssl@3/bin/openssl").is_file():
                openssl_bin = "/opt/homebrew/opt/openssl@3/bin/openssl"
            elif Path("/opt/homebrew/bin/openssl").is_file():
                openssl_bin = "/opt/homebrew/bin/openssl"
            priv_key = temporary / "ed25519-priv.pem"
            pub_der = temporary / "ed25519-pub.der"
            run([openssl_bin, "genpkey", "-algorithm", "ED25519", "-out", str(priv_key)])
            run([openssl_bin, "pkey", "-in", str(priv_key), "-pubout", "-outform", "DER", "-out", str(pub_der)])
            public_key_b64 = base64.b64encode(pub_der.read_bytes()[-32:]).decode("ascii")

            run(["git", "init", "--bare", str(remote)])
            run(["git", "init", "-b", "dev", str(repository)])
            configure_repository(repository)
            (repository / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            (repository / "base.txt").write_text("base\n", encoding="utf-8")
            info_plist = repository / "Easydict/App/Info.plist"
            info_plist.parent.mkdir(parents=True)
            info_plist.write_bytes(
                plistlib.dumps(
                    {
                        "CFBundleShortVersionString": "7.8.8",
                        "CFBundleVersion": "41",
                        "LSMinimumSystemVersion": "13.0",
                        "SUPublicEDKey": public_key_b64,
                    }
                )
            )
            base_appcast = (
                f'<?xml version="1.0" encoding="UTF-8"?>\n'
                f'<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0">\n'
                f'  <channel>\n    <title>Easydict</title>\n'
                f'    <item>\n      <title>7.8.8</title>\n'
                f'      <pubDate>Sun, 23 Aug 2026 00:00:00 +0800</pubDate>\n'
                f'      <sparkle:version>41</sparkle:version>\n'
                f'      <sparkle:shortVersionString>7.8.8</sparkle:shortVersionString>\n'
                f'      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>\n'
                f'      <enclosure url="https://github.com/tisfeng/Easydict/releases/download/7.8.8/Easydict.zip" '
                f'length="10" type="application/octet-stream" sparkle:edSignature="prev" />\n'
                f'    </item>\n  </channel>\n</rss>\n'
            )
            (repository / "appcast.xml").write_text(base_appcast, encoding="utf-8")
            notes = repository / f"changelog/{version}.md"
            notes.parent.mkdir()
            notes_text = "## What's Changed\n\n* Test release\n"
            notes.write_text(notes_text, encoding="utf-8")
            run(
                [
                    "git",
                    "add",
                    ".gitignore",
                    "base.txt",
                    "Easydict/App/Info.plist",
                    "appcast.xml",
                    str(notes.relative_to(repository)),
                ],
                cwd=repository,
            )
            run(["git", "commit", "-m", "base"], cwd=repository)
            base_commit = run(
                ["git", "rev-parse", "HEAD"], cwd=repository
            ).stdout.strip()
            run(["git", "branch", "main"], cwd=repository)
            run(["git", "remote", "add", "origin", str(remote)], cwd=repository)
            run(["git", "push", "origin", "dev", "main"], cwd=repository)

            release_dir = repository / f".tmp/release/{version}"
            release_worktree = release_dir / "worktree"
            release_worktree.parent.mkdir(parents=True)
            run(
                [
                    "git",
                    "worktree",
                    "add",
                    "-b",
                    f"release/sync-{version}",
                    str(release_worktree),
                    base_commit,
                ],
                cwd=repository,
            )
            (release_worktree / "release.txt").write_text(
                "version\n", encoding="utf-8"
            )
            run(["git", "add", "release.txt"], cwd=release_worktree)
            run(
                ["git", "commit", "-m", f"build(release): bump {version}"],
                cwd=release_worktree,
            )
            version_commit = run(
                ["git", "rev-parse", "HEAD"], cwd=release_worktree
            ).stdout.strip()

            state = release_dir / "state"
            state.mkdir()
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
            run(
                [
                    "python3",
                    str(RELEASE_NOTES),
                    "snapshot",
                    "--file",
                    str(release_worktree / f"changelog/{version}.md"),
                    "--version",
                    version,
                    "--state",
                    str(state / "release-notes.json"),
                ]
            )
            env = os.environ.copy()
            env.update(
                {
                    "RELEASE_SOURCE_ROOT": str(repository),
                    "VERSION": version,
                    "CHANNEL": "beta",
                    "DRAFT_MODE": "normal",
                }
            )

            install_remote_url_shim(temporary, env)

            release_notes = release_worktree / f"changelog/{version}.md"
            release_notes.write_text("## Drifted\n", encoding="utf-8")
            rejected_push = run(
                [str(BRANCH_SYNC), "push-version"],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(rejected_push.returncode, 0)
            self.assertIn(
                "unstaged release notes differ from the frozen release commit",
                rejected_push.stderr,
            )
            missing_drifted_release = run(
                [
                    "git",
                    "--git-dir",
                    str(remote),
                    "show-ref",
                    "--verify",
                    f"refs/heads/release/sync-{version}",
                ],
                check=False,
            )
            self.assertNotEqual(missing_drifted_release.returncode, 0)
            release_notes.write_text(notes_text, encoding="utf-8")

            artifacts_dir = release_dir / "artifacts"
            artifacts_dir.mkdir(parents=True)
            archive_path = artifacts_dir / "Easydict.zip"
            app_plist = plistlib.dumps(
                {
                    "CFBundleShortVersionString": version,
                    "CFBundleVersion": "42",
                    "LSMinimumSystemVersion": "13.0",
                    "SUPublicEDKey": public_key_b64,
                }
            )
            with zipfile.ZipFile(archive_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                zf.writestr("Easydict.app/Contents/Info.plist", app_plist)
                zf.writestr("Easydict.app/Contents/MacOS/Easydict", b"binary")
            sig_path = temporary / "Easydict.sig"
            run(
                [
                    openssl_bin,
                    "pkeyutl",
                    "-sign",
                    "-rawin",
                    "-inkey",
                    str(priv_key),
                    "-in",
                    str(archive_path),
                    "-out",
                    str(sig_path),
                ]
            )
            sig_b64 = base64.b64encode(sig_path.read_bytes()).decode("ascii")
            candidate_appcast = (
                f'<?xml version="1.0" encoding="UTF-8"?>\n'
                f'<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0">\n'
                f'  <channel>\n    <title>Easydict</title>\n'
                f'    <item>\n      <title>{version}</title>\n'
                f'      <sparkle:channel>beta</sparkle:channel>\n'
                f'      <pubDate>Mon, 24 Aug 2026 00:00:00 +0800</pubDate>\n'
                f'      <sparkle:version>42</sparkle:version>\n'
                f'      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>\n'
                f'      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>\n'
                f'      <enclosure url="https://github.com/tisfeng/Easydict/releases/download/{version}/Easydict.zip" '
                f'length="{archive_path.stat().st_size}" type="application/octet-stream" sparkle:edSignature="{sig_b64}" />\n'
                f'    </item>\n'
                f'    <item>\n      <title>7.8.8</title>\n'
                f'      <pubDate>Sun, 23 Aug 2026 00:00:00 +0800</pubDate>\n'
                f'      <sparkle:version>41</sparkle:version>\n'
                f'      <sparkle:shortVersionString>7.8.8</sparkle:shortVersionString>\n'
                f'      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>\n'
                f'      <enclosure url="https://github.com/tisfeng/Easydict/releases/download/7.8.8/Easydict.zip" '
                f'length="10" type="application/octet-stream" sparkle:edSignature="prev" />\n'
                f'    </item>\n  </channel>\n</rss>\n'
            )
            appcast_file = release_worktree / "appcast.xml"
            appcast_file.write_text(candidate_appcast, encoding="utf-8")
            run(
                [
                    str(RELEASE_APPCAST),
                    "set-link",
                    "--appcast",
                    str(appcast_file),
                    "--version",
                    version,
                    "--build",
                    "42",
                    "--url",
                    f"https://github.com/tisfeng/Easydict/releases/tag/{version}",
                    "--notes-file",
                    str(release_notes),
                ]
            )
            run(["git", "add", "appcast.xml"], cwd=release_worktree)
            run(
                [
                    "git",
                    "commit",
                    "-m",
                    f"build(release): add {version} appcast entry",
                ],
                cwd=release_worktree,
            )
            appcast_commit = run(
                ["git", "rev-parse", "HEAD"], cwd=release_worktree
            ).stdout.strip()

            run([str(BRANCH_SYNC), "push-version"], cwd=repository, env=env)
            for ref in ("refs/heads/dev", "refs/heads/main"):
                ref_commit = run(
                    ["git", "--git-dir", str(remote), "rev-parse", ref]
                ).stdout.strip()
                self.assertEqual(ref_commit, base_commit)
            draft_commit = run(
                [
                    "git",
                    "--git-dir",
                    str(remote),
                    "rev-parse",
                    f"refs/heads/release/sync-{version}",
                ]
            ).stdout.strip()
            self.assertEqual(draft_commit, appcast_commit)
            tag_commit = run(
                [
                    "git",
                    "--git-dir",
                    str(remote),
                    "rev-parse",
                    f"refs/tags/{version}^{{commit}}",
                ]
            ).stdout.strip()
            self.assertEqual(tag_commit, version_commit)

            (repository / "local.txt").write_text("local\n", encoding="utf-8")
            run(["git", "add", "local.txt"], cwd=repository)
            run(["git", "commit", "-m", "local dev work"], cwd=repository)
            unpushed_prepare = run(
                [str(PUBLISH_GIT), "prepare"], cwd=repository, env=env, check=False
            )
            self.assertNotEqual(unpushed_prepare.returncode, 0)
            self.assertIn("local dev has unpushed commits added after Draft approval", unpushed_prepare.stderr)

            # Reset local dev back to approved base while preserving unrelated worktree checkout.
            run(["git", "reset", "--hard", base_commit], cwd=repository)
            run(["git", "switch", "-c", "feature/in-progress"], cwd=repository)
            (repository / "uncommitted.txt").write_text(
                "preserve me\n", encoding="utf-8"
            )
            feature_head = run(
                ["git", "rev-parse", "HEAD"], cwd=repository
            ).stdout.strip()

            run(
                ["git", "clone", "--branch", "dev", str(remote), str(remote_worker)]
            )
            configure_repository(remote_worker)
            (remote_worker / "remote.txt").write_text("remote\n", encoding="utf-8")
            run(["git", "add", "remote.txt"], cwd=remote_worker)
            run(["git", "commit", "-m", "remote dev work"], cwd=remote_worker)
            remote_commit = run(
                ["git", "rev-parse", "HEAD"], cwd=remote_worker
            ).stdout.strip()
            run(["git", "push", "origin", "dev"], cwd=remote_worker)

            run([str(PUBLISH_GIT), "prepare"], cwd=repository, env=env)
            prepared_head = run(
                ["git", "rev-parse", "HEAD"],
                cwd=release_dir / "publish-integration",
            ).stdout.strip()
            for commit in (remote_commit, version_commit):
                result = run(
                    ["git", "merge-base", "--is-ancestor", commit, prepared_head],
                    cwd=repository,
                    check=False,
                )
                self.assertEqual(result.returncode, 0)

            run([str(PUBLISH_GIT), "push"], cwd=repository, env=env)
            local_dev = run(
                ["git", "rev-parse", "refs/heads/dev"], cwd=repository
            ).stdout.strip()
            remote_dev = run(
                ["git", "--git-dir", str(remote), "rev-parse", "refs/heads/dev"]
            ).stdout.strip()
            remote_main = run(
                ["git", "--git-dir", str(remote), "rev-parse", "refs/heads/main"]
            ).stdout.strip()
            remote_release = run(
                [
                    "git",
                    "--git-dir",
                    str(remote),
                    "rev-parse",
                    f"refs/heads/release/sync-{version}",
                ]
            ).stdout.strip()
            self.assertEqual(local_dev, remote_dev)
            self.assertEqual(remote_main, appcast_commit)
            self.assertEqual(remote_release, appcast_commit)
            self.assertEqual(
                run(
                    ["git", "branch", "--show-current"], cwd=repository
                ).stdout.strip(),
                "feature/in-progress",
            )
            self.assertEqual(
                run(["git", "rev-parse", "HEAD"], cwd=repository).stdout.strip(),
                feature_head,
            )
            self.assertEqual(
                (repository / "uncommitted.txt").read_text(encoding="utf-8"),
                "preserve me\n",
            )
            for commit in (remote_commit, appcast_commit):
                result = run(
                    ["git", "merge-base", "--is-ancestor", commit, local_dev],
                    cwd=repository,
                    check=False,
                )
                self.assertEqual(result.returncode, 0)

            run([str(PUBLISH_GIT), "cleanup"], cwd=repository, env=env)
            run([str(BRANCH_SYNC), "cleanup"], cwd=repository, env=env)
            missing_release = run(
                [
                    "git",
                    "--git-dir",
                    str(remote),
                    "show-ref",
                    "--verify",
                    f"refs/heads/release/sync-{version}",
                ],
                check=False,
            )
            self.assertNotEqual(missing_release.returncode, 0)
            self.assertFalse((release_dir / "publish-integration").exists())
            self.assertFalse(release_worktree.exists())
            self.assertNotIn(
                f"release/sync-{version}",
                run(["git", "branch", "--list"], cwd=repository).stdout,
            )
            self.assertTrue(
                (state / "remote-release-branch-cleaned.complete").is_file()
            )

    def test_publish_and_verify_reject_tag_oid_mismatch_without_overwriting_local_tag(self):
        version = "7.9.0"
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            repository = temporary / "repository"
            remote = temporary / "origin.git"

            run(["git", "init", "--bare", str(remote)])
            run(["git", "init", "-b", "dev", str(repository)])
            configure_repository(repository)
            (repository / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
            notes = repository / f"changelog/{version}.md"
            notes.parent.mkdir()
            notes.write_text("## What's Changed\n\n* Tag OID test\n", encoding="utf-8")
            run(
                ["git", "add", ".gitignore", str(notes.relative_to(repository))],
                cwd=repository,
            )
            run(["git", "commit", "-m", "base"], cwd=repository)
            base_commit = run(["git", "rev-parse", "HEAD"], cwd=repository).stdout.strip()
            run(["git", "branch", "main"], cwd=repository)
            run(["git", "remote", "add", "origin", str(remote)], cwd=repository)
            run(["git", "push", "origin", "dev", "main"], cwd=repository)

            release_dir = repository / f".tmp/release/{version}"
            release_worktree = release_dir / "worktree"
            release_worktree.parent.mkdir(parents=True)
            run(
                [
                    "git",
                    "worktree",
                    "add",
                    "-b",
                    f"release/sync-{version}",
                    str(release_worktree),
                    base_commit,
                ],
                cwd=repository,
            )
            (release_worktree / "version.txt").write_text("1\n", encoding="utf-8")
            run(["git", "add", "version.txt"], cwd=release_worktree)
            run(["git", "commit", "-m", "version commit"], cwd=release_worktree)
            version_commit = run(
                ["git", "rev-parse", "HEAD"], cwd=release_worktree
            ).stdout.strip()
            (release_worktree / "appcast.xml").write_text("<rss/>\n", encoding="utf-8")
            run(["git", "add", "appcast.xml"], cwd=release_worktree)
            run(["git", "commit", "-m", "appcast commit"], cwd=release_worktree)
            appcast_commit = run(
                ["git", "rev-parse", "HEAD"], cwd=release_worktree
            ).stdout.strip()

            state = release_dir / "state"
            state.mkdir()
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
            run(
                [
                    "python3",
                    str(RELEASE_NOTES),
                    "snapshot",
                    "--file",
                    str(release_worktree / f"changelog/{version}.md"),
                    "--version",
                    version,
                    "--state",
                    str(state / "release-notes.json"),
                ]
            )
            env = os.environ.copy()
            env.update(
                {
                    "RELEASE_SOURCE_ROOT": str(repository),
                    "VERSION": version,
                    "CHANNEL": "beta",
                    "DRAFT_MODE": "normal",
                }
            )
            install_remote_url_shim(temporary, env)
            run([str(BRANCH_SYNC), "push-version"], cwd=repository, env=env)
            local_tag_oid = run(
                ["git", "rev-parse", f"refs/tags/{version}"], cwd=repository
            ).stdout.strip()

            # Replace remote tag with another annotated tag pointing to the SAME commit.
            other = temporary / "other"
            run(["git", "clone", str(remote), str(other)])
            configure_repository(other)
            run(
                [
                    "git",
                    "tag",
                    "-f",
                    "-a",
                    version,
                    version_commit,
                    "-m",
                    "retagged same commit",
                ],
                cwd=other,
            )
            tampered_remote_tag_oid = run(
                ["git", "rev-parse", f"refs/tags/{version}"], cwd=other
            ).stdout.strip()
            self.assertNotEqual(tampered_remote_tag_oid, local_tag_oid)
            run(["git", "push", "--force", "origin", f"refs/tags/{version}"], cwd=other)

            failed_prepare = run(
                [str(PUBLISH_GIT), "prepare"], cwd=repository, env=env, check=False
            )
            self.assertNotEqual(failed_prepare.returncode, 0)
            self.assertIn(
                "remote Tag object identity does not match Draft",
                failed_prepare.stderr,
            )

            # Verify verify_published_refs fails on Tag OID mismatch WITHOUT overwriting local tag.
            (state / "publish-git.env").write_text(
                "\n".join(
                    [
                        f"PUBLISH_GIT_VERSION={version}",
                        f"PUBLISH_VERSION_COMMIT={version_commit}",
                        f"PUBLISH_PREPARED_HEAD={appcast_commit}",
                        f"PUBLISH_LOCAL_DEV_BASE={base_commit}",
                        f"PUBLISH_REMOTE_DEV_BASE={base_commit}",
                        f"PUBLISH_REMOTE_MAIN_BASE={base_commit}",
                        f"PUBLISH_REMOTE_RELEASE_BASE={appcast_commit}",
                        f"PUBLISH_APPCAST_COMMIT={appcast_commit}",
                        f"PUBLISH_INTEGRATION_HEAD={appcast_commit}",
                        "PUBLISH_LOCAL_DEV_UPDATE_MODE=update-ref",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            run(["git", "update-ref", "refs/heads/dev", appcast_commit], cwd=repository)
            run(["git", "push", "--force", "origin", f"{appcast_commit}:refs/heads/dev", f"{appcast_commit}:refs/heads/main"], cwd=repository)
            verify_fail = run(
                ["bash", "-c", 'source "$1"; verify_published_refs', "bash", str(VERIFY)],
                cwd=repository,
                env=env,
                check=False,
            )
            self.assertNotEqual(verify_fail.returncode, 0)
            self.assertIn("remote release tag object differs from local tag", verify_fail.stderr)
            self.assertEqual(
                run(["git", "rev-parse", f"refs/tags/{version}"], cwd=repository).stdout.strip(),
                local_tag_oid,
            )


if __name__ == "__main__":
    unittest.main()

from __future__ import annotations

import argparse
from contextlib import contextmanager
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest
from unittest.mock import patch


SKILL_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_PATH = SKILL_ROOT / "scripts" / "submit_pr.py"
EXPECTED_HEADINGS = [
    "## 背景 / Context",
    "## 变更内容 / Changes",
    "## 关联 Issue / Linked Issues",
    "## 验证 / Verification",
    "## 截图 / Screenshots",
]
SPEC = importlib.util.spec_from_file_location("submit_pr", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
submit_pr = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = submit_pr
SPEC.loader.exec_module(submit_pr)


def run(command: list[str], *, cwd: Path, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(command, cwd=cwd, env=env, check=False, capture_output=True, text=True)
    if result.returncode != 0:
        raise AssertionError(
            f"command failed: {command!r}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


FAKE_SSH_SH = """\
#!/bin/sh
set -eu
for last do :; done
set -f
cmd=${last%% *}
rest=${last#* }
repo=${rest#\\'}
repo=${repo%\\'}
repo=${repo#/}
case "$cmd" in
  git-upload-pack|git-receive-pack) ;;
  *) exit 2 ;;
esac
case "$repo" in
  acme/project.git) target="$FAKE_BASE_REMOTE" ;;
  contrib/project.git) target="$FAKE_FORK_REMOTE" ;;
  *) exit 2 ;;
esac
exec "$cmd" "$target"
"""

FAKE_GH_CORE = r"""
def handle_gh(args, state, head_sha):
    state.setdefault("gh_calls", []).append(args)

    def value(flag):
        return args[args.index(flag) + 1]

    if args[:2] == ["auth", "status"]:
        return 0, "Logged in to github.com\n", ""
    if args[:2] == ["repo", "view"]:
        state.setdefault("repo_views", []).append(args[2])
        return 0, json.dumps(state["repos"][args[2].casefold()]) + "\n", ""
    if args[:2] == ["pr", "list"]:
        head = value("--head")
        base = value("--base")
        pr = state.get("pr")
        matches = (
            pr is not None
            and ":" not in head
            and pr["state"] == "OPEN"
            and pr["baseRefName"] == base
            and pr["headRefName"] == head
        )
        return 0, json.dumps([pr] if matches else []) + "\n", ""
    if args[:3] == ["api", "-X", "GET"]:
        endpoint = args[3]
        fields = dict(args[i + 1].split("=", 1) for i, arg in enumerate(args) if arg == "-f")
        pr = state.get("pr")
        base_repo_from_pr = (
            pr["url"].removeprefix("https://github.com/").rsplit("/pull/", 1)[0]
            if pr else ""
        )
        pr_head = f"{pr['headRepositoryOwner']['login']}:{pr['headRefName']}" if pr else ""
        matches = (
            pr is not None
            and endpoint == f"repos/{base_repo_from_pr}/pulls"
            and fields.get("state") == "open"
            and fields.get("base") == pr["baseRefName"]
            and fields.get("head") == pr_head
        )
        payload = (
            [{"number": pr["number"], "head": {"repo": {"full_name": f"{pr['headRepositoryOwner']['login']}/{pr['headRepository']['name']}"}}}]
            if matches else []
        )
        return 0, json.dumps(payload) + "\n", ""
    if args[:3] == ["pr", "create", "--help"]:
        return 0, "--attach file\n", ""
    if args[:2] == ["pr", "create"]:
        base_repo = value("--repo")
        head = value("--head")
        if ":" in head:
            owner, branch = head.split(":", 1)
            head_repo = f"{owner}/{base_repo.split('/', 1)[1]}"
        else:
            branch = head
            head_repo = base_repo
        body = Path(value("--body-file")).read_text(encoding="utf-8")
        attachments = [args[i + 1] for i, arg in enumerate(args) if arg == "--attach"]
        limit = state.get("attachment_limit", len(attachments))
        for index, attachment in enumerate(attachments[:limit], start=1):
            path, _, label = attachment.partition("#")
            asset = Path(path)
            assert asset.read_bytes()
            url = f"https://github.com/user-attachments/assets/uploaded-{index}"
            if asset.suffix in (".mp4", ".mov", ".webm"):
                assert not label and "#" not in attachment
                media = f"![]({url})" if state.get("video_as_image") else url
            else:
                assert label
                media = "![{}]({})".format(re.sub(r"([\\\[\]])", r"\\\1", label), url)
            body = body.rstrip() + "\n\n" + media
        pr = {
            "number": 42,
            "title": value("--title"),
            "url": f"https://github.com/{base_repo}/pull/42",
            "body": body,
            "baseRefName": value("--base"),
            "headRefName": branch,
            "headRefOid": head_sha,
            "headRepository": {"name": head_repo.split("/", 1)[1]},
            "headRepositoryOwner": {"login": head_repo.split("/", 1)[0]},
            "isCrossRepository": head_repo != base_repo,
            "isDraft": "--draft" in args,
            "state": "OPEN",
            "closingIssuesReferences": [],
        }
        state["pr"] = pr
        state["create_count"] = state.get("create_count", 0) + 1
        if len(attachments) > limit:
            return 1, pr["url"] + "\n", "simulated attachment upload failure\n"
        return 0, pr["url"] + "\n", ""
    if args[:2] == ["pr", "view"]:
        state["pr"]["headRefOid"] = "0" * 40 if state.get("corrupt_final_view") else head_sha
        return 0, json.dumps(state["pr"]) + "\n", ""
    return 2, "", f"unexpected fake gh command: {args}\n"
"""

_FAKE_GH_NS: dict[str, object] = {"json": json, "Path": Path, "re": re}
exec(FAKE_GH_CORE, _FAKE_GH_NS)
dispatch_fake_gh = _FAKE_GH_NS["handle_gh"]


class RenderTests(unittest.TestCase):
    def content(self, **overrides: object) -> submit_pr.PRContent:
        values: dict[str, object] = {
            "title": "feat(cli): add deterministic PR submission",
            "context": "PR creation needs a deterministic workflow.",
            "changes": "Add deterministic PR planning and submission.",
            "verification": "- Unit tests passed.",
            "issues": ("#123",),
            "ui_change": False,
            "draft": False,
        }
        values.update(overrides)
        return submit_pr.PRContent(**values)

    def test_bundled_template_renders_fixed_five_section_contract(self) -> None:
        body = submit_pr.render_pr_body(self.content())
        self.assertEqual([line for line in body.splitlines() if line.startswith("## ")], EXPECTED_HEADINGS)
        self.assertIn("## 背景 / Context\n\nPR creation needs", body)
        self.assertIn("## 变更内容 / Changes\n\nAdd deterministic", body)
        self.assertIn("## 关联 Issue / Linked Issues\n\n- #123", body)
        self.assertTrue(body.endswith("## 截图 / Screenshots\n\nN/A\n"))

    def test_optional_issues_and_ui_screenshot_notice_are_rendered(self) -> None:
        body = submit_pr.render_pr_body(self.content(issues=(), ui_change=True))
        linked = body.split(EXPECTED_HEADINGS[2], 1)[1].split(EXPECTED_HEADINGS[3], 1)[0]
        self.assertEqual(linked.strip(), "")
        self.assertTrue(body.endswith(f"{submit_pr.UI_SCREENSHOT_NOTICE}\n"))

    def test_issue_policy_forbid_rejects_auto_close_but_neutral_allows_it(self) -> None:
        self.assertIn("Fixes #123", submit_pr.render_pr_body(self.content(context="Fixes #123", issue_policy="neutral")))
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "auto-closing"):
            submit_pr.render_pr_body(self.content(context="Fixes #123", issue_policy="forbid"))

    def test_context_and_changes_are_required(self) -> None:
        for field in ("context", "changes"):
            with self.subTest(field=field), self.assertRaisesRegex(submit_pr.SubmitPRError, field):
                submit_pr.render_pr_body(self.content(**{field: ""}))

    def test_partial_screenshots_keep_uploaded_image_and_notice(self) -> None:
        body = submit_pr.render_pr_body(
            self.content(
                ui_change=True,
                media=(submit_pr.MediaAttachment("screenshot", "Light [README]", "https://example.org/light.png"),),
                media_incomplete=True,
            )
        )
        self.assertIn(r"![Light \[README\]](<https://example.org/light.png>)", body)
        self.assertIn(submit_pr.UI_SCREENSHOT_NOTICE, body)

    def test_invalid_evidence_cannot_break_out_of_template_fields(self) -> None:
        cases = (
            {"issues": ("#123\n## New heading",)},
            {"related_prs": (("https://github.com/acme/project/issues/42", "Related"),)},
            {"related_prs": (("https://github.com/acme/project/pull/42", "\n"),)},
            {"media": (submit_pr.MediaAttachment("screenshot", "Light", "/tmp/light.png"),)},
            {"media": (submit_pr.MediaAttachment("screenshot", "Light", "https://example.org/a>b"),)},
            {"media": (submit_pr.MediaAttachment("video", "Recording", "http://example.org/demo.mp4"),)},
            {"media": (submit_pr.MediaAttachment("video", "Recording", "https://example.org/demo\n"),)},
        )
        for overrides in cases:
            with self.subTest(overrides=overrides), self.assertRaises(submit_pr.SubmitPRError):
                submit_pr.render_pr_body(self.content(**overrides))


class SeededRepoMixin:
    _shared_seed: dict[str, object] | None = None

    @classmethod
    def _ensure_seed(cls) -> dict[str, object]:
        if cls._shared_seed is not None:
            return cls._shared_seed
        seed_temp = tempfile.TemporaryDirectory()
        seed_root = Path(seed_temp.name)
        seed_base_remote = seed_root / "base.git"
        seed_fork_remote = seed_root / "fork.git"
        seed_repo = seed_root / "checkout"
        seed_bin = seed_root / "bin"
        seed_bin.mkdir()

        fake_ssh = seed_bin / "fake-ssh"
        fake_ssh.write_text(FAKE_SSH_SH, encoding="utf-8")
        fake_ssh.chmod(0o755)

        fake_gh = seed_bin / "gh"
        fake_gh.write_text(
            "#!/usr/bin/env python3\n"
            "import fcntl, json, os, re, sys\n"
            "from pathlib import Path\n"
            f"{FAKE_GH_CORE}\n"
            "state_path = Path(os.environ['FAKE_GH_STATE'])\n"
            "with open(state_path.with_suffix('.lock'), 'w') as lock_file:\n"
            "    fcntl.flock(lock_file, fcntl.LOCK_EX)\n"
            "    state = json.loads(state_path.read_text(encoding='utf-8'))\n"
            "    rc, out, err = handle_gh(sys.argv[1:], state, os.environ['FAKE_HEAD_SHA'])\n"
            "    state_path.write_text(json.dumps(state), encoding='utf-8')\n"
            "sys.stdout.write(out)\n"
            "sys.stderr.write(err)\n"
            "raise SystemExit(rc)\n",
            encoding="utf-8",
        )
        fake_gh.chmod(0o755)

        run(["git", "init", "--bare", str(seed_base_remote)], cwd=seed_root)
        run(["git", "init", "--bare", str(seed_fork_remote)], cwd=seed_root)
        run(["git", "init", "-b", "main", str(seed_repo)], cwd=seed_root)
        run(["git", "config", "user.name", "Submit PR Test"], cwd=seed_repo)
        run(["git", "config", "user.email", "submit-pr@example.com"], cwd=seed_repo)
        (seed_repo / "base.txt").write_text("base\n", encoding="utf-8")
        run(["git", "add", "base.txt"], cwd=seed_repo)
        run(["git", "-c", "commit.gpgsign=false", "commit", "-m", "chore: seed repository"], cwd=seed_repo)
        run(["git", "remote", "add", "upstream", "git@github.com:acme/project.git"], cwd=seed_repo)
        seed_env = {
            **os.environ,
            "GIT_SSH_COMMAND": str(fake_ssh),
            "GIT_SSH_VARIANT": "ssh",
            "FAKE_BASE_REMOTE": str(seed_base_remote),
            "FAKE_FORK_REMOTE": str(seed_fork_remote),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        run(["git", "push", "-u", "upstream", "main"], cwd=seed_repo, env=seed_env)
        seed_base_sha = run(["git", "rev-parse", "HEAD"], cwd=seed_repo).stdout.strip()
        run(["git", "checkout", "-b", "feat/deterministic-pr-submission"], cwd=seed_repo)
        (seed_repo / "feature.txt").write_text("feature\n", encoding="utf-8")
        run(["git", "add", "feature.txt"], cwd=seed_repo)
        run(
            ["git", "-c", "commit.gpgsign=false", "commit", "-m", "feat(cli): add deterministic PR submission"],
            cwd=seed_repo,
        )
        seed_head_sha = run(["git", "rev-parse", "HEAD"], cwd=seed_repo).stdout.strip()
        cls._shared_seed = {
            "temp": seed_temp,
            "base_remote": seed_base_remote,
            "fork_remote": seed_fork_remote,
            "repo": seed_repo,
            "bin": seed_bin,
            "base_sha": seed_base_sha,
            "head_sha": seed_head_sha,
        }
        return cls._shared_seed

    @classmethod
    def setUpClass(cls) -> None:
        seed = SeededRepoMixin._ensure_seed()
        cls.seed_base_remote = seed["base_remote"]
        cls.seed_fork_remote = seed["fork_remote"]
        cls.seed_repo = seed["repo"]
        cls.seed_bin = seed["bin"]
        cls.seed_base_sha = seed["base_sha"]
        cls.seed_head_sha = seed["head_sha"]

    @classmethod
    def tearDownModule(cls) -> None:  # pragma: no cover
        pass

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.base_remote = self.root / "base.git"
        self.fork_remote = self.root / "fork.git"
        self.repo = self.root / "checkout"
        shutil.copytree(self.seed_base_remote, self.base_remote)
        shutil.copytree(self.seed_fork_remote, self.fork_remote)
        shutil.copytree(self.seed_repo, self.repo)
        self.base_sha = self.seed_base_sha
        self.head_sha = self.seed_head_sha
        self.state_path = self.root / "gh-state.json"
        self.write_state()

    def write_state(self) -> None:
        self.state_path.write_text(
            json.dumps({
                "repos": {
                    "acme/project": {
                        "nameWithOwner": "acme/project",
                        "defaultBranchRef": {"name": "main"},
                        "isFork": False,
                        "parent": None,
                    },
                    "contrib/project": {
                        "nameWithOwner": "contrib/project",
                        "defaultBranchRef": {"name": "main"},
                        "isFork": True,
                        "parent": {"nameWithOwner": "acme/project"},
                    },
                }
            }),
            encoding="utf-8",
        )

    def git_environment(self) -> dict[str, str]:
        return {
            **os.environ,
            "GIT_SSH_COMMAND": str(self.seed_bin / "fake-ssh"),
            "GIT_SSH_VARIANT": "ssh",
            "FAKE_BASE_REMOTE": str(self.base_remote),
            "FAKE_FORK_REMOTE": str(self.fork_remote),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }

    def environment(self) -> dict[str, str]:
        return {
            **self.git_environment(),
            "PATH": f"{self.seed_bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_GH_STATE": str(self.state_path),
            "FAKE_HEAD_SHA": self.head_sha,
            "PYTHONPYCACHEPREFIX": str(self.root / "pycache"),
        }

    def argv(
        self,
        action: str,
        *extra: str,
        title: str = "feat(cli): add deterministic PR submission",
        context: str = "PR creation needs a deterministic workflow.",
        changes: str = "Add deterministic PR submission.",
        verification: str = "- Unit tests passed.",
        head_branch: str | None = "feat/deterministic-pr-submission",
    ) -> list[str]:
        if action == "preflight":
            cmd = ["preflight", "--repo-root", str(self.repo)]
        else:
            cmd = [
                action, "--repo-root", str(self.repo),
                "--title", title, "--context", context,
                "--changes", changes, "--verification", verification,
            ]
        if head_branch is not None:
            cmd.extend(("--head-branch", head_branch))
        return [*cmd, *extra]

    def command(self, action: str, *extra: str, **kwargs: object) -> list[str]:
        return [sys.executable, str(SCRIPT_PATH), *self.argv(action, *extra, **kwargs)]


class InProcessWorkflowTests(SeededRepoMixin, unittest.TestCase):
    def setUp(self) -> None:
        super().setUp()
        self.gh_lock = threading.Lock()
        self.env_patcher = patch.dict(os.environ, self.environment(), clear=True)
        self.env_patcher.start()
        self.addCleanup(self.env_patcher.stop)

    @contextmanager
    def fake_gh_context(self):
        state_path = self.state_path
        lock = self.gh_lock

        def fake_run(command, *, cwd, check=True):
            if command and command[0] == "gh":
                with lock:
                    state = json.loads(state_path.read_text(encoding="utf-8"))
                    rc, out, err = dispatch_fake_gh(list(command[1:]), state, self.head_sha)
                    state_path.write_text(json.dumps(state), encoding="utf-8")
                if check and rc != 0:
                    detail = err.strip() or out.strip()
                    raise submit_pr.SubmitPRError(f"command failed ({rc}): {' '.join(command)}\n{detail}")
                return subprocess.CompletedProcess(list(command), rc, out, err)
            result = subprocess.run(list(command), cwd=cwd, check=False, capture_output=True, text=True)
            if check and result.returncode != 0:
                detail = result.stderr.strip() or result.stdout.strip()
                raise submit_pr.SubmitPRError(f"command failed ({result.returncode}): {' '.join(command)}\n{detail}")
            return result

        with patch.object(submit_pr, "run_command", side_effect=fake_run):
            yield

    def invoke(self, action: str, *extra: str, **kwargs: object) -> dict[str, object]:
        args = submit_pr.build_parser().parse_args(self.argv(action, *extra, **kwargs))
        handlers = {
            "preflight": submit_pr.preflight_command,
            "plan": submit_pr.plan_command,
            "apply": submit_pr.apply_command,
        }
        with self.fake_gh_context():
            return handlers[action](args, self.repo)

    def test_preflight_topology_and_protected_branch_rejections(self) -> None:
        refs_before = run(["git", "show-ref"], cwd=self.repo).stdout
        status_before = run(["git", "status", "--porcelain=v1"], cwd=self.repo).stdout
        fetch_head = self.repo / ".git" / "FETCH_HEAD"
        self.assertFalse(fetch_head.exists())

        payload = self.invoke("preflight", head_branch="feat/deterministic-pr-submission")
        self.assertEqual(payload["mode"], "preflight")
        self.assertEqual(payload["base"], "main")
        self.assertEqual(payload["default_branch"], "main")
        self.assertEqual(payload["current_branch"], "feat/deterministic-pr-submission")
        self.assertEqual(payload["status"], "passed")
        self.assertEqual(run(["git", "show-ref"], cwd=self.repo).stdout, refs_before)
        self.assertEqual(run(["git", "status", "--porcelain=v1"], cwd=self.repo).stdout, status_before)
        self.assertFalse(fetch_head.exists())

        run(["git", "remote", "add", "fork", "git@github.com:contrib/project.git"], cwd=self.repo)
        run(["git", "config", "remote.pushDefault", "fork"], cwd=self.repo)
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "head branch 'main'.*PR base 'main'"):
            self.invoke("preflight", head_branch="main")

        run(["git", "checkout", "main"], cwd=self.repo)
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "current branch 'main'.*PR base 'main'.*create and check out a new task branch"):
            self.invoke("preflight", head_branch="feat/new-task")
        self.assertEqual(run(["git", "branch", "--show-current"], cwd=self.repo).stdout.strip(), "main")
        self.assertFalse(fetch_head.exists())

        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["repos"]["acme/project"]["defaultBranchRef"] = {"name": "trunk"}
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        run(["git", "branch", "trunk", self.base_sha], cwd=self.repo)
        run(["git", "checkout", "trunk"], cwd=self.repo)
        with self.assertRaises(submit_pr.SubmitPRError) as ctx:
            self.invoke("preflight", "--base", "main", head_branch=None)
        self.assertIn("current branch 'trunk'", str(ctx.exception))
        self.assertIn("repository default 'trunk'", str(ctx.exception))
        self.assertNotIn("PR base 'main'", str(ctx.exception))

    def test_plan_detached_and_branch_validation_without_mutation(self) -> None:
        run(["git", "branch", "feat/previous-checkout", "HEAD"], cwd=self.repo)
        run(["git", "checkout", "feat/previous-checkout"], cwd=self.repo)
        run(["git", "checkout", "feat/deterministic-pr-submission"], cwd=self.repo)
        for requested, option in (("@{-1}", ()), ("main", ("--protected-branch", "main")), ("invalid..branch", ())):
            with self.subTest(requested=requested):
                refs_before = run(["git", "show-ref"], cwd=self.repo).stdout
                with self.assertRaises(submit_pr.SubmitPRError):
                    self.invoke("plan", "--head-branch", requested, *option, head_branch=None)
                self.assertEqual(run(["git", "show-ref"], cwd=self.repo).stdout, refs_before)

        run(["git", "checkout", "main"], cwd=self.repo)
        with self.assertRaises(submit_pr.SubmitPRError) as ctx:
            self.invoke("plan", head_branch="feat/new-task")
        self.assertIn("current branch 'main'", str(ctx.exception))
        self.assertNotIn("HEAD contains no commits", str(ctx.exception))

        base_tree = run(["git", "rev-parse", f"{self.base_sha}^{{tree}}"], cwd=self.repo).stdout.strip()
        divergent_sha = run(
            ["git", "commit-tree", base_tree, "-p", self.base_sha, "-m", "chore: occupy task branch"],
            cwd=self.repo,
        ).stdout.strip()
        run(["git", "branch", "feat/detached-submission", divergent_sha], cwd=self.repo)
        run(["git", "config", "branch.main.gh-merge-base", "obsolete"], cwd=self.repo)
        run(["git", "checkout", "--detach", self.head_sha], cwd=self.repo)
        refs_before = run(["git", "show-ref"], cwd=self.repo).stdout

        with self.assertRaisesRegex(submit_pr.SubmitPRError, "--head-branch is required when HEAD is detached"):
            self.invoke("plan", head_branch=None)

        suffixed = self.invoke("plan", head_branch="feat/detached-submission")
        self.assertEqual(suffixed["head_branch"], "feat/detached-submission-2")
        self.assertEqual(suffixed["planned_branch_action"], "would-create")

        fresh = self.invoke("plan", head_branch="feat/fresh-detached")
        self.assertIsNone(fresh["current_branch"])
        self.assertEqual(fresh["base"], "main")
        self.assertEqual(fresh["planned_branch_action"], "would-create")
        self.assertEqual(run(["git", "show-ref"], cwd=self.repo).stdout, refs_before)
        self.assertEqual(run(["git", "branch", "--show-current"], cwd=self.repo).stdout, "")

    def test_plan_topology_and_batched_commit_log_rules(self) -> None:
        run(["git", "remote", "add", "mirror", "git@github.com:acme/project.git"], cwd=self.repo)
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "--base-remote"):
            self.invoke("plan")
        resolved = self.invoke("plan", "--base-remote", "upstream")
        self.assertEqual(resolved["base_remote"], "upstream")

        (self.repo / "follow-up.txt").write_text("follow-up\n", encoding="utf-8")
        run(["git", "add", "follow-up.txt"], cwd=self.repo)
        run(
            [
                "git", "-c", "commit.gpgsign=false", "commit",
                "-m", "fix(cli): preserve multilingual PR evidence",
                "-m", "保留多语言提交正文。\n\nResolves #321",
            ],
            cwd=self.repo,
        )
        planned = self.invoke("plan", "--base-remote", "upstream")
        self.assertEqual(
            [c["subject"] for c in planned["commits"]],
            ["feat(cli): add deterministic PR submission", "fix(cli): preserve multilingual PR evidence"],
        )
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "auto-closing"):
            self.invoke("plan", "--base-remote", "upstream", "--issue-policy", "forbid")

        cfg_path = self.repo / ".git" / "config"
        cfg_path.write_bytes(
            cfg_path.read_bytes()
            + b'\n[branch "other"]\n\tremote = \xffbad\n'
            + b'[branch "feat/deterministic-pr-submission"]\n\tpushRemote = \xffbad\n\tpushRemote\n'
            + b'\tgh-merge-base = \xffbad\n\tgh-merge-base = main\n'
        )
        parsed_cfg = submit_pr.read_branch_config(self.repo, "feat/deterministic-pr-submission")
        self.assertIsNone(parsed_cfg["branch.feat/deterministic-pr-submission.pushremote"])
        self.assertEqual(parsed_cfg["branch.feat/deterministic-pr-submission.gh-merge-base"], "main")

    def test_apply_pre_write_safety_and_drift_guards(self) -> None:
        args = submit_pr.build_parser().parse_args(self.argv("apply"))
        with (
            patch.object(submit_pr, "require_clean_worktree"),
            patch.object(submit_pr, "check_github_auth"),
            patch.object(submit_pr, "resolve_repository_context", return_value=object()),
            patch.object(submit_pr, "branch_policy", side_effect=submit_pr.SubmitPRError("Missing git-commit naming dependency")),
            patch.object(submit_pr, "fetch_base") as fetch,
        ):
            with self.assertRaisesRegex(submit_pr.SubmitPRError, "Missing git-commit"):
                submit_pr.apply_command(args, self.repo)
            fetch.assert_not_called()

        run(["git", "checkout", "--detach", self.head_sha], cwd=self.repo)
        run(["git", "checkout", "main"], cwd=self.repo)
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "checkout changed"):
            submit_pr.ensure_local_branch(self.repo, None, "feat/local-branch-write", self.head_sha)
        self.assertIsNone(submit_pr.local_branch_sha(self.repo, "feat/local-branch-write"))

        refs_before = run(["git", "show-ref"], cwd=self.repo).stdout
        fetch_head = self.repo / ".git" / "FETCH_HEAD"
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "current branch 'main'"):
            self.invoke("apply", head_branch="feat/new-task")
        self.assertFalse(fetch_head.exists())
        self.assertEqual(run(["git", "show-ref"], cwd=self.repo).stdout, refs_before)
        self.assertNotIn("pr", json.loads(self.state_path.read_text(encoding="utf-8")))

        drifted_ctx = submit_pr.RepositoryContext(
            "acme/project", "upstream", "main", "acme/project", "upstream", "main", "feat/deterministic-pr-submission"
        )
        with (
            patch.object(submit_pr, "resolve_repository_context", return_value=drifted_ctx),
            patch.object(submit_pr, "fetch_base") as fetch,
        ):
            for mode in ("preflight", "plan", "apply"):
                with self.subTest(mode=mode), self.assertRaisesRegex(submit_pr.SubmitPRError, "checkout branch changed"):
                    self.invoke(mode, head_branch="feat/deterministic-pr-submission")
            fetch.assert_not_called()

    def test_media_urls_and_video_markdown_rejection(self) -> None:
        options = (
            "--issue", "#123 Tracks the upstream failure",
            "--related-pr", "https://github.com/acme/project/pull/124", "Temporary fix",
            "--related-pr", "https://github.com/acme/project/pull/125", "Introduced the workflow",
            "--issue-policy", "forbid", "--ui-change",
            "--screenshot", "Light", "https://github.com/user-attachments/assets/light",
            "--screenshot", "Dark", "https://github.com/user-attachments/assets/dark",
        )
        preview = self.invoke("plan", *options)
        body = preview["body"]
        self.assertIn("- #123 — Tracks the upstream failure", body)
        self.assertIn("- https://github.com/acme/project/pull/124 — Temporary fix", body)
        self.assertIn("![Light](<https://github.com/user-attachments/assets/light>)", body)
        self.assertFalse(preview["needs_screenshots"])
        for expected_action in ("created", "reused"):
            result = self.invoke("apply", *options)
            self.assertEqual(result["pr_action"], expected_action)
            self.assertEqual(result["pr_verification"]["status"], "passed")
        self.assertEqual(json.loads(self.state_path.read_text())["create_count"], 1)

        self.write_state()
        video_opts = (
            "--ui-change",
            "--video", "Window movement", "https://github.com/user-attachments/assets/recording",
            "--video", "External [recording]", "https://example.org/recording.mp4",
        )
        v_preview = self.invoke("plan", *video_opts)
        self.assertTrue(v_preview["body"].endswith(
            "## 验证附件 / Verification Media\n\nhttps://github.com/user-attachments/assets/recording\n\n"
            r"[External \[recording\]](<https://example.org/recording.mp4>)" "\n"
        ))
        v_apply = self.invoke("apply", *video_opts)
        self.assertEqual(v_apply["pr_verification"]["status"], "passed")
        self.assertFalse(v_apply["needs_media"])

        self.write_state()
        video = self.root / "movement.mov"
        video.write_bytes(b"recording fixture")
        state = json.loads(self.state_path.read_text())
        state["video_as_image"] = True
        self.state_path.write_text(json.dumps(state))
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "expected GitHub video attachment"):
            self.invoke("apply", "--video-file", "Motion", str(video))
        self.assertEqual(json.loads(self.state_path.read_text())["create_count"], 1)

        # Single-media local uploads (screenshot-only & video-only) + screenshot-file -> URL fast-forward
        attachment = "https://github.com/user-attachments/assets/uploaded-"
        shot = self.root / "final state.PNG"
        shot.write_bytes(b"screenshot fixture")
        for kind, flag, label, path, expected in (
            ("screenshot", "--screenshot-file", "Final [state]", shot, rf"![Final \[state\]]({attachment}1)"),
            ("video", "--video-file", "Window motion", video, f"{attachment}1"),
        ):
            with self.subTest(kind=kind):
                self.write_state()
                for action in ("created", "reused"):
                    res = self.invoke("apply", "--ui-change", flag, label, str(path))
                    self.assertEqual(res["pr_action"], action)
                    self.assertFalse(res["needs_media"])
                    if action == "reused" and kind == "video":
                        self.assertIn("reused_video_notice", res)
                    else:
                        self.assertNotIn("reused_video_notice", res)
                self.assertTrue(json.loads(self.state_path.read_text())["pr"]["body"].endswith(f"\n\n{expected}"))

        self.write_state()
        created = self.invoke("apply", "--ui-change", "--screenshot-file", "Initial", str(shot))
        (self.repo / "follow-up.txt").write_text("follow-up\n", encoding="utf-8")
        run(["git", "add", "follow-up.txt"], cwd=self.repo)
        run(["git", "-c", "commit.gpgsign=false", "commit", "-m", "fix(cli): update branch"], cwd=self.repo)
        self.head_sha = run(["git", "rev-parse", "HEAD"], cwd=self.repo).stdout.strip()
        reused = self.invoke("apply", "--ui-change", "--screenshot", "Initial", created["uploaded_media"][0]["url"])
        self.assertEqual((reused["push_action"], reused["pr_action"]), ("updated", "reused"))
        self.assertEqual(reused["pr_verification"]["head_sha"], self.head_sha)

    def test_legacy_receipt_crlf_readback_and_pre_push_rejections(self) -> None:
        pending = ("--ui-change",)
        ready = (*pending, "--screenshot", "Light", "https://github.com/user-attachments/assets/light")
        initial = self.invoke("apply", *pending)
        receipt_path = self.root / "apply-receipt.json"
        legacy = {k: v for k, v in initial.items() if k not in {"use_media_heading", "non_media_sha256", "needs_media"}}
        receipt_path.write_text(json.dumps(legacy), encoding="utf-8")
        verify = ("--apply-receipt", str(receipt_path), "--verify-pr", str(initial["pr_number"]), *ready)
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "body differs"):
            self.invoke("plan", *verify)

        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["pr"]["body"] = state["pr"]["body"].replace(
            submit_pr.UI_SCREENSHOT_NOTICE, "![Light](https://github.com/user-attachments/assets/light)"
        ).replace("\n", "\r\n")
        state["gh_calls"] = []
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        fetch_head = self.repo / ".git" / "FETCH_HEAD"
        fetch_before = fetch_head.stat().st_mtime_ns
        for _ in range(2):
            res = self.invoke("plan", *verify)
            self.assertEqual(res["pr_verification"]["status"], "passed")
        state_after = json.loads(self.state_path.read_text(encoding="utf-8"))
        self.assertEqual(state_after["pr"]["body"], state["pr"]["body"])
        self.assertEqual(fetch_head.stat().st_mtime_ns, fetch_before)
        self.assertEqual({tuple(c[:2]) for c in state_after["gh_calls"]}, {("pr", "view")})

        video_plan = self.invoke(
            "plan", "--apply-receipt", str(receipt_path), *ready,
            "--video", "Demo", "https://github.com/user-attachments/assets/demo",
        )
        self.assertIn("## 截图 / Screenshots\n", video_plan["body"])
        self.assertTrue(video_plan["body"].endswith("https://github.com/user-attachments/assets/demo\n"))

    def test_apply_pre_push_rejections(self) -> None:
        video = self.root / "demo.mp4"
        video.write_bytes(b"recording fixture")
        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["repos"]["acme/project"]["viewerPermission"] = "READ"
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "write access"):
            self.invoke("apply", "--video-file", "Demo", str(video))
        self.assertNotIn("refs/heads/feat/deterministic-pr-submission", run(["git", "--git-dir", str(self.base_remote), "show-ref"], cwd=self.root).stdout)

        self.write_state()
        empty = self.root / "empty.mp4"
        empty.write_bytes(b"")
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "empty"):
            self.invoke("apply", "--video-file", "Empty", str(empty))
        self.assertNotIn("refs/heads/feat/deterministic-pr-submission", run(["git", "--git-dir", str(self.base_remote), "show-ref"], cwd=self.root).stdout)

        run(["git", "remote", "set-url", "--add", "--push", "upstream", "git@github.com:acme/project.git"], cwd=self.repo)
        run(["git", "remote", "set-url", "--add", "--push", "upstream", "git@github.com:contrib/project.git"], cwd=self.repo)
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "multiple push URLs"):
            self.invoke("apply")
        self.assertNotIn("pr", json.loads(self.state_path.read_text(encoding="utf-8")))

        run(["git", "remote", "set-url", "--delete", "--push", "upstream", "git@github.com:contrib/project.git"], cwd=self.repo)
        (self.repo / "feature.txt").write_text("dirty\n", encoding="utf-8")
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "clean working tree"):
            self.invoke("apply")

    def test_existing_pr_mismatch_stops_without_overwrite(self) -> None:
        self.invoke("apply")
        state_before = json.loads(self.state_path.read_text(encoding="utf-8"))
        with self.assertRaises(submit_pr.SubmitPRError) as ctx:
            self.invoke(
                "apply",
                title="perf(git-workflow): 优化技能执行编排",
                context="现有流程包含不必要的模型往返。",
                changes="减少可预测 Git 工作流中的模型往返。",
                verification="- 已通过针对性行为测试。",
            )
        self.assertIn("title: expected", str(ctx.exception))
        self.assertIn("body differs", str(ctx.exception))
        self.assertEqual(json.loads(self.state_path.read_text(encoding="utf-8"))["pr"], state_before["pr"])

        state_before["pr"]["body"] = (
            "## 变更说明 / Summary\n\nLegacy summary\n\n"
            "## 关联 Issue / Linked Issues\n\n"
            "## 验证 / Verification\n\n- Legacy verification\n\n"
            "## 截图 / Screenshots\n\nN/A\n"
        )
        self.state_path.write_text(json.dumps(state_before), encoding="utf-8")
        with self.assertRaisesRegex(submit_pr.SubmitPRError, "body differs"):
            self.invoke("apply")
        self.assertEqual(json.loads(self.state_path.read_text(encoding="utf-8"))["pr"], state_before["pr"])


class SubprocessE2ETests(SeededRepoMixin, unittest.TestCase):
    def test_plan_read_only_ignores_repo_templates_and_legacy_flags(self) -> None:
        template_dir = self.repo / ".github" / "PULL_REQUEST_TEMPLATE"
        template_dir.mkdir(parents=True)
        (self.repo / ".github" / "PULL_REQUEST_TEMPLATE.md").write_text("## 变更摘要\n\n仓库旧摘要\n", encoding="utf-8")
        (template_dir / "maintenance.md").write_text("## Maintainer Checklist\n\n- [ ] Legacy marker\n", encoding="utf-8")
        refs_before = run(["git", "show-ref"], cwd=self.repo).stdout
        status_before = run(["git", "status", "--porcelain=v1"], cwd=self.repo).stdout
        fetch_head = self.repo / ".git" / "FETCH_HEAD"

        payload = json.loads(run(self.command("plan", "--ui-change"), cwd=self.repo, env=self.environment()).stdout)
        self.assertEqual(payload["repository"], "acme/project")
        self.assertEqual(payload["base_remote"], "upstream")
        self.assertEqual(payload["planned_branch_action"], "current")
        self.assertTrue(payload["needs_screenshots"])
        self.assertEqual([l for l in payload["body"].splitlines() if l.startswith("## ")], EXPECTED_HEADINGS)
        for marker in ("变更摘要", "仓库旧摘要", "Legacy marker"):
            self.assertNotIn(marker, payload["body"])
        self.assertEqual(run(["git", "show-ref"], cwd=self.repo).stdout, refs_before)
        self.assertEqual(run(["git", "status", "--porcelain=v1"], cwd=self.repo).stdout, status_before)
        self.assertFalse(fetch_head.exists())
        self.assertFalse((self.repo / ".tmp" / "submit-pr").exists())

        for option, value in (("--summary", "s"), ("--template", "t"), ("--extra-body-file", "e.md")):
            with self.subTest(option=option):
                res = subprocess.run(
                    self.command("plan", option, value),
                    cwd=self.repo, env=self.environment(), check=False, capture_output=True, text=True,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("unrecognized arguments", res.stderr)

    def test_apply_same_repo_reuses_and_fast_forwards(self) -> None:
        env = self.environment()
        first = json.loads(run(self.command("apply"), cwd=self.repo, env=env).stdout)
        self.assertEqual(first["push_action"], "created")
        self.assertEqual(first["pr_action"], "created")
        self.assertEqual(first["pr_verification"]["head_sha"], self.head_sha)
        self.assertEqual(
            run(["git", "--git-dir", str(self.base_remote), "rev-parse", "refs/heads/main"], cwd=self.root).stdout.strip(),
            self.base_sha,
        )
        self.assertTrue(
            {"worktree_check", "github_auth", "topology", "fetch_base", "plan_revalidation",
             "existing_pr_lookup", "local_branch", "push", "pr_create", "final_pr_verification"}
            .issubset(first["timings_ms"])
        )

        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["gh_calls"] = []
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        second = json.loads(run(self.command("apply"), cwd=self.repo, env=env).stdout)
        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        self.assertEqual(second["pr_action"], "reused")
        self.assertEqual(state["create_count"], 1)
        self.assertEqual(sum(call[:2] == ["pr", "view"] for call in state["gh_calls"]), 1)

        (self.repo / "follow-up.txt").write_text("follow-up\n", encoding="utf-8")
        run(["git", "add", "follow-up.txt"], cwd=self.repo)
        run(["git", "-c", "commit.gpgsign=false", "commit", "-m", "fix(cli): refine PR submission"], cwd=self.repo)
        self.head_sha = run(["git", "rev-parse", "HEAD"], cwd=self.repo).stdout.strip()
        third = json.loads(run(self.command("apply"), cwd=self.repo, env=self.environment()).stdout)
        self.assertEqual(third["push_action"], "updated")
        self.assertEqual(third["pr_action"], "reused")
        remote_head = run(
            ["git", "--git-dir", str(self.base_remote), "rev-parse", "refs/heads/feat/deterministic-pr-submission"],
            cwd=self.root,
        ).stdout.strip()
        self.assertEqual(remote_head, self.head_sha)

    def test_apply_discovers_fork_push_remote_and_reuses_via_rest(self) -> None:
        run(["git", "remote", "add", "fork", "git@github.com:contrib/project.git"], cwd=self.repo)
        run(["git", "config", "remote.pushDefault", "fork"], cwd=self.repo)
        payload = json.loads(run(self.command("apply"), cwd=self.repo, env=self.environment()).stdout)
        self.assertEqual(payload["head_repository"], "contrib/project")
        self.assertTrue(payload["is_cross_repository"])
        remote_head = run(
            ["git", "--git-dir", str(self.fork_remote), "rev-parse", "refs/heads/feat/deterministic-pr-submission"],
            cwd=self.root,
        ).stdout.strip()
        self.assertEqual(remote_head, self.head_sha)

        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["gh_calls"] = []
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        reused = json.loads(run(self.command("apply"), cwd=self.repo, env=self.environment()).stdout)
        state_after = json.loads(self.state_path.read_text(encoding="utf-8"))
        self.assertEqual(reused["pr_action"], "reused")
        self.assertEqual(state_after["create_count"], 1)
        self.assertEqual(
            [tuple(call[:2]) for call in state_after["gh_calls"] if tuple(call[:2]) in {("api", "-X"), ("pr", "view")}],
            [("api", "-X"), ("pr", "view"), ("pr", "view")],
        )

    def test_detached_apply_creates_and_reuses_branch_without_attaching(self) -> None:
        run(["git", "checkout", "--detach", self.head_sha], cwd=self.repo)
        first = json.loads(
            run(self.command("apply", head_branch="feat/detached-submission"), cwd=self.repo, env=self.environment()).stdout
        )
        self.assertEqual((first["branch_action"], first["push_action"], first["pr_action"]), ("created", "created", "created"))
        self.assertEqual(run(["git", "branch", "--show-current"], cwd=self.repo).stdout, "")
        self.assertEqual(
            run(["git", "rev-parse", "refs/heads/feat/detached-submission"], cwd=self.repo).stdout.strip(),
            self.head_sha,
        )
        repeated = json.loads(
            run(self.command("apply", head_branch="feat/detached-submission"), cwd=self.repo, env=self.environment()).stdout
        )
        self.assertEqual((repeated["branch_action"], repeated["push_action"], repeated["pr_action"]), ("reused", "reused", "reused"))
        self.assertEqual(run(["git", "branch", "--show-current"], cwd=self.repo).stdout, "")

    def test_mixed_media_partial_upload_receipt_and_error_exit(self) -> None:
        screenshot = self.root / "final state.PNG"
        screenshot.write_bytes(b"screenshot fixture")
        video = self.root / "window motion.MP4"
        video.write_bytes(b"recording fixture")
        attachment = "https://github.com/user-attachments/assets/uploaded-"
        env = self.environment()
        options = ("--ui-change", "--video-file", "Window motion", str(video), "--screenshot-file", "Final [state]", str(screenshot))
        plan = json.loads(run(self.command("plan", *options), cwd=self.repo, env=env).stdout)
        self.assertEqual([item["kind"] for item in plan["pending_media"]], ["video", "screenshot"])
        self.assertNotIn(str(self.root), plan["body"])
        for action in ("created", "reused"):
            result = json.loads(run(self.command("apply", *options), cwd=self.repo, env=env).stdout)
            self.assertEqual(result["pr_action"], action)
            self.assertEqual(result["pr_verification"]["status"], "passed")
            self.assertEqual(result["missing_media"], [])
            self.assertEqual(result["missing_screenshots"], [])
            self.assertFalse(result["needs_media"])
            if action == "reused":
                self.assertIn("reused_video_notice", result)
            else:
                self.assertNotIn("reused_video_notice", result)
            self.assertEqual(result["uploaded_screenshots"], [{"label": "Final [state]", "url": f"{attachment}2"}])
        self.assertTrue(json.loads(self.state_path.read_text())["pr"]["body"].endswith(f"\n\n{attachment}1\n\n" rf"![Final \[state\]]({attachment}2)"))
        media_receipt = self.root / "media-receipt.json"
        media_receipt.write_text(json.dumps(result), encoding="utf-8")
        verify_media = ["--apply-receipt", str(media_receipt), "--verify-pr", str(result["pr_number"]), "--ui-change"]
        for item in result["uploaded_media"]:
            verify_media.extend((f"--{item['kind']}", item["label"], item["url"]))
        self.assertEqual(json.loads(run(self.command("plan", *verify_media), cwd=self.repo, env=env).stdout)["pr_verification"], result["pr_verification"])

        # Partial mixed upload recovery + final verification failure CLI exit contract
        self.write_state()
        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["attachment_limit"] = 1
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        pending = ("--ui-change", "--media-incomplete")
        source = ("--screenshot", "Before", "https://github.com/user-attachments/assets/before")
        files = ("--video-file", "Motion", str(video), "--screenshot-file", "After", str(screenshot))
        partial = json.loads(run(self.command("apply", *pending, *source, *files), cwd=self.repo, env=env).stdout)
        url = f"{attachment}1"
        self.assertEqual(partial["uploaded_media"], [{"kind": "video", "label": "Motion", "url": url}])
        self.assertEqual(partial["missing_media"], [{"kind": "screenshot", "label": "After"}])
        self.assertEqual(partial["missing_screenshots"], ["After"])
        self.assertIn("simulated attachment upload failure", partial["attachment_warning"])

        retry = json.loads(run(self.command("apply", *pending, *source, *files), cwd=self.repo, env=env).stdout)
        self.assertEqual(retry["pr_action"], "reused")
        self.assertEqual(retry["uploaded_media"], partial["uploaded_media"])

        receipt_path = self.root / "apply-receipt.json"
        receipt_path.write_text(json.dumps(partial), encoding="utf-8")
        receipt = ("--apply-receipt", str(receipt_path))
        verify = (*receipt, "--verify-pr", str(partial["pr_number"]))
        run(self.command("plan", *verify, *pending, *source, "--video", "Motion", url), cwd=self.repo, env=env)

        ready = ("--ui-change", *source, "--video", "Motion", url, "--screenshot", "After", "https://github.com/user-attachments/assets/after")
        changed_context = subprocess.run(self.command("plan", *receipt, *ready, context="Changed existing body"), cwd=self.repo, env=env, capture_output=True, text=True)
        self.assertNotEqual(changed_context.returncode, 0)
        self.assertIn("non-media PR body differs", changed_context.stderr)

        repaired = json.loads(run(self.command("plan", *receipt, *ready), cwd=self.repo, env=env).stdout)
        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["pr"]["body"] = repaired["body"]
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        final = json.loads(run(self.command("plan", *verify, *ready), cwd=self.repo, env=env).stdout)
        self.assertEqual(final["pr_verification"]["status"], "passed")
        self.assertFalse(final["needs_media"])

        state["pr"]["body"] += "\nConcurrent edit"
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        drift = subprocess.run(self.command("plan", *verify, *ready), cwd=self.repo, env=env, capture_output=True, text=True)
        self.assertNotEqual(drift.returncode, 0)
        self.assertIn("body differs", drift.stderr)

        self.write_state()
        state = json.loads(self.state_path.read_text(encoding="utf-8"))
        state["corrupt_final_view"] = True
        self.state_path.write_text(json.dumps(state), encoding="utf-8")
        corrupt = subprocess.run(self.command("apply", *ready), cwd=self.repo, env=env, check=False, capture_output=True, text=True)
        self.assertNotEqual(corrupt.returncode, 0)
        self.assertEqual(corrupt.stdout, "")
        self.assertIn("headRefOid", corrupt.stderr)


def tearDownModule() -> None:
    if SeededRepoMixin._shared_seed is not None:
        SeededRepoMixin._shared_seed["temp"].cleanup()
        SeededRepoMixin._shared_seed = None


if __name__ == "__main__":
    unittest.main()

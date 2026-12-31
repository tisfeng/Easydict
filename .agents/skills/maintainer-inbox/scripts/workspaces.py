"""Disposable Git worktrees created by the inbox. Never adopt a path from a task."""
from pathlib import Path
import os
import sqlite3
import subprocess
import tomllib

import inbox as core


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", *args],
                                   text=True, timeout=60, stderr=subprocess.PIPE).strip()


REPO = Path(__file__).resolve().parents[4]


def create(db, item, number, branch, thread, token):
    source = item["headRefOid"] if item["kind"] == "pullRequest" else "refs/heads/dev"
    sha = git(REPO, "rev-parse", "--verify", "--end-of-options", source + "^{commit}")
    tree = core.ROOT / "worktrees" / token
    tree.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if tree.parent.is_symlink() or tree.exists():
        raise ValueError("Expected a fresh private worktree")
    options = ["-b", branch] if branch else ["--detach"]
    git(REPO, "worktree", "add", *options, str(tree), sha)
    record = dict(number=number, worktree=str(tree), branch=branch or "HEAD", source=sha, thread=thread,
                  gitdir=git(tree, "rev-parse", "--absolute-git-dir"))
    core.kv_put(db, "workspace:" + token, record)
    return record


def release(db, task, published=None):
    token = task.get("workspace")
    if not token:
        return
    key = "workspace:" + token
    record = core.kv_get(db, key)
    record.update(released=core.now_iso(), published=published)
    core.kv_put(db, key, record)
    task["cleanup"] = cleanup(db, token)
    if "blocked" not in task["cleanup"]:
        task.pop("worktree", None)
        task.pop("workspace", None)


def resume(db, task):
    token = task.get("workspace")
    if token:
        key = "workspace:" + token
        record = core.kv_get(db, key)
        if not record or record["worktree"] != task.get("worktree") or record["thread"] != task.get("thread"):
            raise ValueError("Verify prior workspace before resuming")
        record.pop("released", None)
        record.pop("blocked", None)
        core.kv_put(db, key, record)


def check_bindings(tree, thread):
    """Include paused schedules and resolve indirect bindings. Unknown means retain."""
    home = Path.home() / ".codex"
    schedules = home / "automations"
    if not schedules.is_dir():
        raise ValueError("Automation inventory unavailable")
    with sqlite3.connect((home / "state_5.sqlite").as_uri() + "?mode=ro", uri=True) as state:
        for folder in schedules.iterdir():
            if not folder.is_dir():
                continue
            task = tomllib.loads((folder / "automation.toml").read_text())
            if str(tree) in task.get("prompt", ""):
                raise ValueError("Scheduled workspace in automation prompt")
            paths = list(task.get("cwds") or [])
            target = task.get("target_thread_id")
            if target:
                row = state.execute("SELECT cwd FROM threads WHERE id=?", (target,)).fetchone()
                if not row or not row[0] or target == thread:
                    raise ValueError("Bound or unknown scheduled thread")
                paths.append(row[0])
            if not paths or any(not Path(p).is_absolute() or Path(p).resolve().is_relative_to(tree) for p in paths):
                raise ValueError("Bound or unknown scheduled workspace")


def remove(repo, token, record):
    tree = core.ROOT / "worktrees" / token
    if (tree != Path(record["worktree"]) or tree.resolve() != tree or not tree.is_dir()
            or not (tree / ".git").is_file() or git(tree, "rev-parse", "--show-toplevel") != str(tree)):
        raise ValueError("Workspace identity changed")
    gitdir = Path(git(tree, "rev-parse", "--absolute-git-dir"))
    common = Path(git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir"))
    if (str(gitdir) != record["gitdir"] or gitdir.name != token or gitdir.parent != common / "worktrees"
            or (gitdir / "locked").exists()):
        raise ValueError("Locked or replaced worktree")
    check_bindings(tree, record.get("thread"))
    branch = git(tree, "branch", "--show-current")
    head = git(tree, "rev-parse", "HEAD")
    if ((branch or "HEAD") != record["branch"] or branch in ("main", "dev", "master")
            or git(tree, "status", "--porcelain", "--ignored", "--untracked-files=normal")
            or any((gitdir / marker).exists() for marker in
                   ("index.lock", "MERGE_HEAD", "rebase-apply", "rebase-merge", "CHERRY_PICK_HEAD", "sequencer"))):
        raise ValueError("Changed branch, unfinished operation or unsaved files")
    # Local integration, the original checkout or a verified published PR is recoverable.
    if head != record["source"] and head != record.get("published"):
        git(repo, "merge-base", "--is-ancestor", head, "refs/heads/dev")
    files = subprocess.check_output(["/usr/sbin/lsof", "-nP", "-Fn", "-u", str(os.getuid())],
                                    text=True, timeout=15, stderr=subprocess.PIPE)
    if any(line == f"n{tree}" or line.startswith(f"n{tree}/") for line in files.splitlines()):
        raise ValueError("Workspace in use")
    size = int(subprocess.check_output(["du", "-sk", str(tree)], text=True, timeout=30).split()[0])
    if (head != git(tree, "rev-parse", "HEAD") or branch != git(tree, "branch", "--show-current")
            or (gitdir / "locked").exists()):
        raise ValueError("Workspace changed during cleanup")
    if branch:
        git(tree, "switch", "--detach", head)
        git(tree, "branch", "-d", "--", branch)
    git(repo, "worktree", "remove", str(tree))
    return dict(number=record["number"], branch=branch, kib=size, at=core.now_iso())


def cleanup(db, token):
    key = "workspace:" + token
    record = core.kv_get(db, key)
    if not record or not record.get("released") or record["number"] in core.active_tasks(db):
        raise ValueError("Expected a released inbox workspace")
    for n in core.active_tasks(db):
        if core.current_task(db, n).get("worktree") == record["worktree"]:
            raise ValueError("Workspace reserved again")
    try:
        receipt = remove(REPO, token, record)
    except (ValueError, OSError, sqlite3.Error, subprocess.SubprocessError) as error:
        record["blocked"] = str(error) if isinstance(error, ValueError) else type(error).__name__
        core.kv_put(db, key, record)
        return record
    db.execute("DELETE FROM kv WHERE key=?", (key,))
    for prefix in ("task:", "prDevelopment:"):
        binding = prefix + str(record["number"])
        task = core.kv_get(db, binding, {})
        if task.get("workspace") == token:
            task.pop("worktree", None)
            task.pop("workspace")
            core.kv_put(db, binding, dict(task, cleanup=receipt))
    core.kv_put(db, "reclaimed:" + token, receipt)
    return receipt

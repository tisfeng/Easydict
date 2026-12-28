"""Standard Git merge validation, branch protection, and CAS push for PR conflict resolution."""
from pathlib import Path
import re
import subprocess
import tempfile

import inbox as core

CONFLICT_MARKER = re.compile(rb"^(?:<{7}|>{7}|={7}|\|{7})", re.M)
UNSAFE_PREFIXES = (".github/", ".agents/")


def git(*args, **kwargs):
    return subprocess.run(["git", "--no-replace-objects", *args], capture_output=True,
                          timeout=120, check=True, **kwargs).stdout


def automatic_merge(head, base):
    """Run an in-memory 3-way merge without touching the checkout or index."""
    try:
        result = git("-c", "merge.directoryRenames=true", "merge-tree", "--write-tree",
                     "--name-only", "--no-messages", "-z", head, base)
    except subprocess.CalledProcessError as exc:
        if exc.returncode != 1 or not exc.stdout.endswith(b"\0"):
            raise
        _, *paths = exc.stdout[:-1].decode().split("\0")
        if not paths:
            raise ValueError("Missing conflict paths")
        return None, paths
    if not re.fullmatch(rb"[0-9a-f]{40}\x00", result):
        raise ValueError("Unexpected automatic merge output")
    return result[:40].decode(), []


def _check_safe_paths(base, tree):
    changed = git("diff-tree", "--no-renames", "-r", "-z", base, tree).split(b"\0")
    if len(changed) < 3:
        raise ValueError("Merge drops the entire PR")
    for _meta, name in zip(changed[::2], changed[1::2]):
        path = name.decode()
        if path.startswith(UNSAFE_PREFIXES) or "/." in path or path.startswith("."):
            raise ValueError(f"Unsafe path in merge: {path}")
    return changed


def validate(head, base, tree, manual=None, *, port_paths=None, mechanical=False):
    """Verify a reviewed merge tree is clean, conflict-free, and safe to publish."""
    if manual not in (None, "automatic", "catalog"):
        raise ValueError("Unknown manual resolution")
    if not re.fullmatch("[a-f0-9]{40}", tree) or git("cat-file", "-t", tree) != b"tree\n":
        raise ValueError("Expected the reviewed tree SHA")
    ancestor = git("merge-base", "--all", head, base).decode().strip()
    if not re.fullmatch("[a-f0-9]{40}", ancestor):
        raise ValueError("Ambiguous merge base")
    changed = _check_safe_paths(base, tree)
    exact, paths = automatic_merge(head, base)
    if exact:
        if tree != exact:
            raise ValueError("Expected exact automatic merge")
        try:
            git("diff", "--check", "--no-ext-diff", base, tree)
        except subprocess.CalledProcessError as exc:
            if exc.returncode != 2 or not exc.stdout:
                raise
            raise ValueError("Automatic diff check failed: " + exc.stdout.decode(errors="replace").splitlines()[0][:240]) from exc
        return dict(tree=tree, conflicts=[], migrations=[], contextual=[], resolution="automatic")
    if manual == "automatic":
        raise ValueError("Local merge requires conflict resolution")
    if mechanical:
        raise ValueError("Mechanical-only merge requires an exact automatic merge")
    needs_port = any(
        path.endswith(".pbxproj") or not git("--literal-pathspecs", "ls-tree", base, "--", path)
        for path in paths
    )
    if needs_port and (not isinstance(port_paths, (list, tuple)) or not port_paths):
        raise ValueError("Conflict requires porting evidence (portPaths)")
    if port_paths is not None:
        changed_paths = {name.decode() for name in changed[1::2]}
        if (not isinstance(port_paths, (list, tuple)) or not port_paths
                or not all(isinstance(p, str) and p and p in changed_paths for p in port_paths)):
            raise ValueError("portPaths must reference changed files in the merge candidate")
    for meta, name in zip(changed[::2], changed[1::2]):
        path = name.decode()
        if not meta.endswith(b" D"):
            blob = git("cat-file", "blob", f"{tree}:{path}")
            if CONFLICT_MARKER.search(blob):
                raise ValueError(f"Unresolved conflict markers in {path}")
    try:
        git("diff", "--check", "--no-ext-diff", base, tree)
    except subprocess.CalledProcessError as exc:
        if exc.returncode != 2 or not exc.stdout:
            raise
        raise ValueError("Merge diff check failed: " + exc.stdout.decode(errors="replace").splitlines()[0][:240]) from exc
    result = dict(tree=tree, conflicts=paths, migrations=[], contextual=[])
    if port_paths is not None:
        result["portPaths"] = list(port_paths)
    if manual:
        result["manualResolution"] = manual
    return result


def destination(pr):
    """Protect default/main/dev branches from accidental automated pushes."""
    repo = (pr.get("headRepository") or {}).get("nameWithOwner") or ""
    branch = pr["headRefName"]
    default = ((pr.get("headRepository") or {}).get("defaultBranchRef") or {}).get("name")
    if (not re.fullmatch(r"[\w-]+/[\w.-]+", repo, re.ASCII)
            or repo.split("/")[1] in (".", "..")
            or (repo.lower() == core.REPO.lower()) != (pr["isCrossRepository"] is False)
            or not default or branch == default
            or branch.lower() in ("main", "master", "dev")):
        raise ValueError("Unsafe source branch")
    git("check-ref-format", "refs/heads/" + branch)
    return dict(repository=repo, branch=branch)


def merge_workspace():
    return dict(worktree=str(Path(git("rev-parse", "--show-toplevel").decode().strip()).resolve()),
                gitDir=str(Path(git("rev-parse", "--absolute-git-dir").decode().strip()).resolve()))


def finalize_merge(record):
    """Advance only the reviewed local ref. Never replace files or discard the index."""
    if record.get("workspace") != merge_workspace():
        raise ValueError("Original merge workspace required")
    branch = "refs/heads/" + record["branch"]
    old, base, new = record["head"], record["base"], record["commit"]
    if (record["status"] != "updated" or record.get("newHead") != new
            or record.get("mergeable") != "MERGEABLE" or record.get("parents") != [old, base]
            or git("show", "-s", "--format=%T %P", new).decode().split() != [record["tree"], old, base]):
        raise ValueError("Unverified merge commit")
    if git("symbolic-ref", "HEAD").decode().strip() != branch:
        raise ValueError("Branch changed")
    head = git("rev-parse", "HEAD").decode().strip()
    directory = Path(record["workspace"]["gitDir"])
    merge = directory / "MERGE_HEAD"
    if (head not in (old, new) or any((directory / name).exists() for name in (
            "MERGE_AUTOSTASH", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "rebase-merge", "sequencer"))
            or (merge.exists() and merge.read_text().split() != [base])):
        raise ValueError("Unexpected checkout or operation")
    if (git("write-tree").decode().strip() != record["tree"]
            or git("diff-files", "--name-only", "-z")
            or git("ls-files", "--others", "--exclude-standard", "-z")):
        raise ValueError("Local work changed")
    if head != new:
        git("-c", "core.hooksPath=/dev/null", "update-ref", branch, new, old)
    if merge.exists():
        git("-c", "core.hooksPath=/dev/null", "merge", "--quit")
    if (git("rev-parse", "HEAD").decode().strip() != new or merge.exists()
            or git("status", "--porcelain", "--untracked-files=all")):
        raise ValueError("Check local merge state")


class Rejected(Exception):
    """The push was definitely not applied."""


def publish(record):
    """Check the server-advertised old SHA via pre-push CAS hook before pushing."""
    ref = "refs/heads/" + record["branch"]
    url = "git@github.com:" + record["repository"] + ".git"
    try:
        directory = tempfile.TemporaryDirectory()
    except OSError as exc:
        raise Rejected(str(exc)) from exc
    with directory as hooks:
        try:
            hook = Path(hooks) / "pre-push"
            started = Path(hooks) / "pre-push.ready"
            hook.write_text('#!/bin/sh\nread -r local sha remote old || exit 1\n'
                            f'test "$old" = "{record["head"]}" || exit 1\n'
                            'if read -r extra; then exit 1; fi\n: > "$0.ready" || exit 1\nexit 0\n')
            hook.chmod(0o700)
        except OSError as exc:
            raise Rejected(str(exc)) from exc
        try:
            git("-c", "core.hooksPath=" + hooks, "push", "--porcelain", "--no-follow-tags",
                "--recurse-submodules=no", url, record["commit"] + ":" + ref)
        except subprocess.CalledProcessError as exc:
            if not started.exists() or re.search(rb"^!\t[^\t]+\t\[(?:remote )?rejected\]", exc.stdout, re.M):
                raise Rejected(exc.stderr.decode(errors="replace")[-500:]) from exc
            raise

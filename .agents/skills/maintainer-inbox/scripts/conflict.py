"""Validate a reviewed merge tree in an isolated Git repository before publishing."""
import difflib
from pathlib import Path
import re
import subprocess
import tempfile

import inbox as core


def git(*args, **kwargs):
    return subprocess.run(["git", "--no-replace-objects", *args], capture_output=True,
                          timeout=120, check=True, **kwargs).stdout


def check_additions(merged, resolved):
    # diff3 with an empty ancestor means both sides inserted at the same position.
    parts = re.split(rb"^<<<<<<< [^\n]+\n(.*?)^\|{7} [^\n]+\n=======\n(.*?)^>>>>>>> [^\n]+\n",
                     merged, flags=re.M | re.S)
    if len(parts) == 1 or re.search(rb"^(?:<{7}|>{7}|={7}|\|{7})", resolved, re.M):
        raise ValueError("Not a clean insertion conflict")
    remaining = resolved
    for i in range(0, len(parts) - 1, 3):
        prefix, left, right = parts[i:i + 3]
        if not left.strip() or not right.strip():
            raise ValueError("Empty side")
        for candidate in (prefix + left + right, prefix + right + left):
            if remaining.startswith(candidate):
                remaining = remaining[len(candidate):]
                break
        else:
            raise ValueError("Resolution must preserve both additions verbatim")
    if remaining != parts[-1]:
        raise ValueError("Unexpected edits outside conflict")


def replacements(before, after):
    a, b = before.splitlines(True), after.splitlines(True)
    for tag, i, j, k, l in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if tag != "equal":
            yield a[i:j], b[k:l]


def validate(head, base, tree):
    if not re.fullmatch("[a-f0-9]{40}", tree) or git("cat-file", "-t", tree) != b"tree\n":
        raise ValueError("Expected the reviewed tree SHA")
    ancestor = git("merge-base", "--all", head, base).decode().strip()
    if not re.fullmatch("[a-f0-9]{40}", ancestor):
        raise ValueError("Ambiguous merge base")
    try:
        git("-c", "merge.conflictStyle=diff3", "merge-tree", "--write-tree",
            "--name-only", "--no-messages", "-z", head, base)
    except subprocess.CalledProcessError as exc:
        if exc.returncode != 1 or not exc.stdout.endswith(b"\0"):
            raise
        auto, *paths = exc.stdout[:-1].decode().split("\0")
    else:
        raise ValueError("No conflict; use native Update branch")
    if not paths or not re.fullmatch("[a-f0-9]{40}", auto):
        raise ValueError("Missing conflict paths")
    changed = git("diff-tree", "--no-renames", "-r", "-z", auto, tree).split(b"\0")
    migrations = []
    for meta, name in zip(changed[::2], changed[1::2]):
        path = name.decode()
        if (not meta.startswith(b":100644 100644 ") or not meta.endswith(b" M")
                or not path.endswith((".h", ".m", ".swift", ".md", ".strings", ".xcstrings"))
                or not path.startswith(("Easydict/", "EasydictTests/", "docs/user-docs/", "README"))
                or "/." in path):
            raise ValueError(f"Unsupported resolution: {path}")
        for rev in (ancestor, head, base):
            if not git("--literal-pathspecs", "ls-tree", rev, "--", path).startswith(b"100644 blob "):
                raise ValueError(f"Expected an existing regular file: {path}")
        before, after = (git("cat-file", "blob", f"{rev}:{path}") for rev in (auto, tree))
        if path in paths:
            check_additions(before, after)
            continue
        # Permit one exact same-file API migration already made by dev.
        changes = list(replacements(before, after))
        old, new = (git("cat-file", "blob", f"{rev}:{path}") for rev in (ancestor, base))
        if (migrations or len(changes) != 1 or any(len(side) != 1 for side in changes[0])
                or not path.endswith((".swift", ".m"))
                or not all(re.fullmatch(rb"\s*\w+\.\w+\([^;{}]*\);?\s*", side[0]) for side in changes[0])
                or changes[0] not in replacements(old, new)
                or changes[0][0][0] in new.splitlines(True)):
            raise ValueError(f"Unrelated edit: {path}")
        migrations.append(path)
    if not set(paths).issubset({name.decode() for name in changed[1::2]}):
        raise ValueError("Unresolved file")
    git("diff", "--check", "--no-ext-diff", base, tree)
    return dict(tree=tree, conflicts=paths, migrations=migrations)


def destination(pr):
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


class Rejected(Exception):
    """The push was definitely not applied."""


def publish(record):
    # Check the server-advertised old SHA even for deletion or rewind races.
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

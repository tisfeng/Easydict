#!/usr/bin/env python3
"""Collect compact, read-only Git facts for worktree integration."""

from __future__ import annotations

import argparse
import functools
import json
import os
from pathlib import Path
import subprocess
import sys
from typing import Any


class InspectionError(RuntimeError):
    """Raised when Git facts cannot be collected safely."""


@functools.lru_cache(maxsize=1)
def branch_policy() -> dict[str, Any]:
    path = Path(__file__).resolve().parents[2] / "git-commit" / "scripts" / "branch_name.py"
    if not path.is_file():
        raise InspectionError("Missing git-commit naming dependency; install git-commit beside this skill")
    ns: dict[str, Any] = {"__file__": str(path), "__name__": "shared_branch_naming"}
    # Compile/exec directly so sibling skill directories never gain __pycache__.
    exec(compile(path.read_bytes(), str(path), "exec"), ns)
    return ns


def git(repo: Path, *args: str, allowed: tuple[int, ...] = (0,), timeout: int = 30) -> bytes:
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", LC_ALL="C")
    try:
        res = subprocess.run(
            ["git", "--no-pager", "-c", "core.fsmonitor=false", "-C", os.fspath(repo), *args],
            check=False, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired) as err:
        raise InspectionError(f"cannot run git {args[0]}: {err}") from err
    if res.returncode not in allowed:
        detail = os.fsdecode(res.stderr).strip()
        raise InspectionError(f"git {args[0]} failed with {res.returncode}: {detail or 'no diagnostic'}")
    return res.stdout


def text(repo: Path, *args: str, **kwargs: Any) -> str:
    return os.fsdecode(git(repo, *args, **kwargs))


def branch_ref(name: str) -> str:
    try:
        branch_policy()["validate_literal"](name)
    except (ValueError, OSError) as err:
        raise InspectionError(f"invalid branch name {name!r}: {err}") from err
    return f"refs/heads/{name}"


def status_records(repo: Path) -> list[dict[str, str]]:
    fields = text(repo, "status", "--porcelain=v1", "-z", "--untracked-files=all").split("\0")
    records: list[dict[str, str]] = []
    idx = 0
    while idx < len(fields):
        field = fields[idx]
        idx += 1
        if not field:
            continue
        if len(field) < 3:
            raise InspectionError("git status returned a malformed porcelain record")
        rec = {"index": field[0], "worktree": field[1], "path": field[3:]}
        if field[0] in "RC" or field[1] in "RC":
            if idx >= len(fields) or not fields[idx]:
                raise InspectionError("git status omitted a rename or copy source path")
            rec["original_path"] = fields[idx]
            idx += 1
        records.append(rec)
    return records


def checkout(repo: Path) -> dict[str, Any]:
    lines = text(repo, "rev-parse", "--show-toplevel", "--absolute-git-dir", "HEAD").splitlines()
    if len(lines) < 3:
        raise InspectionError("git rev-parse did not return root, git-dir, and HEAD")
    root, git_dir = Path(lines[0]), Path(lines[1])
    head = lines[2].strip()
    status = status_records(root)
    branch = text(root, "symbolic-ref", "-q", "HEAD", allowed=(0, 1)).strip()
    ops = [
        name for name in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_START")
        if (git_dir / name).exists()
    ]
    return {
        "path": os.fspath(root), "head": head,
        "branch_ref": branch or None,
        "branch": branch.removeprefix("refs/heads/") if branch else None,
        "status": status, "clean": not status, "operations": ops,
    }


def worktree_records(repo: Path) -> list[dict[str, str]]:
    raw = text(repo, "worktree", "list", "--porcelain", "-z")
    records: list[dict[str, str]] = []
    for block in raw.split("\0\0"):
        rec: dict[str, str] = {}
        for field in filter(None, block.split("\0")):
            k, sep, v = field.partition(" ")
            rec[k] = v if sep else "true"
        if rec:
            records.append(rec)
    return records


def resolve_target(repo: Path, requested: str | None) -> tuple[str, dict[str, str]]:
    if requested:
        branch_ref(requested)
        return requested, {"kind": "explicit"}
    remotes = [r for r in text(repo, "remote").splitlines() if r]
    if "origin" in remotes:
        remote = "origin"
    elif len(remotes) == 1:
        remote = remotes[0]
    elif not remotes:
        raise InspectionError("no Git remote is configured; specify --target")
    else:
        raise InspectionError("remote selection is ambiguous; specify --target or leave only one remote")

    def cached_diag() -> str:
        c = text(repo, "symbolic-ref", "-q", f"refs/remotes/{remote}/HEAD", allowed=(0, 1)).strip()
        return f"; cached candidate (not selected): {c}" if c else ""

    try:
        output = text(repo, "ls-remote", "--symref", remote, "HEAD", timeout=60)
    except InspectionError as err:
        raise InspectionError(f"live remote HEAD query failed: {err}{cached_diag()}") from err

    for line in output.splitlines():
        if line.startswith("ref: refs/heads/") and line.endswith("\tHEAD"):
            return line[len("ref: refs/heads/") : -len("\tHEAD")], {"kind": "remote-head", "remote": remote}
    raise InspectionError(f"live remote HEAD did not contain a branch ref{cached_diag()}")


def choose_source_branch(repo: Path, requested: str | None, source: dict[str, Any], worktrees: list[dict[str, str]]) -> dict[str, str] | None:
    if source["branch"] or requested is None:
        return None
    branch_ref(requested)
    occupied = {item.get("branch") for item in worktrees}
    existing = {}
    for line in text(repo, "for-each-ref", "--format=%(refname:short)\t%(objectname)", "refs/heads/").splitlines():
        name, _, oid = line.partition("\t")
        if name:
            existing[name] = oid
    cand_fn = branch_policy()["candidate_name"]
    num = 1
    while True:
        name = cand_fn(requested, num)
        ref = branch_ref(name)
        if name not in existing:
            return {"name": name, "action": "create"}
        if existing[name] == source["head"] and ref not in occupied:
            return {"name": name, "action": "reuse"}
        num += 1


def range_facts(repo: Path, source_head: str, target_head: str) -> dict[str, Any]:
    raw = text(
        repo, "log", "--reverse", "--format=%x00%H%x00%P", "--name-only", "-z",
        "--no-renames", "-m", "--no-ext-diff", "--no-textconv", f"{target_head}..{source_head}", "--",
    )
    if not raw:
        return {"commits": [], "merge_commits": [], "paths": []}
    tokens = raw.split("\0")
    if tokens and tokens[-1] == "":
        tokens.pop()
    commits: list[str] = []
    merge_commits: list[str] = []
    seen_commits: set[str] = set()
    paths: set[str] = set()
    idx = 0
    first_path_in_record = False
    while idx < len(tokens):
        tok = tokens[idx]
        idx += 1
        if tok == "":
            if idx + 1 >= len(tokens):
                raise InspectionError("git log returned a truncated commit header record")
            oid = tokens[idx].strip()
            parents = tokens[idx + 1]
            idx += 2
            if not oid:
                raise InspectionError("git log returned an empty commit OID")
            if oid not in seen_commits:
                seen_commits.add(oid)
                commits.append(oid)
                if len(parents.split()) > 1:
                    merge_commits.append(oid)
            first_path_in_record = True
            continue
        # Git inserts a single '\n' between the NUL-terminated commit header and the first --name-only path.
        path = tok[1:] if first_path_in_record and tok.startswith("\n") else tok
        first_path_in_record = False
        if path:
            paths.add(path)
    return {"commits": commits, "merge_commits": merge_commits, "paths": sorted(paths)}


def collect(source_path: Path, requested_target: str | None, requested_source_branch: str | None) -> dict[str, Any]:
    source = checkout(source_path)
    repo = Path(source["path"])
    target_name, resolution = resolve_target(repo, requested_target)
    target_ref = branch_ref(target_name)
    target_head = text(repo, "rev-parse", "--verify", "--end-of-options", f"{target_ref}^{{commit}}").strip()

    if source["branch_ref"] == target_ref:
        return {
            "schema_version": 2, "target_resolution": resolution, "mode": "direct-commit",
            "source": source,
            "target": {"name": target_name, "ref": target_ref, "head": target_head, "source_is_target": True},
            "source_branch": None,
        }

    worktrees = worktree_records(repo)
    checkouts = [checkout(Path(item["worktree"])) for item in worktrees if item.get("branch") == target_ref]
    selected = next((c["path"] for c in checkouts if c["clean"]), None)
    target = {
        "name": target_name, "ref": target_ref, "head": target_head,
        "mode": "existing-target-worktree" if checkouts else "temporary-target-worktree",
        "selected": selected, "checkouts": checkouts,
    }
    return {
        "schema_version": 2, "target_resolution": resolution, "mode": "rebase-merge",
        "source": source, "target": target,
        "source_branch": choose_source_branch(repo, requested_source_branch, source, worktrees),
        "range": range_facts(repo, source["head"], target_head),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", default=".", help="Source checkout path")
    parser.add_argument("--target", help="Explicit local target branch")
    parser.add_argument("--source-branch", help="Candidate Conventional branch when source is detached")
    args = parser.parse_args()
    try:
        payload = collect(Path(args.source), args.target, args.source_branch)
        print(json.dumps(payload, ensure_ascii=True, separators=(",", ":")))
        return 0
    except (InspectionError, OSError, ValueError, KeyError, TypeError) as err:
        print(json.dumps({"schema_version": 2, "error": str(err)}, ensure_ascii=True, separators=(",", ":")), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

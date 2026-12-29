#!/usr/bin/env python3
"""Prepare a GitHub pull request in the current checkout or an isolated Git worktree."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
from typing import Any


PROTECTED_BRANCHES = {"dev", "main", "master", "develop", "trunk"}
PR_URL_RE = re.compile(r"^https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+)(?:/.*)?$")
PR_REF_RE = re.compile(r"^([^/\s]+)/([^/#\s]+)#([0-9]+)$")


class PrepareError(RuntimeError):
    """Raised when PR preparation cannot proceed safely."""

    def __init__(self, message: str, exit_code: int = 1) -> None:
        super().__init__(message)
        self.exit_code = exit_code


class SnapshotDrift(PrepareError):
    """A live read disagrees with the frozen version before checkout."""


@lru_cache(maxsize=1)
def branch_policy() -> Any:
    path = Path(__file__).resolve().parents[2] / "git-commit" / "scripts" / "branch_name.py"
    if not path.is_file():
        raise PrepareError("Missing git-commit naming dependency; install git-commit beside review-pr")
    namespace: dict[str, Any] = {"__file__": str(path), "__name__": "shared_branch_naming"}
    # Compile/exec directly so sibling skill directories never gain __pycache__.
    exec(compile(path.read_bytes(), str(path), "exec"), namespace)
    return namespace


COMMAND_TIMEOUT_SECONDS = 120


def run(
    cmd: list[str], *, cwd: Path | None = None, check: bool = True, timeout: int = COMMAND_TIMEOUT_SECONDS,
) -> subprocess.CompletedProcess[str]:
    try:
        res = subprocess.run(cmd, cwd=cwd, check=False, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as err:
        raise PrepareError(f"{' '.join(cmd[:3])} failed: {err}") from err
    if check and res.returncode != 0:
        detail = res.stderr.strip() or res.stdout.strip() or f"exit {res.returncode}"
        raise PrepareError(f"{' '.join(cmd[:3])} failed: {detail}")
    return res


def git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return run(["git", "-c", "core.fsmonitor=false", "-C", str(cwd), *args], check=check)


def git_out(cwd: Path, *args: str) -> str:
    return git(cwd, *args).stdout.strip()


def same_github_repo_url(url: str, owner: str, repo: str) -> bool:
    cleaned = url.strip().rstrip("/")
    expected = {
        f"https://github.com/{owner}/{repo}.git".casefold(),
        f"https://github.com/{owner}/{repo}".casefold(),
        f"git@github.com:{owner}/{repo}.git".casefold(),
        f"ssh://git@github.com/{owner}/{repo}.git".casefold(),
    }
    return cleaned.casefold() in expected


def parse_pr_ref(pr_ref: str) -> tuple[str | None, str]:
    if m := PR_URL_RE.match(pr_ref):
        return f"{m.group(1)}/{m.group(2)}", m.group(3)
    if m := PR_REF_RE.match(pr_ref):
        return f"{m.group(1)}/{m.group(2)}", m.group(3)
    if pr_ref.isdigit():
        return None, pr_ref
    raise PrepareError(f"Unsupported PR reference: {pr_ref}")


def load_pr_metadata(repo_hint: str | None, view_ref: str, expected_head: str | None, pr_json: str | None) -> dict[str, Any]:
    snapshot = {}
    if pr_json:
        raw = json.loads(Path(pr_json).read_text(encoding="utf-8"))
        if isinstance(raw, dict) and isinstance(raw.get("pr"), dict):
            snapshot = raw
        pr = snapshot.get("pr", raw)
        if not isinstance(pr, dict):
            raise PrepareError("Invalid --pr-json payload")
    else:
        cmd = [
            "gh", "pr", "view", view_ref,
            *(["--repo", repo_hint] if repo_hint else []),
            "--json", "author,baseRefName,headRefName,headRefOid,headRepository,headRepositoryOwner,number,url,mergeable,mergeStateStatus",
        ]
        pr = json.loads(run(cmd).stdout)

    url = pr.get("url") or ""
    m = PR_URL_RE.match(url)
    if not m:
        raise PrepareError(f"Could not parse base repository from PR URL: {url}")
    base_owner, base_repo, pr_number = m.group(1), m.group(2), int(pr["number"])
    if repo_hint and f"{base_owner}/{base_repo}".casefold() != repo_hint.casefold():
        raise PrepareError(f"PR URL repository {base_owner}/{base_repo} does not match {repo_hint}")
    if int(view_ref) != pr_number or int(m.group(3)) != pr_number:
        raise PrepareError(f"PR number {pr_number} does not match {view_ref}")
    if snapshot:
        if snapshot.get("repo", f"{base_owner}/{base_repo}").casefold() != f"{base_owner}/{base_repo}".casefold():
            raise PrepareError("Snapshot repository differs from PR URL")
        for key in ("number", "headRefOid", "baseRefName"):
            if key in snapshot and snapshot[key] != pr[key]:
                raise PrepareError(f"Snapshot {key} differs from PR metadata")

    head_owner = (pr.get("headRepositoryOwner") or {}).get("login") or ""
    head_repo = (pr.get("headRepository") or {}).get("name") or ""
    head_branch = pr.get("headRefName") or ""
    head_oid = pr.get("headRefOid") or ""
    base_branch = pr.get("baseRefName") or ""
    author = ((pr.get("author") or {}).get("login") or "") if isinstance(pr.get("author"), dict) else ""
    if not all([head_owner, head_repo, head_branch, head_oid, base_branch]):
        raise PrepareError("Incomplete PR metadata (fork may be unavailable)")
    validate = branch_policy()["validate_literal"]
    try:
        validate(head_branch)
        validate(base_branch)
    except ValueError as err:
        raise PrepareError(str(err)) from err
    if expected_head and head_oid != expected_head:
        error = PrepareError if pr_json else SnapshotDrift
        raise error(f"PR head {head_oid} differs from expected {expected_head}; recollect snapshot")

    return {
        "base_owner": base_owner, "base_repo": base_repo, "base_branch": base_branch,
        "head_owner": head_owner, "head_repo": head_repo, "head_branch": head_branch,
        "head_oid": head_oid, "pr_number": pr_number, "pr_url": url, "pr_author": author,
        "base_tip": snapshot.get("baseRefOid"),
        "mergeable": pr.get("mergeable"), "merge_state": pr.get("mergeStateStatus"),
    }


def list_remotes(repo_dir: Path) -> dict[str, str]:
    remotes: dict[str, str] = {}
    for line in git_out(repo_dir, "remote", "-v").splitlines():
        parts = line.split()
        if len(parts) >= 2 and (len(parts) < 3 or parts[2] == "(fetch)"):
            remotes.setdefault(parts[0], parts[1])
    return remotes


def ensure_remote(repo_dir: Path, remotes: dict[str, str], name: str, owner: str, repo: str) -> str:
    expected_url = f"https://github.com/{owner}/{repo}.git"
    if name in remotes:
        if not same_github_repo_url(remotes[name], owner, repo):
            raise PrepareError(f"Remote '{name}' points to '{remotes[name]}', not '{expected_url}'.")
        return name
    git(repo_dir, "remote", "add", name, expected_url)
    remotes[name] = expected_url
    return name


def branch_info(repo_dir: Path, branch: str) -> dict[str, str] | None:
    out = git_out(
        repo_dir, "for-each-ref",
        "--format=%(objectname)\t%(upstream:remotename)\t%(upstream:remoteref)\t%(upstream:short)",
        f"refs/heads/{branch}",
    )
    if not out:
        return None
    parts = out.split("\t")
    while len(parts) < 4:
        parts.append("")
    return {"oid": parts[0], "remote": parts[1], "remoteref": parts[2], "upstream": parts[3]}


def worktree_map(repo_dir: Path) -> dict[str, str]:
    """Map refs/heads/<branch> -> worktree path."""
    raw = git(repo_dir, "worktree", "list", "--porcelain", "-z").stdout
    mapping: dict[str, str] = {}
    current_path = ""
    for line in raw.split("\0"):
        if line.startswith("worktree "):
            current_path = line[len("worktree "):]
        elif line.startswith("branch ") and current_path:
            mapping[line[len("branch "):]] = current_path
    return mapping


def is_clean(checkout_dir: Path) -> bool:
    return not git(checkout_dir, "status", "--porcelain=v1", "--untracked-files=all").stdout.strip()


def current_branch(checkout_dir: Path) -> str:
    return git(checkout_dir, "branch", "--show-current").stdout.strip()


def is_ancestor(repo_dir: Path, ancestor: str, descendant: str) -> bool:
    return git(repo_dir, "merge-base", "--is-ancestor", ancestor, descendant, check=False).returncode == 0


def current_user_owns_pr(pr_author: str) -> bool:
    if not pr_author:
        return False
    try:
        res = subprocess.run(["gh", "api", "user", "--jq", ".login"], capture_output=True, text=True, check=False, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return res.returncode == 0 and res.stdout.strip().casefold() == pr_author.casefold()


def print_conflict_help(checkout_dir: Path, branch: str, pr_number: int, pr_url: str, base_upstream: str, is_worktree: bool) -> None:
    c_flag = f"-C {shlex.quote(str(checkout_dir))} " if is_worktree else ""
    lines = [
        f"\nMerge stopped with conflicts for PR #{pr_number}: {pr_url}",
        f"{'Worktree: ' + str(checkout_dir) + chr(10) if is_worktree else ''}Review branch: {branch}\nBase: {base_upstream}",
        f"\nInspect conflicts:\n  git {c_flag}status --short\n  git {c_flag}diff --name-only --diff-filter=U\n  git {c_flag}diff --cc",
        f"\nAfter resolution:\n  git {c_flag}add <resolved-files>\n  git {c_flag}commit --no-edit",
        f"\nAbort:\n  git {c_flag}merge --abort",
    ]
    print("\n".join(lines), file=sys.stderr)


def merge_base_oid(checkout_dir: Path, base_oid: str, head_oid: str) -> str:
    bases = git_out(checkout_dir, "merge-base", "--all", base_oid, head_oid).splitlines()
    if len(bases) != 1:
        raise PrepareError("Review requires a unique merge-base between base and head")
    return bases[0]


def merge_latest_base(
    checkout_dir: Path, branch: str, base_oid: str, pr_number: int, pr_url: str, base_upstream: str, *, is_worktree: bool,
) -> None:
    if git(checkout_dir, "merge", "--no-edit", base_oid, check=False).returncode != 0:
        if git(checkout_dir, "diff", "--name-only", "--diff-filter=U", check=False).stdout.strip():
            print_conflict_help(checkout_dir, branch, pr_number, pr_url, base_upstream, is_worktree)
            raise PrepareError("Merge stopped with conflicts", exit_code=2)
        raise PrepareError(f"git merge failed on '{branch}'")


def prepare_worktree_checkout(
    repo_dir: Path,
    *,
    pr_number: int,
    pr_url: str,
    head_oid: str,
    base_oid: str,
    head_remote_ref: str,
    upstream_ref: str,
    base_upstream: str,
    mode: str,
) -> tuple[Path, str, str]:
    common_dir = git_out(repo_dir, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if not common_dir.endswith("/.git"):
        raise PrepareError(f"Could not derive main worktree from Git common dir '{common_dir}'.")
    main_wt = Path(common_dir[:-5])
    review_branch = branch_policy()["review_name"](pr_number, head_oid, merge_latest=(mode == "merge"))
    wt_path = main_wt.parent / ".review-pr-worktrees" / main_wt.name / review_branch.split("/", 1)[1]
    wt_owners = worktree_map(repo_dir)
    existing_info = branch_info(repo_dir, review_branch)
    if existing_info is not None:
        owner_path = wt_owners.get(f"refs/heads/{review_branch}")
        if not owner_path or Path(owner_path).resolve() != wt_path.resolve():
            raise PrepareError(f"Review branch '{review_branch}' is not checked out at '{wt_path}'.")
        if not wt_path.is_dir() or not is_clean(wt_path):
            raise PrepareError(f"Review worktree '{wt_path}' is missing or dirty.")
        actual_head = existing_info["oid"]
        if mode == "prepare":
            if existing_info["upstream"] != upstream_ref or actual_head != head_oid:
                raise PrepareError(f"Review worktree '{wt_path}' no longer matches PR head '{head_oid}'.")
        else:
            if existing_info["upstream"]:
                raise PrepareError(f"Merged review branch '{review_branch}' must remain local-only.")
            parents = git_out(wt_path, "show", "-s", "--format=%P", actual_head).split()
            valid_merge = (
                (actual_head == head_oid and is_ancestor(wt_path, base_oid, head_oid))
                or (actual_head == base_oid and is_ancestor(wt_path, head_oid, base_oid))
                or set(parents) == {head_oid, base_oid}
            )
            if not valid_merge:
                raise PrepareError(f"Review worktree '{wt_path}' is not an exact head/base merge (extra local commits or mismatched parents).")
    else:
        if wt_path.exists():
            raise PrepareError(f"Worktree path '{wt_path}' already exists without branch '{review_branch}'.")
        wt_path.parent.mkdir(parents=True, exist_ok=True)
        if mode == "prepare":
            git(repo_dir, "worktree", "add", "--track", "-b", review_branch, str(wt_path), upstream_ref)
        else:
            git(repo_dir, "worktree", "add", "--no-track", "-b", review_branch, str(wt_path), head_remote_ref)
            merge_latest_base(wt_path, review_branch, base_oid, pr_number, pr_url, base_upstream, is_worktree=True)
    return wt_path, review_branch, "isolated_worktree"


def prepare(args: argparse.Namespace) -> dict[str, Any]:
    repo_dir = Path(git_out(Path.cwd(), "rev-parse", "--show-toplevel"))
    repo_hint, view_ref = parse_pr_ref(args.pr_ref)
    meta = load_pr_metadata(repo_hint, view_ref, args.expected_head, args.pr_json)
    expected_base = args.expected_base_sha or meta["base_tip"]
    if meta["base_tip"] and expected_base != meta["base_tip"]:
        raise PrepareError("Expected base differs from snapshot; recollect before preparation")

    head_owner, head_repo = meta["head_owner"], meta["head_repo"]
    head_branch, head_oid = meta["head_branch"], meta["head_oid"]
    base_owner, base_repo, base_branch = meta["base_owner"], meta["base_repo"], meta["base_branch"]
    pr_number, pr_url = meta["pr_number"], meta["pr_url"]

    remotes = list_remotes(repo_dir)
    review_name = branch_policy()["review_name"]
    mode = "merge" if args.merge_latest else "prepare"
    checkout_mode = "worktree" if args.worktree else "local"
    review_mode = "checkout"
    collision_reason: str | None = None
    reused_worktree = False
    self_authored = False
    linked_pr_branch = False
    preserve_pr_branch = False
    target_dir = repo_dir
    wt_owners: dict[str, str] = {}
    info: dict[str, str] | None = None
    other_wt: str | None = None
    cur_branch = ""

    if checkout_mode == "local":
        wt_owners = worktree_map(repo_dir)
        info = branch_info(repo_dir, head_branch)
        if info is not None and info["remote"]:
            r_url = remotes.get(info["remote"], "")
            if info["remoteref"] == f"refs/heads/{head_branch}" and same_github_repo_url(r_url, head_owner, head_repo):
                linked_pr_branch = True
        if info is not None and not linked_pr_branch and not info["upstream"] and current_user_owns_pr(meta["pr_author"]):
            self_authored = True
        preserve_pr_branch = (linked_pr_branch or self_authored) and head_branch not in PROTECTED_BRANCHES and head_branch != base_branch
        other_wt = wt_owners.get(f"refs/heads/{head_branch}")
        cur_branch = current_branch(repo_dir)
        if preserve_pr_branch and (not args.reuse_branch or args.reuse_branch == head_branch) and other_wt and cur_branch != head_branch:
            other_path = Path(other_wt)
            if not other_path.is_dir() or not is_clean(other_path):
                raise PrepareError(f"PR checkout '{other_path}' is unavailable or dirty; resolve before preparation.")
            target_dir = other_path
            reused_worktree = True
        elif not is_clean(repo_dir):
            raise PrepareError(f"Worktree has uncommitted changes on '{cur_branch or 'detached HEAD'}'. Clean it before switching.")

    head_remote = ensure_remote(repo_dir, remotes, head_owner, head_owner, head_repo)
    base_remote = next(
        (r for r in (["origin"] if "origin" in remotes else []) + list(remotes)
         if same_github_repo_url(remotes[r], base_owner, base_repo)),
        None,
    )
    if base_remote is None:
        base_remote = ensure_remote(repo_dir, remotes, base_owner, base_owner, base_repo)

    head_remote_ref = f"refs/remotes/{head_remote}/{head_branch}"
    base_remote_ref = f"refs/remotes/{base_remote}/{base_branch}"
    upstream_ref = f"{head_remote}/{head_branch}"
    base_upstream = f"{base_remote}/{base_branch}"

    # Fetch head and base concurrently.
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_head = pool.submit(git, repo_dir, "fetch", "--no-tags", head_remote, f"+refs/heads/{head_branch}:{head_remote_ref}")
        f_base = pool.submit(git, repo_dir, "fetch", "--no-tags", base_remote, f"+refs/heads/{base_branch}:{base_remote_ref}")
        f_head.result()
        f_base.result()

    # Validate frozen head, frozen base, and unique merge-base before mutating any checkout.
    fetched_head = git_out(repo_dir, "rev-parse", head_remote_ref)
    if fetched_head != head_oid:
        raise SnapshotDrift(f"PR head moved from '{head_oid}' to '{fetched_head}'. Recollect snapshot.")
    base_oid = git_out(repo_dir, "rev-parse", base_remote_ref)
    if expected_base and base_oid != expected_base:
        raise SnapshotDrift(f"PR base moved from '{expected_base}' to '{base_oid}'. Recollect snapshot.")
    frozen_merge_base = merge_base_oid(repo_dir, base_oid, head_oid)
    behind_base = int(git_out(repo_dir, "rev-list", "--count", f"{head_oid}..{base_oid}"))

    if checkout_mode == "worktree":
        target_dir, selected_branch, selection_reason = prepare_worktree_checkout(
            repo_dir,
            pr_number=pr_number,
            pr_url=pr_url,
            head_oid=head_oid,
            base_oid=base_oid,
            head_remote_ref=head_remote_ref,
            upstream_ref=upstream_ref,
            base_upstream=base_upstream,
            mode=mode,
        )
    else:
        if args.reuse_branch:
            rb = args.reuse_branch
            branch_policy()["validate_literal"](rb)
            if rb in PROTECTED_BRANCHES or rb == base_branch:
                raise PrepareError(f"Protected or base branch '{rb}' cannot be reused for PR review.")
            rb_info = branch_info(target_dir, rb)
            if rb_info is None or not rb_info["upstream"]:
                raise PrepareError(f"Reused review branch '{rb}' does not exist or has no upstream.")
            if not reused_worktree and wt_owners.get(f"refs/heads/{rb}") and cur_branch != rb:
                raise PrepareError(f"Reused review branch '{rb}' is checked out in another worktree.")
            fallback = review_name(pr_number, head_oid)
            if rb == head_branch:
                if not linked_pr_branch and rb_info["upstream"] != upstream_ref:
                    raise PrepareError(f"Reused PR branch '{rb}' has incompatible upstream '{rb_info['upstream']}'.")
            elif rb == fallback:
                if rb_info["upstream"] != upstream_ref:
                    raise PrepareError(f"Reused fallback branch '{rb}' has wrong upstream '{rb_info['upstream']}'.")
            else:
                raise PrepareError(f"Reused branch '{rb}' matches neither '{head_branch}' nor '{fallback}'.")
            if rb_info["oid"] != head_oid:
                if rb == head_branch and preserve_pr_branch and is_ancestor(target_dir, rb_info["oid"], head_oid):
                    pass
                elif rb == head_branch and preserve_pr_branch and mode == "prepare" and is_ancestor(target_dir, head_oid, rb_info["oid"]):
                    review_mode = "git_objects"
                else:
                    raise PrepareError(f"Reused branch '{rb}' is at '{rb_info['oid']}', not PR head '{head_oid}'.")
            if current_branch(target_dir) != rb:
                git(target_dir, "switch", rb)
            if review_mode == "checkout" and git_out(target_dir, "rev-parse", "HEAD") != head_oid:
                git(target_dir, "merge", "--ff-only", head_oid)
            selected_branch = rb
            selection_reason = (
                "collision_fallback" if rb == fallback
                else "existing_worktree" if reused_worktree
                else "self_authored_branch" if self_authored
                else "linked_pr_branch"
            )
        else:
            if head_branch == base_branch or head_branch in PROTECTED_BRANCHES:
                collision_reason = f"PR head branch '{head_branch}' is protected or matches base '{base_branch}'"
            elif info is not None:
                if other_wt and not reused_worktree and cur_branch != head_branch:
                    collision_reason = f"local branch '{head_branch}' is checked out in another worktree"
                elif not preserve_pr_branch:
                    collision_reason = f"local branch '{head_branch}' has upstream '{info['upstream'] or 'no upstream'}', not '{upstream_ref}'"
                elif info["oid"] != head_oid:
                    if is_ancestor(target_dir, info["oid"], head_oid):
                        pass
                    elif mode == "prepare" and is_ancestor(target_dir, head_oid, info["oid"]):
                        review_mode = "git_objects"
                    else:
                        raise PrepareError(f"Verified PR branch '{head_branch}' diverged from '{head_oid}'; resolve before preparation.")

            if collision_reason and preserve_pr_branch:
                raise PrepareError(f"Cannot reuse verified PR branch: {collision_reason}.")

            if collision_reason:
                selected_branch = review_name(pr_number, head_oid)
                fb_info = branch_info(target_dir, selected_branch)
                if fb_info is not None:
                    if fb_info["oid"] != head_oid or fb_info["upstream"] != upstream_ref:
                        raise PrepareError(f"Review branch '{selected_branch}' already exists with unexpected state.")
                    if current_branch(target_dir) != selected_branch:
                        git(target_dir, "switch", selected_branch)
                else:
                    git(target_dir, "switch", "--create", selected_branch, "--track", upstream_ref)
                selection_reason = "collision_fallback"
            else:
                selected_branch = head_branch
                if info is not None:
                    if current_branch(target_dir) != head_branch:
                        git(target_dir, "switch", head_branch)
                    if review_mode != "git_objects" and git_out(target_dir, "rev-parse", "HEAD") != head_oid:
                        git(target_dir, "merge", "--ff-only", head_oid)
                    if self_authored and not info["upstream"]:
                        git(target_dir, "branch", f"--set-upstream-to={upstream_ref}", head_branch)
                else:
                    git(target_dir, "switch", "--create", head_branch, "--track", upstream_ref)
                selection_reason = (
                    "self_authored_local_commits" if review_mode == "git_objects" and self_authored
                    else "linked_local_commits" if review_mode == "git_objects"
                    else "existing_worktree" if reused_worktree
                    else "self_authored_branch" if self_authored
                    else "linked_pr_branch" if linked_pr_branch
                    else "pr_head_branch"
                )

        if mode == "merge":
            if review_mode == "git_objects":
                raise PrepareError("Cannot run --merge-latest on a PR branch with unpushed local commits.")
            merge_latest_base(target_dir, selected_branch, base_oid, pr_number, pr_url, base_upstream, is_worktree=False)

    checkout_head = git_out(target_dir, "rev-parse", "HEAD")
    final_info = branch_info(target_dir, selected_branch)
    if not final_info or current_branch(target_dir) != selected_branch or not is_clean(target_dir):
        raise PrepareError("Prepared checkout changed or is dirty; inspect before continuing")
    if mode == "prepare":
        if (final_info["remoteref"] != f"refs/heads/{head_branch}"
                or not same_github_repo_url(remotes.get(final_info["remote"], ""), head_owner, head_repo)):
            raise PrepareError("Prepared checkout no longer tracks the PR branch")
        if checkout_head != head_oid and (review_mode != "git_objects" or not is_ancestor(target_dir, head_oid, checkout_head)):
            raise PrepareError("Prepared checkout no longer matches PR head")
    ahead, behind = [int(x) for x in git_out(target_dir, "rev-list", "--left-right", "--count", f"{checkout_head}...{head_oid}").split()]
    if mode == "merge":
        review_mode = "integration"

    return {
        "schema_version": 3,
        "status": "prepared",
        "repo": f"{base_owner}/{base_repo}",
        "number": pr_number,
        "head_sha": head_oid,
        "base_sha": base_oid,
        "base_branch": base_branch,
        "merge_base_sha": frozen_merge_base,
        "behind_base": behind_base,
        "mergeable": meta["mergeable"],
        "merge_state": meta["merge_state"],
        "checkout": {
            "path": str(target_dir.resolve()),
            "branch": selected_branch,
            "head_sha": checkout_head,
            "upstream": final_info["upstream"] or None,
            "dirty": False,
        },
        "review": {"head_sha": head_oid, "mode": review_mode, "ahead": ahead, "behind": behind},
        "selection_reason": selection_reason,
        "reused_worktree": reused_worktree,
        "collision_reason": collision_reason,
        "reused_branch": args.reuse_branch or None,
        "integration": mode == "merge",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worktree", action="store_true", help="Create/reuse isolated review worktree")
    parser.add_argument("--merge-latest", action="store_true", help="Merge latest base into prepared branch")
    parser.add_argument("--expected-head", help="Require PR head SHA to match")
    parser.add_argument("--expected-base-sha", help="Require fetched PR base SHA to match")
    parser.add_argument("--reuse-branch", help="Require reusing previously selected local branch")
    parser.add_argument("--pr-json", help="Path to saved pr_review_api.py collect JSON")
    parser.add_argument("--json", action="store_true", help="Emit JSON receipt on stdout")
    parser.add_argument("pr_ref", help="PR URL, owner/repo#N, or N")
    args = parser.parse_args()

    try:
        if args.worktree and args.reuse_branch:
            raise PrepareError("--reuse-branch cannot be combined with --worktree.")
        receipt = prepare(args)
        if args.json:
            print(json.dumps(receipt, ensure_ascii=False))
        else:
            print(f"Prepared PR #{receipt['number']} on {receipt['checkout']['branch']} ({receipt['checkout']['path']})")
            print(f"PR head behind base by {receipt['behind_base']} commits; "
                  f"mergeable={receipt['mergeable']}, mergeStateStatus={receipt['merge_state']}")
        return 0
    except (PrepareError, OSError, ValueError, KeyError, TypeError, AttributeError) as err:
        exit_code = err.exit_code if isinstance(err, PrepareError) else 1
        print(f"error: {err}", file=sys.stderr)
        if args.json:
            print(json.dumps({"schema_version": 3, "status": "failed", "exit_code": exit_code,
                              "snapshot_drift": isinstance(err, SnapshotDrift), "error": str(err)}, ensure_ascii=False))
        return exit_code


if __name__ == "__main__":
    raise SystemExit(main())

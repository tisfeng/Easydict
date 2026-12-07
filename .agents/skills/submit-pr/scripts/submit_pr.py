#!/usr/bin/env python3
"""Plan and safely create or reuse a GitHub pull request from any Git checkout."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass
from functools import lru_cache
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any, Iterator, Sequence
from urllib.parse import urlsplit


TEMPLATE_PATH = Path(__file__).resolve().parents[1] / "assets" / "pull_request_template.md"
UI_SCREENSHOT_NOTICE = "请在 GitHub PR 页面补充截图。 / Please add screenshots on the GitHub PR page."
UI_MEDIA_NOTICE = (
    "请在 GitHub PR 页面补充验证截图或录屏。 / "
    "Please add verification screenshots or recordings on the GitHub PR page."
)
IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg"}
VIDEO_EXTS = {".mp4", ".mov", ".webm"}
UPLOAD_PERMISSIONS = {"ADMIN", "MAINTAIN", "WRITE"}
PR_JSON_FIELDS = (
    "number,title,url,body,baseRefName,headRefName,headRefOid,"
    "headRepository,headRepositoryOwner,isCrossRepository,isDraft,state,closingIssuesReferences"
)
TITLE_RE = re.compile(
    r"^(?:feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)"
    r"(?:\([a-z0-9][a-z0-9._/-]*\))?!?:\s+\S.*$"
)
ISSUE_RES = (
    re.compile(r"^#[1-9]\d*$"),
    re.compile(r"^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/issues/[1-9]\d*/?$"),
    re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[1-9]\d*$"),
)
RELATED_PR_RE = re.compile(r"https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[1-9]\d*/?")
AUTO_CLOSE_RE = re.compile(
    r"(?i)\b(?:fix(?:e[sd])?|close[sd]?|resolve[sd]?)\s*:?[ \t]+"
    r"(?:#[1-9]\d*|https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/issues/[1-9]\d*|"
    r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[1-9]\d*)"
)
GITHUB_REMOTE_RES = (
    re.compile(r"^git@github\.com:(?P<repo>.+?)(?:\.git)?$"),
    re.compile(r"^ssh://git@github\.com/(?P<repo>.+?)(?:\.git)?$"),
    re.compile(r"^https://github\.com/(?P<repo>.+?)(?:\.git)?/?$"),
)


class SubmitPRError(RuntimeError):
    """Raised when PR planning or submission is unsafe or invalid."""


@dataclass(frozen=True)
class MediaAttachment:
    kind: str
    label: str
    source: str


class AppendMedia(argparse.Action):
    """Keep argument order when image and video flags share a destination."""

    def __call__(self, parser: Any, ns: argparse.Namespace, values: Sequence[str], option_string: str | None = None) -> None:
        kind = "video" if option_string in ("--video", "--video-file") else "screenshot"
        label, source = values
        items = getattr(ns, self.dest)
        setattr(ns, self.dest, [*items, MediaAttachment(kind, label.strip(), source.strip() if self.dest == "media" else source)])


@dataclass(frozen=True)
class PRContent:
    title: str
    context: str
    changes: str
    verification: str
    issues: tuple[str, ...]
    ui_change: bool
    draft: bool
    issue_policy: str = "neutral"
    related_prs: tuple[tuple[str, str], ...] = ()
    media: tuple[MediaAttachment, ...] = ()
    media_files: tuple[MediaAttachment, ...] = ()
    media_incomplete: bool = False
    use_media_heading: bool = False

    @property
    def needs_media(self) -> bool:
        return self.media_incomplete or bool(self.media_files) or (self.ui_change and not self.media)


@dataclass(frozen=True)
class RepositoryInfo:
    name_with_owner: str
    default_branch: str
    is_fork: bool
    parent: str | None
    viewer_permission: str | None = None

    @property
    def root(self) -> str:
        return self.parent or self.name_with_owner


@dataclass(frozen=True)
class RepositoryContext:
    base_repository: str
    base_remote: str
    base_branch: str
    head_repository: str
    head_remote: str
    head_push_url: str
    default_branch: str
    current_branch: str | None
    base_viewer_permission: str | None = None

    @property
    def cross_repository(self) -> bool:
        return self.base_repository.casefold() != self.head_repository.casefold()


@lru_cache(maxsize=1)
def branch_policy() -> dict[str, Any]:
    path = Path(__file__).resolve().parents[2] / "git-commit" / "scripts" / "branch_name.py"
    if not path.is_file():
        raise SubmitPRError("Missing git-commit naming dependency; install the complete git-commit skill beside this skill")
    ns: dict[str, Any] = {"__file__": str(path), "__name__": "shared_branch_naming"}
    # Compile/exec directly so sibling skill directories never gain __pycache__.
    exec(compile(path.read_bytes(), str(path), "exec"), ns)
    return ns


@contextmanager
def optional_git_locks() -> Iterator[None]:
    prev = os.environ.get("GIT_OPTIONAL_LOCKS")
    os.environ["GIT_OPTIONAL_LOCKS"] = "0"
    try:
        yield
    finally:
        if prev is None:
            os.environ.pop("GIT_OPTIONAL_LOCKS", None)
        else:
            os.environ["GIT_OPTIONAL_LOCKS"] = prev


def run_command(cmd: Sequence[str], *, cwd: Path, check: bool = True) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(list(cmd), cwd=cwd, check=False, capture_output=True, text=True)
    if check and res.returncode != 0:
        detail = res.stderr.strip() or res.stdout.strip()
        raise SubmitPRError(f"command failed ({res.returncode}): {' '.join(cmd)}\n{detail}")
    return res


def run_json(cmd: Sequence[str], *, cwd: Path) -> Any:
    res = run_command(cmd, cwd=cwd)
    try:
        return json.loads(res.stdout)
    except json.JSONDecodeError as err:
        raise SubmitPRError(f"command did not return valid JSON: {' '.join(cmd)}") from err


def git_out(repo_root: Path, *args: str) -> str:
    return run_command(["git", *args], cwd=repo_root).stdout.strip()


def is_ancestor(repo_root: Path, ancestor: str, descendant: str) -> bool:
    return run_command(["git", "merge-base", "--is-ancestor", ancestor, descendant], cwd=repo_root, check=False).returncode == 0


def validate_single_line(value: str, label: str) -> None:
    if not value.strip() or len(value.splitlines()) != 1 or re.search(r"[\x00-\x1f\x7f]", value):
        raise SubmitPRError(f"{label} must be a non-empty single line")


def validate_content(content: PRContent) -> None:
    title = content.title.strip()
    if not title or "\n" in title or "\r" in title or len(title) > 256:
        raise SubmitPRError("PR title must be a non-empty single line <= 256 characters")
    if TITLE_RE.fullmatch(title) is None:
        raise SubmitPRError("PR title must use Angular-style type(scope): subject")
    for field in ("context", "changes", "verification"):
        if not getattr(content, field).strip():
            raise SubmitPRError(f"PR {field} must not be empty")

    seen: set[str] = set()
    for issue in content.issues:
        validate_single_line(issue, "linked Issue")
        ref = issue.split(maxsplit=1)[0]
        if not any(p.fullmatch(ref) for p in ISSUE_RES):
            raise SubmitPRError(f"unsupported linked Issue reference: {issue!r}")
        key = ref.rstrip("/").casefold()
        if key in seen:
            raise SubmitPRError("duplicate linked Issue reference")
        seen.add(key)

    seen.clear()
    for url, rel in content.related_prs:
        if RELATED_PR_RE.fullmatch(url) is None:
            raise SubmitPRError(f"expected a GitHub pull request URL: {url!r}")
        validate_single_line(rel, "PR relationship")
        key = url.rstrip("/").casefold()
        if key in seen:
            raise SubmitPRError("duplicate related PR reference")
        seen.add(key)

    for item in content.media:
        validate_single_line(item.label, f"{item.kind} label")
        try:
            parsed = urlsplit(item.source)
            ok = parsed.scheme == "https" and bool(parsed.hostname) and parsed.username is None and parsed.password is None
        except ValueError:
            ok = False
        if not ok or re.search(r"[\s\x00-\x1f\x7f<>\\]", item.source):
            raise SubmitPRError(f"{item.kind} URL must be a valid HTTPS URL")


def render_pr_body(content: PRContent, *, attach_on_create: bool = False) -> str:
    validate_content(content)
    links = [f"- {' — '.join(issue.split(maxsplit=1))}" for issue in content.issues]
    links.extend(f"- {url} — {rel}" for url, rel in content.related_prs)
    media_items: list[str] = []
    for item in content.media:
        escaped = re.sub(r"([\\\[\]])", r"\\\1", item.label)
        if item.kind == "screenshot":
            media_items.append(f"![{escaped}](<{item.source}>)")
        elif re.fullmatch(r"https://github\.com/user-attachments/assets/[A-Za-z0-9-]+", item.source):
            media_items.append(item.source)
        else:
            media_items.append(f"[{escaped}](<{item.source}>)")
    if content.media_incomplete or (content.needs_media and not attach_on_create):
        media_items.append(UI_MEDIA_NOTICE if content.use_media_heading else UI_SCREENSHOT_NOTICE)
    media_section = "\n\n".join(media_items) or ("" if attach_on_create else "N/A")
    values = {
        "context": content.context.strip(),
        "changes": content.changes.strip(),
        "issues": "\n".join(links),
        "verification": content.verification.strip(),
        "media_heading": "验证附件 / Verification Media" if content.use_media_heading else "截图 / Screenshots",
        "media": media_section,
    }
    template = TEMPLATE_PATH.read_text(encoding="utf-8")
    body = re.sub(r"\{\{([a-z_]+)\}\}", lambda m: values[m.group(1)], template).rstrip() + "\n"
    if content.issue_policy == "forbid" and AUTO_CLOSE_RE.search(body):
        raise SubmitPRError("PR body contains a GitHub auto-closing Issue reference")
    return body


def prepare_content(args: argparse.Namespace) -> PRContent:
    files = tuple(args.media_files)
    if len(files) > 50:
        raise SubmitPRError("at most 50 files can be attached with --screenshot-file and --video-file")
    for item in files:
        validate_single_line(item.label, f"{item.kind} label")
        if args.issue_policy == "forbid" and AUTO_CLOSE_RE.search(item.label):
            raise SubmitPRError(f"{item.kind} label contains a GitHub auto-closing Issue reference")
        exts = VIDEO_EXTS if item.kind == "video" else IMAGE_EXTS
        if Path(item.source).suffix.lower() not in exts:
            raise SubmitPRError(f"unsupported {item.kind} file type: {item.source}")
    if len({(item.kind, item.label) for item in files}) != len(files):
        raise SubmitPRError("attachment file labels must be distinct within each media type")

    media = tuple(args.media)
    return PRContent(
        title=args.title, context=args.context, changes=args.changes, verification=args.verification,
        issues=tuple(i.strip() for i in args.issue), ui_change=args.ui_change, draft=args.draft,
        issue_policy=args.issue_policy, related_prs=tuple((u.strip(), r.strip()) for u, r in args.related_pr),
        media=media, media_files=files,
        media_incomplete=args.screenshots_incomplete or args.media_incomplete,
        use_media_heading=args.media_incomplete or any(i.kind == "video" for i in (*media, *files)),
    )


def normalize_repo(remote_url: str) -> str | None:
    cleaned = remote_url.strip()
    for pat in GITHUB_REMOTE_RES:
        if m := pat.match(cleaned):
            return m.group("repo").removesuffix(".git").rstrip("/")
    return None


def inspect_remotes(repo_root: Path) -> tuple[dict[str, str], dict[str, str], dict[str, str]]:
    """Parse fetch/push GitHub remotes and push URLs in a single `git remote -v` call."""
    fetch_repos: dict[str, str] = {}
    push_urls: dict[str, list[str]] = {}
    for line in git_out(repo_root, "remote", "-v").splitlines():
        m = re.match(r"^(\S+)\t(.+) \((fetch|push)\)$", line)
        if not m:
            continue
        remote, url, kind = m.group(1), m.group(2), m.group(3)
        if kind == "fetch":
            if repo := normalize_repo(url):
                fetch_repos[remote] = repo
        else:
            push_urls.setdefault(remote, [])
            if url not in push_urls[remote]:
                push_urls[remote].append(url)
    push_repos: dict[str, str] = {}
    unique_push: dict[str, str] = {}
    for remote, urls in push_urls.items():
        if len(urls) > 1:
            raise SubmitPRError(f"remote {remote!r} has multiple push URLs: {', '.join(urls)}")
        if repo := normalize_repo(urls[0]):
            push_repos[remote] = repo
            unique_push[remote] = urls[0]
    if not fetch_repos or not push_repos:
        raise SubmitPRError("no GitHub remote is configured for this checkout")
    return fetch_repos, push_repos, unique_push


def github_repo_info(repo_root: Path, repository: str) -> RepositoryInfo:
    payload = run_json(
        ["gh", "repo", "view", repository, "--json", "nameWithOwner,defaultBranchRef,isFork,parent,viewerPermission"],
        cwd=repo_root,
    )
    canonical = payload.get("nameWithOwner") if isinstance(payload, dict) else None
    default_branch = (payload.get("defaultBranchRef") or {}).get("name") if isinstance(payload, dict) else None
    if not isinstance(canonical, str) or not isinstance(default_branch, str):
        raise SubmitPRError(f"cannot resolve GitHub repository metadata: {repository}")
    parent = (payload.get("parent") or {}).get("nameWithOwner")
    perm = payload.get("viewerPermission")
    return RepositoryInfo(
        canonical, default_branch, bool(payload.get("isFork")),
        parent if isinstance(parent, str) else None,
        perm if isinstance(perm, str) and perm else None,
    )


def read_branch_config(repo_root: Path, current: str | None) -> dict[str, str]:
    esc = re.sub(r"([.^$*+?()\[\]{}|\\])", r"\\\1", current) if current else ""
    pat = rf"^(remote\.pushdefault|branch\.{esc}\.(remote|pushremote|gh-merge-base))$" if current else r"^remote\.pushdefault$"
    res = run_command(["git", "config", "--get-regexp", pat], cwd=repo_root, check=False)
    if res.returncode == 1:
        return {}
    if res.returncode != 0:
        raise SubmitPRError(f"cannot read git config: {res.stderr.strip()}")
    out: dict[str, str] = {}
    for line in res.stdout.splitlines():
        k, _, v = line.partition(" ")
        if v.strip():
            out[k] = v.strip()
    return out


def select_unique(candidates: Sequence[str], desc: str) -> str:
    unique = list(dict.fromkeys(candidates))
    if len(unique) != 1:
        raise SubmitPRError(f"cannot determine {desc}; candidates: {', '.join(unique) or 'none'}. Pass explicit option.")
    return unique[0]


def resolve_repository_context(args: argparse.Namespace, repo_root: Path) -> RepositoryContext:
    remotes, push_repos, push_urls = inspect_remotes(repo_root)
    unique_repos = list(dict.fromkeys([*remotes.values(), *push_repos.values()]))
    requested = args.repo or os.environ.get("GH_REPO")
    if requested and all(r.casefold() != requested.casefold() for r in unique_repos):
        unique_repos.append(requested)

    if len(unique_repos) == 1:
        infos = {unique_repos[0]: github_repo_info(repo_root, unique_repos[0])}
    else:
        with ThreadPoolExecutor(max_workers=min(4, len(unique_repos))) as pool:
            infos = dict(zip(unique_repos, pool.map(lambda r: github_repo_info(repo_root, r), unique_repos)))

    if requested:
        base_info = next((i for r, i in infos.items() if r.casefold() == requested.casefold()), None) or github_repo_info(repo_root, requested)
    else:
        base_repo = select_unique([i.root for i in infos.values()], "base repository (--repo)")
        base_info = next((i for i in infos.values() if i.name_with_owner.casefold() == base_repo.casefold()), None) or github_repo_info(repo_root, base_repo)
    base_repo = base_info.name_with_owner

    if args.base_remote:
        if remotes.get(args.base_remote, "").casefold() != base_repo.casefold():
            raise SubmitPRError(f"--base-remote {args.base_remote!r} does not point to {base_repo}")
        base_remote = args.base_remote
    else:
        base_remote = select_unique([r for r, repo in remotes.items() if repo.casefold() == base_repo.casefold()], "base remote (--base-remote)")

    current = git_out(repo_root, "branch", "--show-current") or None
    cfg = read_branch_config(repo_root, current)
    upstream = cfg.get(f"branch.{current}.remote") if current else None
    push_remote = cfg.get(f"branch.{current}.pushremote") if current else None
    push_default = cfg.get("remote.pushdefault")

    if args.head_remote:
        head_candidates = [args.head_remote]
    else:
        head_candidates = [
            c for c in (push_remote, push_default)
            if c and c in push_repos and infos[push_repos[c]].root.casefold() == base_repo.casefold()
        ][:1]
        if not head_candidates:
            head_candidates = [r for r, repo in push_repos.items() if infos[repo].root.casefold() == base_repo.casefold() and repo.casefold() != base_repo.casefold()]
        if not head_candidates and upstream in push_repos and infos[push_repos[upstream]].root.casefold() == base_repo.casefold():
            head_candidates = [upstream]
        if not head_candidates:
            head_candidates = [base_remote]
    head_remote = select_unique(head_candidates, "head remote (--head-remote)")
    if head_remote not in push_repos:
        raise SubmitPRError(f"head remote is not a GitHub remote: {head_remote}")
    head_info = infos[push_repos[head_remote]]
    if head_info.root.casefold() != base_repo.casefold():
        raise SubmitPRError(f"head repository {head_info.name_with_owner} is not in the {base_repo} fork network")

    base_branch = args.base or (cfg.get(f"branch.{current}.gh-merge-base") if current else None) or base_info.default_branch
    return RepositoryContext(
        base_repo, base_remote, base_branch, head_info.name_with_owner, head_remote,
        push_urls[head_remote], base_info.default_branch, current, base_info.viewer_permission,
    )


def validate_branch_name(branch: str, *, validated: set[str]) -> None:
    if branch in validated:
        return
    try:
        branch_policy()["validate_literal"](branch)
    except (ValueError, OSError) as err:
        raise SubmitPRError(f"invalid head branch name: {branch!r}: {err}") from err
    validated.add(branch)


def local_branch_sha(repo_root: Path, branch: str) -> str | None:
    res = run_command(["git", "rev-parse", "--verify", "--quiet", f"refs/heads/{branch}"], cwd=repo_root, check=False)
    if res.returncode == 1:
        return None
    if res.returncode != 0:
        raise SubmitPRError(f"cannot inspect local branch {branch}: {res.stderr.strip()}")
    return res.stdout.strip()


def preflight_branch_safety(context: RepositoryContext, args: argparse.Namespace, *, validated: set[str]) -> set[str]:
    branch_policy()
    protected = {context.base_branch, context.default_branch, *(b for b in args.protected_branch if b)}
    if context.current_branch in {context.base_branch, context.default_branch}:
        raise SubmitPRError(
            f"current branch {context.current_branch!r} matches protected branch; "
            "create and check out a new task branch before submitting PR."
        )
    if args.head_branch:
        validate_branch_name(args.head_branch, validated=validated)
        if args.head_branch in protected:
            raise SubmitPRError(f"head branch {args.head_branch!r} matches protected branch; choose a different task branch")
    return protected


def resolve_head_branch(
    repo_root: Path, context: RepositoryContext, protected: set[str],
    requested: str | None, head_sha: str, *, include_remote: bool, validated: set[str],
) -> tuple[str, str]:
    current = context.current_branch
    if requested:
        validate_branch_name(requested, validated=validated)
        if requested in protected:
            raise SubmitPRError(f"head branch is protected: {requested!r}")
    if current is not None and current not in protected and (branch_policy()["is_task_name"](current) or requested == current):
        if requested and requested != current:
            raise SubmitPRError(f"--head-branch {requested!r} does not match current branch {current!r}")
        validate_branch_name(current, validated=validated)
        return current, "current"
    if not requested:
        reason = "when HEAD is detached" if current is None else "on a protected or non-Conventional branch"
        raise SubmitPRError(f"--head-branch is required {reason}")

    candidate_fn = branch_policy()["candidate_name"]
    for suffix in range(1, 101):
        cand = candidate_fn(requested, suffix)
        if cand in protected:
            continue
        validate_branch_name(cand, validated=validated)
        local_sha = local_branch_sha(repo_root, cand)
        local_ok = local_sha is None or local_sha == head_sha or is_ancestor(repo_root, local_sha, head_sha)
        if not local_ok:
            continue
        remote_ok = True
        if include_remote:
            out = run_command(["git", "ls-remote", "--heads", context.head_push_url, f"refs/heads/{cand}"], cwd=repo_root).stdout.strip()
            r_sha = out.split()[0] if out else None
            if r_sha is not None and r_sha != head_sha:
                if run_command(["git", "cat-file", "-e", f"{r_sha}^{{commit}}"], cwd=repo_root, check=False).returncode != 0:
                    run_command(["git", "fetch", "--no-tags", context.head_push_url, r_sha], cwd=repo_root)
                remote_ok = is_ancestor(repo_root, r_sha, head_sha)
        if remote_ok:
            if local_sha is None:
                return cand, "created"
            return cand, "reused" if local_sha == head_sha else "updated"
    raise SubmitPRError("cannot find an available task branch name")


def ensure_commit_range(repo_root: Path, context: RepositoryContext, issue_policy: str) -> tuple[str, list[dict[str, str]], list[str]]:
    base_ref = f"refs/remotes/{context.base_remote}/{context.base_branch}"
    if run_command(["git", "show-ref", "--verify", base_ref], cwd=repo_root, check=False).returncode != 0:
        raise SubmitPRError(f"cached base {context.base_remote}/{context.base_branch} is missing; run apply or fetch it explicitly")
    if not is_ancestor(repo_root, base_ref, "HEAD"):
        raise SubmitPRError(f"HEAD does not contain {context.base_remote}/{context.base_branch}; automatic merge or rebase is disabled")
    head_sha = git_out(repo_root, "rev-parse", "HEAD")
    raw = run_command(["git", "log", "--reverse", "-z", "--format=%H%x00%s%x00%B", f"{base_ref}..HEAD"], cwd=repo_root).stdout
    if not raw:
        raise SubmitPRError(f"HEAD contains no commits beyond {context.base_remote}/{context.base_branch}")
    fields = [f for f in raw.split("\0")[:-1]] if raw.endswith("\0") else raw.split("\0")
    commits: list[dict[str, str]] = []
    for i in range(0, len(fields), 3):
        chash, subj, msg = fields[i : i + 3]
        if issue_policy == "forbid" and AUTO_CLOSE_RE.search(msg):
            raise SubmitPRError(f"commit {chash} contains a GitHub auto-closing Issue reference")
        commits.append({"hash": chash, "subject": subj})
    files = git_out(repo_root, "diff", "--name-only", f"{base_ref}...HEAD").splitlines()
    return head_sha, commits, [f for f in files if f]


def parse_status(status_text: str) -> dict[str, list[str]]:
    state: dict[str, list[str]] = {"staged": [], "unstaged": [], "untracked": []}
    for line in status_text.splitlines():
        if not line:
            continue
        path = line[3:] if len(line) > 3 else line
        if line.startswith("??"):
            state["untracked"].append(path)
        else:
            if line[0] != " ":
                state["staged"].append(path)
            if len(line) > 1 and line[1] != " ":
                state["unstaged"].append(path)
    return state


def build_plan(
    args: argparse.Namespace, repo_root: Path, context: RepositoryContext, protected: set[str],
    *, include_remote: bool, status_text: str | None = None, content: PRContent | None = None, validated: set[str],
) -> dict[str, Any]:
    content = content or prepare_content(args)
    body = render_pr_body(content)
    status = parse_status(run_command(["git", "status", "--porcelain=v1", "--untracked-files=all"], cwd=repo_root).stdout.rstrip("\n") if status_text is None else status_text)
    head_sha, commits, files = ensure_commit_range(repo_root, context, content.issue_policy)
    head_branch, branch_action = resolve_head_branch(repo_root, context, protected, args.head_branch, head_sha, include_remote=include_remote, validated=validated)
    head_owner = context.head_repository.split("/", 1)[0]
    head_query = f"{head_owner}:{head_branch}" if context.cross_repository else head_branch
    plan: dict[str, Any] = {
        "repository": context.base_repository, "base_remote": context.base_remote, "base": context.base_branch,
        "head_repository": context.head_repository, "head_remote": context.head_remote,
        "head_branch": head_branch, "head_query": head_query, "is_cross_repository": context.cross_repository,
        "current_branch": context.current_branch, "head_sha": head_sha, "branch_action": branch_action,
        "protected_branches": sorted(protected), "draft": content.draft, "issue_policy": content.issue_policy,
        "title": content.title.strip(), "body": body, "commits": commits, "files": files,
        "working_tree": status, "needs_media": content.needs_media,
    }
    if content.media_files:
        plan["pending_media"] = [{"kind": i.kind, "label": i.label} for i in content.media_files]
    return plan


def list_open_prs(repo_root: Path, repository: str, base: str, head_query: str, *, is_cross: bool, head_repo: str) -> list[dict[str, Any]]:
    if is_cross:
        payload = run_json(
            ["gh", "api", "-X", "GET", f"repos/{repository}/pulls", "-f", "state=open", "-f", f"base={base}", "-f", f"head={head_query}", "-f", "per_page=100"],
            cwd=repo_root,
        )
        matched = [
            item for item in payload
            if isinstance(item, dict) and ((item.get("head") or {}).get("repo") or {}).get("full_name", "").casefold() == head_repo.casefold()
        ]
        if len(matched) > 1:
            raise SubmitPRError("multiple open PRs exist for the same head/base")
        if not matched:
            return []
        return [run_json(["gh", "pr", "view", str(matched[0]["number"]), "--repo", repository, "--json", PR_JSON_FIELDS], cwd=repo_root)]

    payload = run_json(
        ["gh", "pr", "list", "--repo", repository, "--state", "open", "--base", base, "--head", head_query, "--limit", "100", "--json", PR_JSON_FIELDS],
        cwd=repo_root,
    )
    out = []
    for item in payload:
        if not isinstance(item, dict) or item.get("headRefName") != head_query or bool(item.get("isCrossRepository")) != is_cross:
            continue
        owner = (item.get("headRepositoryOwner") or {}).get("login")
        name = (item.get("headRepository") or {}).get("name")
        if owner and name and f"{owner}/{name}".casefold() != head_repo.casefold():
            continue
        out.append(item)
    return out


def verify_pr(pr: dict[str, Any], plan: dict[str, Any], *, require_head_sha: bool = True, check_body: bool = True) -> None:
    expected = {
        "state": "OPEN", "baseRefName": plan["base"], "headRefName": plan["head_branch"],
        "title": plan["title"], "isDraft": plan["draft"], "isCrossRepository": plan["is_cross_repository"],
    }
    if require_head_sha:
        expected["headRefOid"] = plan["head_sha"]
    mismatches = [f"{k}: expected {v!r}, got {pr.get(k)!r}" for k, v in expected.items() if pr.get(k) != v]
    num = pr.get("number")
    if type(num) is not int or num < 1 or pr.get("url") != f"https://github.com/{plan['repository']}/pull/{num}":
        mismatches.append("PR number/URL mismatch")
    if check_body:
        actual_body = pr.get("body")
        if not isinstance(actual_body, str) or actual_body.replace("\r\n", "\n").rstrip() != plan["body"].replace("\r\n", "\n").rstrip():
            mismatches.append("body differs from the generated PR body")
    if plan["issue_policy"] == "forbid" and pr.get("closingIssuesReferences") != []:
        mismatches.append("closingIssuesReferences is missing or not empty")
    exp_owner, exp_name = plan["head_repository"].split("/", 1)
    if (pr.get("headRepositoryOwner") or {}).get("login") != exp_owner or (pr.get("headRepository") or {}).get("name") != exp_name:
        mismatches.append("head repository mismatch")
    if mismatches:
        raise SubmitPRError("existing or created PR failed verification:\n- " + "\n- ".join(mismatches))


def validate_attachments(files: Sequence[MediaAttachment], viewer_perm: str | None) -> None:
    if viewer_perm is not None and viewer_perm not in UPLOAD_PERMISSIONS:
        raise SubmitPRError(f"gh pr create --attach requires write access (viewerPermission={viewer_perm})")
    if len({Path(i.source).resolve() for i in files}) != len(files):
        raise SubmitPRError("the same file cannot be attached twice")
    for item in files:
        p = Path(item.source)
        if not p.is_file() or p.stat().st_size <= 0:
            raise SubmitPRError(f"{item.kind} file is missing or empty: {item.source}")


def push_head_branch(repo_root: Path, context: RepositoryContext, branch: str, head_sha: str) -> str:
    out = run_command(["git", "ls-remote", "--heads", context.head_push_url, f"refs/heads/{branch}"], cwd=repo_root).stdout.strip()
    remote_sha = out.split()[0] if out else None
    if remote_sha == head_sha:
        return "reused"
    if remote_sha is not None:
        if run_command(["git", "cat-file", "-e", f"{remote_sha}^{{commit}}"], cwd=repo_root, check=False).returncode != 0:
            run_command(["git", "fetch", "--no-tags", context.head_push_url, remote_sha], cwd=repo_root)
        if not is_ancestor(repo_root, remote_sha, head_sha):
            raise SubmitPRError(f"remote branch {context.head_remote}/{branch} diverged; force push is disabled")
        action = "updated"
    else:
        action = "created"
    run_command(["git", "push", "--no-follow-tags", context.head_push_url, f"{head_sha}:refs/heads/{branch}"], cwd=repo_root)
    return action


def ensure_local_branch(repo_root: Path, current: str | None, branch: str, head_sha: str) -> str:
    if current == branch:
        return "current"
    existing = local_branch_sha(repo_root, branch)
    if existing is None:
        run_command(["git", "branch", branch, head_sha], cwd=repo_root)
        return "created"
    if existing == head_sha:
        return "reused"
    if not is_ancestor(repo_root, existing, head_sha):
        raise SubmitPRError(f"local branch {branch} diverged: {existing}")
    run_command(["git", "branch", "-f", branch, head_sha], cwd=repo_root)
    return "updated"


def preflight_command(args: argparse.Namespace, repo_root: Path) -> dict[str, Any]:
    with optional_git_locks():
        context = resolve_repository_context(args, repo_root)
        protected = preflight_branch_safety(context, args, validated=set())
    return {
        "mode": "preflight", "repository": context.base_repository, "base_remote": context.base_remote,
        "base": context.base_branch, "default_branch": context.default_branch,
        "head_repository": context.head_repository, "head_remote": context.head_remote,
        "head_branch": args.head_branch, "current_branch": context.current_branch,
        "protected_branches": sorted(protected), "status": "passed",
    }


def plan_command(args: argparse.Namespace, repo_root: Path) -> dict[str, Any]:
    with optional_git_locks():
        context = resolve_repository_context(args, repo_root)
        validated: set[str] = set()
        protected = preflight_branch_safety(context, args, validated=validated)
        plan = build_plan(args, repo_root, context, protected, include_remote=False, validated=validated)
    action = plan.pop("branch_action")
    plan["planned_branch_action"] = {"created": "would-create", "updated": "would-update", "reused": "would-reuse", "current": "current"}[action]
    plan["mode"] = "plan"
    return plan


def apply_command(args: argparse.Namespace, repo_root: Path) -> dict[str, Any]:
    if run_command(["git", "status", "--porcelain=v1", "--untracked-files=all"], cwd=repo_root).stdout.strip():
        raise SubmitPRError("apply requires a clean working tree; commit staged content and preserve unstaged/untracked files")
    content = prepare_content(args)
    files = content.media_files
    validated: set[str] = set()
    context = resolve_repository_context(args, repo_root)
    protected = preflight_branch_safety(context, args, validated=validated)

    # Fetch base first so ensure_commit_range sees the exact remote base.
    run_command(["git", "fetch", "--no-tags", context.base_remote, f"refs/heads/{context.base_branch}:refs/remotes/{context.base_remote}/{context.base_branch}"], cwd=repo_root)
    plan = build_plan(args, repo_root, context, protected, include_remote=True, status_text="", content=content, validated=validated)
    if args.expected_head_sha and plan["head_sha"] != args.expected_head_sha:
        raise SubmitPRError(f"HEAD changed after preview: expected {args.expected_head_sha}, got {plan['head_sha']}")

    open_prs = list_open_prs(repo_root, plan["repository"], plan["base"], plan["head_query"], is_cross=plan["is_cross_repository"], head_repo=plan["head_repository"])
    if len(open_prs) > 1:
        raise SubmitPRError("multiple open PRs exist for the same head/base")
    if open_prs:
        verify_pr(open_prs[0], plan, require_head_sha=False, check_body=not files)
    elif files:
        validate_attachments(files, context.base_viewer_permission)

    branch_action = ensure_local_branch(repo_root, plan["current_branch"], plan["head_branch"], plan["head_sha"])
    push_action = push_head_branch(repo_root, context, plan["head_branch"], plan["head_sha"])

    warning = ""
    if open_prs:
        pr = open_prs[0]
        pr_action = "reused"
        if pr.get("headRefOid") != plan["head_sha"]:
            pr = run_json(["gh", "pr", "view", str(pr["number"]), "--repo", plan["repository"], "--json", PR_JSON_FIELDS], cwd=repo_root)
        verify_pr(pr, plan, require_head_sha=True, check_body=not files)
    else:
        upload_body = render_pr_body(content, attach_on_create=True) if files else plan["body"]
        with tempfile.TemporaryDirectory(prefix="submit-pr-") as tmpdir:
            body_file = Path(tmpdir) / "body.md"
            body_file.write_text(upload_body, encoding="utf-8")
            cmd = [
                "gh", "pr", "create", "--repo", plan["repository"], "--base", plan["base"],
                "--head", plan["head_query"], "--title", plan["title"], "--body-file", str(body_file),
                *(["--draft"] if plan["draft"] else []),
            ]
            attach_dir = Path(tmpdir) / "attachments"
            if files:
                attach_dir.mkdir()
            for idx, item in enumerate(files, start=1):
                staged = attach_dir / f"attachment-{idx}{Path(item.source).suffix.lower()}"
                shutil.copyfile(item.source, staged)
                cmd.extend(("--attach", f"{staged}#{item.label}" if item.kind == "screenshot" else str(staged)))
            res = run_command(cmd, cwd=repo_root, check=not files)
        url = res.stdout.strip().splitlines()[-1] if res.stdout.strip() else ""
        if not re.fullmatch(rf"https://github\.com/{re.escape(plan['repository'])}/pull/[1-9]\d*", url):
            raise SubmitPRError(f"gh pr create did not return a PR URL: {res.stderr.strip()}")
        if res.returncode != 0:
            warning = res.stderr.strip()
        pr = run_json(["gh", "pr", "view", url, "--repo", plan["repository"], "--json", PR_JSON_FIELDS], cwd=repo_root)
        verify_pr(pr, plan, require_head_sha=True, check_body=not files)
        pr_action = "created"

    result: dict[str, Any] = {
        "mode": "apply", "repository": plan["repository"], "base_remote": plan["base_remote"], "base": plan["base"],
        "head_repository": plan["head_repository"], "head_remote": plan["head_remote"],
        "head": plan["head_branch"], "head_sha": plan["head_sha"],
        "is_cross_repository": plan["is_cross_repository"], "draft": plan["draft"], "issue_policy": plan["issue_policy"],
        "branch_action": branch_action, "push_action": push_action, "pr_action": pr_action,
        "pr_number": pr.get("number"), "pr_url": pr.get("url"),
        "pr_verification": {"status": "passed", "state": pr.get("state"), "title": pr.get("title"), "head_sha": pr.get("headRefOid")},
        "needs_media": content.media_incomplete or (content.ui_change and not content.media and not files),
    }
    if warning:
        result["attachment_warning"] = warning
    return result


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Preflight, plan, or submit a GitHub PR from the current checkout.")
    subs = parser.add_subparsers(dest="command", required=True)
    for cmd in ("preflight", "plan", "apply"):
        sub = subs.add_parser(cmd)
        for flag in ("--repo", "--repo-root", "--base", "--base-remote", "--head-remote", "--head-branch"):
            sub.add_argument(flag)
        sub.add_argument("--protected-branch", action="append", default=[])
        if cmd == "preflight":
            continue
        for flag in ("--title", "--context", "--changes", "--verification"):
            sub.add_argument(flag, required=True)
        sub.add_argument("--issue", action="append", default=[])
        sub.add_argument("--related-pr", action="append", nargs=2, default=[])
        sub.add_argument("--issue-policy", choices=("neutral", "allow", "forbid"), default="neutral")
        sub.add_argument("--ui-change", action="store_true")
        for opt in ("screenshot", "video"):
            sub.add_argument(f"--{opt}", action=AppendMedia, dest="media", nargs=2, default=[])
            sub.add_argument(f"--{opt}-file", action=AppendMedia, dest="media_files", nargs=2, default=[])
        sub.add_argument("--screenshots-incomplete", action="store_true")
        sub.add_argument("--media-incomplete", action="store_true")
        sub.add_argument("--draft", action="store_true")
        if cmd == "apply":
            sub.add_argument("--expected-head-sha")
    return parser


def main() -> int:
    try:
        args = build_parser().parse_args()
        cwd = Path(args.repo_root).resolve() if args.repo_root else Path.cwd()
        repo_root = Path(git_out(cwd, "rev-parse", "--show-toplevel")).resolve()
        handlers = {"preflight": preflight_command, "plan": plan_command, "apply": apply_command}
        print(json.dumps(handlers[args.command](args, repo_root), ensure_ascii=False, indent=2, sort_keys=True))
        return 0
    except SubmitPRError as err:
        print(f"submit-pr: error: {err}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

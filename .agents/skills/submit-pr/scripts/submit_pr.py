#!/usr/bin/env python3
"""Plan and safely create or reuse a GitHub pull request from any Git checkout."""

from __future__ import annotations

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass, replace
import difflib
from functools import lru_cache
import hashlib
import http.client
import json
import mimetypes
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any, Iterator, Sequence
from urllib.parse import urlencode, urlsplit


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
PR_VIEW_FIELDS = f"{PR_JSON_FIELDS},updatedAt,baseRefOid,mergeable,commits,files"
SECTION_HEADING_KEYS = {
    "为什么修改 / why": "context",
    "主要变更 / key changes": "changes",
    "agent 验证 / agent verification": "verification",
    "人工验证 / manual verification": "manual_verification",
    "效果演示 / demo": "media",
    "关联 issue 与 pr / related issues & prs": "issues",
    "背景 / context": "context",
    "变更内容 / changes": "changes",
    "关联 issue / linked issues": "issues",
    "验证 / verification": "verification",
    "截图 / screenshots": "media",
    "验证附件 / verification media": "media",
}
FENCE_LINE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
HEADING2_RE = re.compile(r"^ {0,3}##(?:[ \t]+(.*?))?[ \t]*$")
BACKTICK_TOKEN_RE = re.compile(r"`([^`\n]+)`")
PATH_SUFFIX_RE = re.compile(r"\.(?:py|swift|m|mm|h|hpp|c|cpp|ts|tsx|js|jsx|md|json|ya?ml|sh|toml|txt)$", re.IGNORECASE)
IDENT_TOKEN_RE = re.compile(r"^(?:[A-Za-z_][A-Za-z0-9_]{3,}|[A-Za-z0-9_]+\.[A-Za-z0-9_]+)$")
TITLE_RE = re.compile(
    r"^(?:feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)"
    r"(?:\([^()\s]+\))?!?:\s+\S.*$"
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
    after: str | None = None


class AppendMedia(argparse.Action):
    """Keep argument order when image, video, and compare flags share a destination."""

    def __call__(self, parser: Any, ns: argparse.Namespace, values: Sequence[str], option_string: str | None = None) -> None:
        if option_string in ("--compare", "--compare-file"):
            kind = "compare"
            label, before, after = values
            item = MediaAttachment(
                kind,
                label.strip(),
                before.strip() if self.dest == "media" else before,
                after.strip() if self.dest == "media" else after,
            )
        else:
            kind = "video" if option_string in ("--video", "--video-file") else "screenshot"
            label, source = values
            item = MediaAttachment(kind, label.strip(), source.strip() if self.dest == "media" else source)
        items = getattr(ns, self.dest)
        setattr(ns, self.dest, [*items, item])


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
    manual_verification: str = ""
    historical_prs: tuple[tuple[str, str], ...] = ()
    body_override: str | None = None

    @property
    def needs_media(self) -> bool:
        if self.body_override is not None:
            return self.media_incomplete or body_needs_media(self.body_override, self.ui_change)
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
    base_explicit: bool = True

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


COMMAND_TIMEOUT_SECONDS = 120


def run_command(
    cmd: Sequence[str], *, cwd: Path, check: bool = True, timeout: int = COMMAND_TIMEOUT_SECONDS,
) -> subprocess.CompletedProcess[str]:
    try:
        res = subprocess.run(list(cmd), cwd=cwd, check=False, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as err:
        raise SubmitPRError(f"command failed: {' '.join(cmd)}\n{err}") from err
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


def normalize_newlines(text: str) -> str:
    return text.replace("\r\n", "\n").replace("\r", "\n")


def body_fingerprint(body: str) -> str:
    return hashlib.sha256(body.encode("utf-8")).hexdigest()


def bodies_equal(left: str, right: str) -> bool:
    ln = normalize_newlines(left)
    rn = normalize_newlines(right)
    if ln.endswith("\n"):
        ln = ln[:-1]
    if rn.endswith("\n"):
        rn = rn[:-1]
    return ln == rn


def validate_title_text(title: str) -> str:
    cleaned = title.strip()
    if not cleaned or "\n" in cleaned or "\r" in cleaned or len(cleaned) > 256:
        raise SubmitPRError("PR title must be a non-empty single line <= 256 characters")
    if TITLE_RE.fullmatch(cleaned) is None:
        raise SubmitPRError("PR title must use Angular-style type(scope): subject")
    return cleaned


def _validate_https_url(url: str, kind: str) -> None:
    try:
        parsed = urlsplit(url)
        ok = parsed.scheme == "https" and bool(parsed.hostname) and parsed.username is None and parsed.password is None
    except ValueError:
        ok = False
    if not ok or re.search(r"[\s\x00-\x1f\x7f<>\\|]", url):
        raise SubmitPRError(f"{kind} URL must be a valid HTTPS URL")


def validate_issues_and_media(
    issues: Sequence[str],
    related_prs: Sequence[tuple[str, str]],
    media: Sequence[MediaAttachment],
) -> None:
    seen: set[str] = set()
    for issue in issues:
        validate_single_line(issue, "linked Issue")
        ref = issue.split(maxsplit=1)[0]
        if not any(p.fullmatch(ref) for p in ISSUE_RES):
            raise SubmitPRError(f"unsupported linked Issue reference: {issue!r}")
        key = ref.rstrip("/").casefold()
        if key in seen:
            raise SubmitPRError("duplicate linked Issue reference")
        seen.add(key)

    seen.clear()
    for url, rel in related_prs:
        if RELATED_PR_RE.fullmatch(url) is None:
            raise SubmitPRError(f"expected a GitHub pull request URL: {url!r}")
        validate_single_line(rel, "PR relationship")
        key = url.rstrip("/").casefold()
        if key in seen:
            raise SubmitPRError("duplicate related PR reference")
        seen.add(key)

    for item in media:
        validate_single_line(item.label, f"{item.kind} label")
        if item.kind == "compare":
            if not item.after:
                raise SubmitPRError("compare requires both before and after URLs")
            _validate_https_url(item.source, "compare before")
            _validate_https_url(item.after, "compare after")
            if item.source == item.after:
                raise SubmitPRError("compare before and after URLs must differ")
        else:
            _validate_https_url(item.source, item.kind)


def validate_content(content: PRContent) -> None:
    title = validate_title_text(content.title)
    if content.issue_policy == "forbid" and AUTO_CLOSE_RE.search(title):
        raise SubmitPRError("PR title contains a GitHub auto-closing Issue reference")
    if content.body_override is not None:
        if not content.body_override.strip():
            raise SubmitPRError("PR body must not be empty")
        if content.issue_policy == "forbid" and AUTO_CLOSE_RE.search(content.body_override):
            raise SubmitPRError("PR body contains a GitHub auto-closing Issue reference")
        return
    for field in ("context", "changes", "verification"):
        if not getattr(content, field).strip():
            raise SubmitPRError(f"PR {field} must not be empty")
    validate_issues_and_media(content.issues, content.related_prs + content.historical_prs, content.media)


def render_issue_links(issues: Sequence[str], related_prs: Sequence[tuple[str, str]]) -> str:
    links = [f"- {' — '.join(issue.split(maxsplit=1))}" for issue in issues]
    links.extend(f"- {url} — {rel}" for url, rel in related_prs)
    return "\n".join(links)


def attachment_path(index: int, source: str) -> str:
    # gh resolves inline references relative to --body-file before appending unmatched files.
    return f"attachments/attachment-{index}{Path(source).suffix.lower()}"


def expand_attachment_files(files: Sequence[MediaAttachment]) -> tuple[MediaAttachment, ...]:
    expanded: list[MediaAttachment] = []
    for item in files:
        if item.kind == "compare":
            if item.after is None:
                raise SubmitPRError("compare-file requires both before and after files")
            expanded.append(MediaAttachment("screenshot", f"{item.label} - Before", item.source))
            expanded.append(MediaAttachment("screenshot", f"{item.label} - After", item.after))
        else:
            expanded.append(item)
    return tuple(expanded)


def _render_compare_table(raw_label: str, before_dest: str, after_dest: str) -> str:
    heading_label = re.sub(r"([\\\[\]])", r"\\\1", raw_label)
    cell_label = re.sub(r"([\\\[\]|])", r"\\\1", raw_label)
    return (
        f"**{heading_label}**\n\n"
        "| 修改前 / Before | 修改后 / After |\n"
        "| :---: | :---: |\n"
        f"| ![{cell_label} - Before]({before_dest}) | ![{cell_label} - After]({after_dest}) |"
    )


def render_demo(content: PRContent) -> str:
    items = []
    file_index = 1
    for is_file, group in ((False, content.media), (True, content.media_files)):
        for item in group:
            if item.kind == "compare":
                if item.after is None:
                    raise SubmitPRError("compare requires both before and after sources")
                if is_file:
                    before_dest = attachment_path(file_index, item.source)
                    after_dest = attachment_path(file_index + 1, item.after)
                    file_index += 2
                else:
                    before_dest = f"<{item.source}>"
                    after_dest = f"<{item.after}>"
                items.append(_render_compare_table(item.label, before_dest, after_dest))
                continue
            label = re.sub(r"([\\\[\]])", r"\\\1", item.label)
            if is_file:
                path = attachment_path(file_index, item.source)
                file_index += 1
                embed = f"![{label}]({path})" if item.kind == "screenshot" else f"![]({path})"
            elif item.kind == "screenshot":
                embed = f"![{label}](<{item.source}>)"
            elif re.fullmatch(r"https://github\.com/user-attachments/assets/[A-Za-z0-9-]+", item.source):
                embed = item.source
            else:
                items.append(f"[{label}](<{item.source}>)")
                continue
            items.append(f"**{label}**\n\n{embed}")
    if len(items) > 3:
        extra = "\n\n".join(items[3:])
        items[3:] = [f"<details><summary>更多演示 / More demos</summary>\n\n{extra}\n\n</details>"]
    if content.media_incomplete or (content.ui_change and not items):
        items.append(UI_MEDIA_NOTICE)
    return "\n\n".join(items)


def render_pr_body(content: PRContent) -> str:
    validate_content(content)
    if content.body_override is not None:
        return content.body_override
    links = render_issue_links(content.issues, content.related_prs)
    if content.historical_prs:
        history = render_issue_links((), content.historical_prs)
        links += f"\n\n<details><summary>历史参考 / History</summary>\n\n{history}\n\n</details>"
    values = {
        "context": content.context.strip(),
        "changes": content.changes.strip(),
        "verification_summary": content.verification.strip(),
        "optional_manual_steps": content.manual_verification.strip(),
        "media": render_demo(content),
        "issues": links.strip() or "N/A",
    }
    template = TEMPLATE_PATH.read_text(encoding="utf-8")
    template = re.sub(r"^<!--.*?-->\n", "", template, flags=re.MULTILINE | re.DOTALL)
    sections = []
    for block in template.strip().split("\n\n## "):
        heading, placeholder = block.split("\n\n")
        value = values[placeholder.removeprefix("{{").removesuffix("}}")]
        if value:
            sections.append(f"{heading}\n\n{value}")
    body = "\n\n## ".join(sections) + "\n"
    if content.issue_policy == "forbid" and AUTO_CLOSE_RE.search(body):
        raise SubmitPRError("PR body contains a GitHub auto-closing Issue reference")
    return body


def prepare_content(args: argparse.Namespace) -> PRContent:
    if getattr(args, "body_file", None) is not None:
        return PRContent(
            title=args.title, context="", changes="", verification="",
            issues=(), ui_change=args.ui_change, draft=args.draft,
            issue_policy=args.issue_policy,
            media_incomplete=args.screenshots_incomplete or args.media_incomplete,
            body_override=_read_body_file(args.body_file),
        )
    files = tuple(args.media_files)
    expanded_files = expand_attachment_files(files)
    if len(expanded_files) > 50:
        raise SubmitPRError("at most 50 files can be attached with --screenshot-file, --video-file, and --compare-file")
    for item in files:
        validate_single_line(item.label, f"{item.kind} label")
        if item.kind == "compare" and item.source == item.after:
            raise SubmitPRError("compare-file before and after paths must differ")
        if args.issue_policy == "forbid" and AUTO_CLOSE_RE.search(item.label):
            raise SubmitPRError(f"{item.kind} label contains a GitHub auto-closing Issue reference")
    for item in expanded_files:
        exts = VIDEO_EXTS if item.kind == "video" else IMAGE_EXTS
        if Path(item.source).suffix.lower() not in exts:
            raise SubmitPRError(f"unsupported {item.kind} file type: {item.source}")
    if len({(item.kind, item.label) for item in expanded_files}) != len(expanded_files):
        raise SubmitPRError("attachment file labels must be distinct within each media type")

    media = tuple(args.media)
    return PRContent(
        title=args.title, context=args.context, changes=args.changes, verification=args.verification,
        issues=tuple(i.strip() for i in args.issue), ui_change=args.ui_change, draft=args.draft,
        issue_policy=args.issue_policy, related_prs=tuple((u.strip(), r.strip()) for u, r in args.related_pr),
        media=media, media_files=files,
        media_incomplete=args.screenshots_incomplete or args.media_incomplete,
        manual_verification=args.manual_verification or "",
        historical_prs=tuple((u.strip(), r.strip()) for u, r in args.historical_pr),
    )


@dataclass(frozen=True)
class PRSection:
    heading_line: str
    title: str
    key: str | None
    raw_after: str
    content_start: int

    @property
    def content(self) -> str:
        return normalize_newlines(self.raw_after).strip("\n")


@dataclass(frozen=True)
class ParsedPRBody:
    preamble: str
    sections: tuple[PRSection, ...]
    duplicate_keys: tuple[str, ...]

    @property
    def is_template(self) -> bool:
        return not self.duplicate_keys and any(s.key is not None for s in self.sections)

    def by_key(self) -> dict[str, PRSection]:
        return {s.key: s for s in self.sections if s.key is not None}


def _iter_body_lines(body: str) -> Iterator[tuple[int, str, bool]]:
    """Yield (offset, line_without_eol, is_visible) skipping fenced code blocks and HTML comment blocks."""
    in_fence: tuple[str, int] | None = None
    in_comment = False
    for lm in re.finditer(r"[^\r\n]*(?:\r\n|\n|\r|$)", body):
        chunk = lm.group(0)
        if not chunk and lm.start() == len(body):
            break
        line = chunk.rstrip("\r\n")
        if in_comment:
            in_comment = "-->" not in line
            yield lm.start(), line, False
            continue
        fm = FENCE_LINE_RE.match(line)
        if fm and (in_fence is not None or not (fm.group(1)[0] == "`" and "`" in line[fm.end():])):
            marker, trailing = fm.group(1), line[fm.end():]
            if in_fence is None:
                in_fence = (marker[0], len(marker))
                yield lm.start(), line, False
                continue
            if marker[0] == in_fence[0] and len(marker) >= in_fence[1] and not trailing.strip():
                in_fence = None
                yield lm.start(), line, False
                continue
        if in_fence is not None:
            yield lm.start(), line, False
            continue
        if line.lstrip().startswith("<!--"):
            in_comment = "-->" not in line
            yield lm.start(), line, False
            continue
        yield lm.start(), line, True


def parse_pr_body(body: str) -> ParsedPRBody:
    matches: list[tuple[int, int, str, str, str | None]] = []
    for offset, line, visible in _iter_body_lines(body):
        if visible and (hm := HEADING2_RE.match(line)):
            raw_heading = hm.group(1) or ""
            title = re.sub(r"(?:^|[ \t]+)#+$", "", raw_heading).strip()
            if title:
                key = SECTION_HEADING_KEYS.get(title.casefold())
                matches.append((offset, offset + len(line), line, title, key))
    if not matches:
        return ParsedPRBody(body, (), ())
    preamble = body[: matches[0][0]]
    sections: list[PRSection] = []
    seen_keys: set[str] = set()
    dup_keys: list[str] = []
    for idx, (_, line_end, heading_line, title, key) in enumerate(matches):
        next_start = matches[idx + 1][0] if idx + 1 < len(matches) else len(body)
        sections.append(PRSection(heading_line, title, key, body[line_end:next_start], line_end))
        if key is not None:
            if key in seen_keys and key not in dup_keys:
                dup_keys.append(key)
            seen_keys.add(key)
    return ParsedPRBody(preamble, tuple(sections), tuple(dup_keys))


def extract_media_summary(media_text: str) -> dict[str, Any]:
    images = [
        {"label": m.group(1), "url": m.group(2)}
        for m in re.finditer(r"!\[([^\]\\]*(?:\\.[^\]\\]*)*)\]\(<?(https://[^)\s>]+)>?\)", media_text)
    ]
    all_urls = list(dict.fromkeys(re.findall(r"https://[^\s)>]+", media_text)))
    return {
        "images": images,
        "urls": all_urls,
        "has_incomplete_notice": UI_SCREENSHOT_NOTICE in media_text or UI_MEDIA_NOTICE in media_text,
        "is_na": media_text.strip().upper() == "N/A",
    }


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
    parent_info = payload.get("parent") or {}
    parent = parent_info.get("nameWithOwner")
    owner = (parent_info.get("owner") or {}).get("login")
    if not parent and owner and parent_info.get("name"):
        parent = f"{owner}/{parent_info['name']}"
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
    requested = args.repo or os.environ.get("GH_REPO")
    current = git_out(repo_root, "branch", "--show-current") or None
    cfg = read_branch_config(repo_root, current)
    upstream = cfg.get(f"branch.{current}.remote") if current else None
    push_remote = cfg.get(f"branch.{current}.pushremote") if current else None
    push_default = cfg.get("remote.pushdefault")

    infos_by_key: dict[str, RepositoryInfo] = {}
    attempted: set[str] = set()
    first_error: SubmitPRError | None = None

    def fetch_infos(targets: Sequence[str], *, ignore_errors: bool = False) -> None:
        nonlocal first_error
        todo = list(dict.fromkeys(
            r for r in targets
            if r and r.casefold() not in infos_by_key and (not ignore_errors or r.casefold() not in attempted)
        ))
        if not todo:
            return

        def _query(repo: str) -> tuple[str, RepositoryInfo | None, SubmitPRError | None]:
            try:
                return repo, github_repo_info(repo_root, repo), None
            except SubmitPRError as err:
                if ignore_errors:
                    return repo, None, err
                raise

        if len(todo) == 1:
            results = [_query(todo[0])]
        else:
            with ThreadPoolExecutor(max_workers=min(4, len(todo))) as pool:
                results = list(pool.map(_query, todo))
        for repo, info, err in results:
            attempted.add(repo.casefold())
            if err is not None and first_error is None:
                first_error = err
            if info is not None:
                infos_by_key[repo.casefold()] = info
                infos_by_key[info.name_with_owner.casefold()] = info

    def info_for(repo: str | None) -> RepositoryInfo | None:
        return infos_by_key.get(repo.casefold()) if repo else None

    # Query only explicitly requested or high-signal remotes first so extra contributor remotes
    # (e.g. from PR reviews) do not cause O(remotes) API calls or fail on deleted forks.
    priority_remotes = [
        r for r in (args.base_remote, args.head_remote, push_remote, push_default, upstream, "upstream", "origin")
        if r and (r in remotes or r in push_repos)
    ]
    priority_repos = [
        *( [requested] if requested else [] ),
        *(remotes[r] for r in priority_remotes if r in remotes),
        *(push_repos[r] for r in priority_remotes if r in push_repos),
    ]
    if priority_repos:
        fetch_infos(priority_repos, ignore_errors=False)
    else:
        all_repos = list(dict.fromkeys([*remotes.values(), *push_repos.values()]))
        fetch_infos(all_repos, ignore_errors=True)
        if not infos_by_key and first_error is not None:
            raise first_error

    if requested:
        base_info = info_for(requested)
        if base_info is None:
            fetch_infos([requested], ignore_errors=False)
            base_info = info_for(requested)
        assert base_info is not None
    else:
        base_repo = select_unique([i.root for i in infos_by_key.values()], "base repository (--repo)")
        base_info = info_for(base_repo)
        if base_info is None:
            fetch_infos([base_repo], ignore_errors=False)
            base_info = info_for(base_repo)
        assert base_info is not None
    base_repo = base_info.name_with_owner

    if args.base_remote:
        if remotes.get(args.base_remote, "").casefold() != base_repo.casefold():
            raise SubmitPRError(f"--base-remote {args.base_remote!r} does not point to {base_repo}")
        base_remote = args.base_remote
    else:
        base_remote = select_unique([r for r, repo in remotes.items() if repo.casefold() == base_repo.casefold()], "base remote (--base-remote)")

    if args.head_remote:
        if args.head_remote not in push_repos:
            raise SubmitPRError(f"head remote is not a GitHub remote: {args.head_remote}")
        fetch_infos([push_repos[args.head_remote]], ignore_errors=False)
        head_candidates = [args.head_remote]
    else:
        head_candidates = [
            c for c in (push_remote, push_default)
            if c and c in push_repos and (ci := info_for(push_repos[c])) is not None and ci.root.casefold() == base_repo.casefold()
        ][:1]
        if not head_candidates:
            # Prefer a writable fork already in priority infos before scanning unrelated remotes.
            def _is_writable_fork(info: RepositoryInfo | None) -> bool:
                if info is None or info.root.casefold() != base_repo.casefold() or info.name_with_owner.casefold() == base_repo.casefold():
                    return False
                return info.viewer_permission is None or info.viewer_permission in UPLOAD_PERMISSIONS

            head_candidates = [r for r, repo in push_repos.items() if _is_writable_fork(info_for(repo))]
            # When the base repo is read-only, scan remaining remotes for a writable fork before falling back to upstream.
            if not head_candidates and base_info.viewer_permission is not None and base_info.viewer_permission not in UPLOAD_PERMISSIONS:
                remaining = [repo for repo in push_repos.values() if repo.casefold() not in infos_by_key]
                fetch_infos(remaining, ignore_errors=True)
                head_candidates = [r for r, repo in push_repos.items() if _is_writable_fork(info_for(repo))]
        if not head_candidates and upstream in push_repos and (ui := info_for(push_repos[upstream])) is not None and ui.root.casefold() == base_repo.casefold():
            head_candidates = [upstream]
        if not head_candidates:
            head_candidates = [base_remote]
    head_remote = select_unique(head_candidates, "head remote (--head-remote)")
    if head_remote not in push_repos:
        raise SubmitPRError(f"head remote is not a GitHub remote: {head_remote}")
    head_info = info_for(push_repos[head_remote])
    if head_info is None:
        fetch_infos([push_repos[head_remote]], ignore_errors=False)
        head_info = info_for(push_repos[head_remote])
    assert head_info is not None
    if head_info.root.casefold() != base_repo.casefold():
        raise SubmitPRError(f"head repository {head_info.name_with_owner} is not in the {base_repo} fork network")

    base_branch = args.base or (cfg.get(f"branch.{current}.gh-merge-base") if current else None)
    base_explicit = base_branch is not None
    return RepositoryContext(
        base_repo, base_remote, base_branch or base_info.default_branch, head_info.name_with_owner, head_remote,
        push_urls[head_remote], base_info.default_branch, current, base_info.viewer_permission, base_explicit,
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


POLL_DELAY_SECONDS = 0.4


def resolve_head_branch(
    repo_root: Path, context: RepositoryContext, protected: set[str],
    requested: str | None, head_sha: str, *, include_remote: bool, validated: set[str], allow_suffix: bool = True,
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
    max_suffix = 100 if allow_suffix else 1
    remote_heads = {}
    if include_remote:
        patterns = [f"refs/heads/{requested}"]
        if allow_suffix:
            patterns.append(f"refs/heads/{requested}-*")
        refs = run_command(["git", "ls-remote", "--heads", context.head_push_url, *patterns], cwd=repo_root)
        remote_heads = {ref: oid for oid, ref in (line.split("\t") for line in refs.stdout.splitlines())}
    for suffix in range(1, max_suffix + 1):
        cand = candidate_fn(requested, suffix)
        if cand in protected:
            continue
        validate_branch_name(cand, validated=validated)
        local_sha = local_branch_sha(repo_root, cand)
        local_ok = local_sha is None or local_sha == head_sha or is_ancestor(repo_root, local_sha, head_sha)
        if not local_ok:
            continue
        remote_sha = remote_heads.get(f"refs/heads/{cand}")
        if remote_sha and remote_sha != head_sha:
            # Never fetch during preview. Unknown tips cannot be assumed safe to advance.
            if run_command(["git", "cat-file", "-e", f"{remote_sha}^{{commit}}"], cwd=repo_root, check=False).returncode:
                if allow_suffix:
                    raise SubmitPRError(f"remote tip for {cand!r} unavailable locally; fetch it explicitly and re-plan")
                # Only apply --update-existing checks the remote with suffixes disabled.
                run_command(["git", "fetch", "--no-tags", context.head_push_url, remote_sha], cwd=repo_root)
            if not is_ancestor(repo_root, remote_sha, head_sha):
                continue
        if local_sha is None:
            return cand, "created"
        return cand, "reused" if local_sha == head_sha else "updated"
    raise SubmitPRError("requested head branch diverged locally or remotely" if not allow_suffix else "cannot find an available task branch name")


def ensure_commit_range(
    repo_root: Path, context: RepositoryContext, issue_policy: str, *, existing_pr: bool = False,
) -> tuple[str, str, str, list[dict[str, str]], list[str]]:
    base_ref = f"refs/remotes/{context.base_remote}/{context.base_branch}"
    if run_command(["git", "show-ref", "--verify", base_ref], cwd=repo_root, check=False).returncode != 0:
        raise SubmitPRError(f"cached base {context.base_remote}/{context.base_branch} is missing; run apply or fetch it explicitly")
    base_sha = git_out(repo_root, "rev-parse", base_ref)
    head_sha = git_out(repo_root, "rev-parse", "HEAD")
    merge_base = base_sha
    if existing_pr:
        bases = run_command(["git", "merge-base", "--all", base_sha, head_sha], cwd=repo_root, check=False)
        if bases.returncode or len(bases.stdout.splitlines()) != 1:
            raise SubmitPRError(f"expected a unique merge-base for {base_sha} and {head_sha}; check history: {bases.stderr.strip()}")
        merge_base = bases.stdout.strip()
    elif not is_ancestor(repo_root, base_sha, head_sha):
        raise SubmitPRError(f"HEAD does not contain {context.base_remote}/{context.base_branch}; automatic merge or rebase is disabled")
    raw = run_command(["git", "log", "--reverse", "-z", "--format=%H%x00%s%x00%B", f"{base_sha}..{head_sha}"], cwd=repo_root).stdout
    if not raw:
        raise SubmitPRError(f"HEAD contains no commits beyond {context.base_remote}/{context.base_branch}")
    fields = [f for f in raw.split("\0")[:-1]] if raw.endswith("\0") else raw.split("\0")
    commits: list[dict[str, str]] = []
    for i in range(0, len(fields), 3):
        chash, subj, msg = fields[i : i + 3]
        if issue_policy == "forbid" and AUTO_CLOSE_RE.search(msg):
            raise SubmitPRError(f"commit {chash} contains a GitHub auto-closing Issue reference")
        commits.append({"hash": chash, "subject": subj})
    files = git_out(repo_root, "diff", "--no-ext-diff", "--name-only", f"{merge_base}..{head_sha}").splitlines()
    return base_sha, merge_base, head_sha, commits, [f for f in files if f]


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
    *, status_text: str | None = None, content: PRContent | None = None, validated: set[str], stage: Path | None = None,
) -> dict[str, Any]:
    content = content or prepare_content(args)
    body = render_pr_body(content)
    status = parse_status(run_command(["git", "status", "--porcelain=v1", "--untracked-files=all"], cwd=repo_root).stdout.rstrip("\n") if status_text is None else status_text)
    base_sha, _, head_sha, commits, files = ensure_commit_range(repo_root, context, content.issue_policy)
    head_branch, branch_action = resolve_head_branch(repo_root, context, protected, args.head_branch, head_sha, include_remote=True, validated=validated)
    head_owner = context.head_repository.split("/", 1)[0]
    head_query = f"{head_owner}:{head_branch}" if context.cross_repository else head_branch
    plan: dict[str, Any] = {
        "repository": context.base_repository, "base_remote": context.base_remote, "base": context.base_branch,
        "base_sha": base_sha, "head_repository": context.head_repository, "head_remote": context.head_remote,
        "head_branch": head_branch, "head_query": head_query, "is_cross_repository": context.cross_repository,
        "current_branch": context.current_branch, "head_sha": head_sha, "branch_action": branch_action,
        "protected_branches": sorted(protected), "draft": content.draft, "issue_policy": content.issue_policy,
        "title": content.title.strip(), "body": body, "commits": commits, "files": files,
        "working_tree": status, "needs_media": content.needs_media,
    }
    if content.media_files:
        plan["pending_media"] = [{"kind": i.kind, "label": i.label} for i in content.media_files]
        expanded = expand_attachment_files(content.media_files)
        validate_attachments(expanded)
        sources = {attachment_path(i, item.source): Path(item.source) for i, item in enumerate(expanded, 1)}
        prepare_uploads(plan, args, repo_root, context, sources, stage)
    # Exclude transient worktree status and branch action from the approved target.
    fields = ("repository", "base_remote", "base", "base_sha", "head_repository", "head_remote",
              "head_branch", "head_sha", "title", "body", "draft", "issue_policy", "pending_media", "needs_media",
              "upload_target", "attachments", "reused_assets")
    plan["plan_sha256"] = body_fingerprint(json.dumps({k: plan.get(k) for k in fields}, sort_keys=True))
    return plan


def fetch_pr_view(repo_root: Path, repository: str, pr_ref: int | str, *, fields: str = PR_VIEW_FIELDS) -> dict[str, Any]:
    pr = run_json(["gh", "pr", "view", str(pr_ref), "--repo", repository, "--json", fields], cwd=repo_root)
    if not isinstance(pr, dict):
        raise SubmitPRError(f"unexpected gh pr view response for {repository}#{pr_ref}")
    return pr


def _list_pulls_rest(
    repo_root: Path, repository: str, base: str | None, head_query: str, *, head_repo: str,
) -> list[dict[str, Any]]:
    matched: list[dict[str, Any]] = []
    page = 1
    while True:
        api_cmd = [
            "gh", "api", "-X", "GET", f"repos/{repository}/pulls",
            "-f", "state=open", *(["-f", f"base={base}"] if base is not None else []),
            "-f", f"head={head_query}", "-f", "per_page=100",
            *(["-f", f"page={page}"] if page > 1 else []),
        ]
        payload = run_json(api_cmd, cwd=repo_root)
        if not isinstance(payload, list):
            raise SubmitPRError(f"unexpected pulls API response for {repository}")
        for item in payload:
            if (
                isinstance(item, dict)
                and ((item.get("head") or {}).get("repo") or {}).get("full_name", "").casefold() == head_repo.casefold()
                and (base is None or ((item.get("base") or {}).get("ref") or base) == base)
            ):
                matched.append(item)
        if len(payload) < 100:
            return matched
        page += 1
        if page > 20:
            raise SubmitPRError(f"open PR listing exceeded 2000 results for {repository} ({head_query})")


def _finalize_open_prs(
    repo_root: Path, repository: str, base: str | None, items: Sequence[dict[str, Any]],
    *, detailed: bool, allow_multiple: bool, from_rest: bool,
) -> list[dict[str, Any]]:
    if allow_multiple:
        return list(items)
    if len(items) > 1:
        if base is None:
            bases = ", ".join(sorted({str(i.get("baseRefName") or "?") for i in items}))
            raise SubmitPRError(f"multiple open PRs exist for this head branch (bases: {bases}); pass --base or --pr")
        raise SubmitPRError("multiple open PRs exist for the same head/base")
    if not items:
        return []
    if from_rest or detailed:
        return [fetch_pr_view(repo_root, repository, items[0]["number"], fields=PR_VIEW_FIELDS if detailed else PR_JSON_FIELDS)]
    return [items[0]]


def list_open_prs(
    repo_root: Path, repository: str, base: str | None, head_query: str,
    *, is_cross: bool, head_repo: str, detailed: bool = False, allow_multiple: bool = False,
) -> list[dict[str, Any]]:
    def _rest_items(query: str) -> list[dict[str, Any]]:
        return [
            {"number": m.get("number"), "baseRefName": (m.get("base") or {}).get("ref"), "headRefOid": (m.get("head") or {}).get("sha")}
            for m in _list_pulls_rest(repo_root, repository, base, query, head_repo=head_repo)
        ]

    if is_cross:
        return _finalize_open_prs(repo_root, repository, base, _rest_items(head_query), detailed=detailed, allow_multiple=allow_multiple, from_rest=True)

    list_cmd = [
        "gh", "pr", "list", "--repo", repository, "--state", "open",
        *(["--base", base] if base is not None else []),
        "--head", head_query, "--limit", "100", "--json", PR_JSON_FIELDS,
    ]
    payload = run_json(list_cmd, cwd=repo_root)
    if not isinstance(payload, list):
        raise SubmitPRError(f"unexpected gh pr list response for {repository}")
    # gh pr list --head ignores fork owner and caps at --limit; fall back to paginated REST if truncated.
    if len(payload) >= 100:
        owner = head_repo.split("/", 1)[0]
        return _finalize_open_prs(repo_root, repository, base, _rest_items(f"{owner}:{head_query}"), detailed=detailed, allow_multiple=allow_multiple, from_rest=True)

    out = []
    for item in payload:
        if not isinstance(item, dict) or item.get("headRefName") != head_query or bool(item.get("isCrossRepository")) != is_cross:
            continue
        if base is not None and item.get("baseRefName") != base:
            continue
        owner = (item.get("headRepositoryOwner") or {}).get("login")
        name = (item.get("headRepository") or {}).get("name")
        if owner and name and f"{owner}/{name}".casefold() != head_repo.casefold():
            continue
        out.append(item)
    return _finalize_open_prs(repo_root, repository, base, out, detailed=detailed, allow_multiple=allow_multiple, from_rest=False)


def _non_media_sections(body: str) -> tuple[str, list[tuple[str, str]], tuple[str, ...]]:
    parsed = parse_pr_body(body)
    non_media = [
        (sec.heading_line.strip(), sec.content)
        for sec in parsed.sections
        if sec.key != "media"
    ]
    return normalize_newlines(parsed.preamble).strip(), non_media, parsed.duplicate_keys


def verify_pr(
    pr: dict[str, Any], plan: dict[str, Any],
    *, require_head_sha: bool = True, check_body: bool = True,
    exact_trailing: bool = False, ignore_media_section: bool = False,
) -> None:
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
        if not isinstance(actual_body, str):
            mismatches.append("body is missing")
        elif ignore_media_section:
            act_pre, act_secs, act_dups = _non_media_sections(actual_body)
            exp_pre, exp_secs, _ = _non_media_sections(plan["body"])
            if act_dups or act_pre != exp_pre or act_secs != exp_secs:
                mismatches.append("non-media body sections differ from the expected PR body")
        elif exact_trailing:
            if not bodies_equal(actual_body, plan["body"]):
                mismatches.append("body differs from the expected PR body")
        elif actual_body.replace("\r\n", "\n").rstrip() != plan["body"].replace("\r\n", "\n").rstrip():
            mismatches.append("body differs from the generated PR body")
    if plan["issue_policy"] == "forbid" and pr.get("closingIssuesReferences") != []:
        mismatches.append("closingIssuesReferences is missing or not empty")
    exp_owner, exp_name = plan["head_repository"].split("/", 1)
    if (pr.get("headRepositoryOwner") or {}).get("login") != exp_owner or (pr.get("headRepository") or {}).get("name") != exp_name:
        mismatches.append("head repository mismatch")
    if mismatches:
        raise SubmitPRError("existing or created PR failed verification:\n- " + "\n- ".join(mismatches))


def _diff_name_status_deleted(repo_root: Path, diff_range: str) -> list[str]:
    raw = run_command(["git", "diff", "--no-ext-diff", "-z", "--name-status", diff_range], cwd=repo_root).stdout
    if not raw:
        return []
    tokens = raw.split("\0")
    if tokens and tokens[-1] == "":
        tokens.pop()
    deleted: list[str] = []
    idx = 0
    while idx < len(tokens):
        status = tokens[idx]
        idx += 1
        if not status or idx >= len(tokens):
            break
        first_path = tokens[idx]
        idx += 1
        if status.startswith(("R", "C")):
            if idx < len(tokens):
                idx += 1
            if status.startswith("R"):
                deleted.append(first_path)
        elif status == "D":
            deleted.append(first_path)
    return deleted


VALID_GIT_OBJECT_TYPES = {"blob", "tree", "commit", "tag"}


def _existing_git_objects(repo_root: Path, specs: Sequence[str]) -> set[str]:
    """Batch-check Git object existence in one `git cat-file --batch-check` process."""
    unique = list(dict.fromkeys(specs))
    if not unique:
        return set()
    batch = [s for s in unique if "\n" not in s and "\r" not in s]
    fallback = [s for s in unique if "\n" in s or "\r" in s]
    found: set[str] = set()
    if batch:
        try:
            res = subprocess.run(
                ["git", "cat-file", "--batch-check=%(objecttype)"],
                cwd=repo_root,
                input=("\n".join(batch) + "\n").encode("utf-8"),
                capture_output=True,
                check=False,
                timeout=60,
            )
        except (OSError, subprocess.TimeoutExpired) as err:
            raise SubmitPRError(f"git cat-file --batch-check failed: {err}") from err
        if res.returncode != 0:
            raise SubmitPRError(f"git cat-file --batch-check failed: {res.stderr.decode('utf-8', errors='replace').strip()}")
        raw_out = res.stdout.decode("utf-8", errors="replace")
        lines = raw_out[:-1].split("\n") if raw_out.endswith("\n") else (raw_out.split("\n") if raw_out else [])
        if len(lines) != len(batch):
            raise SubmitPRError("git cat-file --batch-check returned unexpected output line count")
        for spec, line in zip(batch, lines):
            if line in VALID_GIT_OBJECT_TYPES or line.endswith(" submodule"):
                found.add(spec)
    for spec in fallback:
        if run_command(["git", "cat-file", "-e", spec], cwd=repo_root, check=False).returncode == 0:
            found.add(spec)
    return found


def _deleted_diff_lines(repo_root: Path, diff_range: str) -> str:
    raw = run_command(["git", "diff", "--no-ext-diff", "--no-color", "-U0", diff_range], cwd=repo_root).stdout
    return "\n".join(line[1:] for line in raw.splitlines() if line.startswith("-") and not line.startswith("--- "))


def analyze_pr_drift(
    repo_root: Path, base_sha: str, remote_pr: dict[str, Any],
    head_sha: str, local_commits: Sequence[dict[str, str]], local_files: Sequence[str],
    target_body: str, target_title: str, *, merge_base: str, remote_base_sha: str,
) -> dict[str, Any]:
    remote_head_oid = remote_pr.get("headRefOid")
    remote_commits = remote_pr.get("commits") if isinstance(remote_pr.get("commits"), list) else []
    remote_files = remote_pr.get("files") if isinstance(remote_pr.get("files"), list) else []
    commits_truncated = len(remote_commits) >= 100
    files_truncated = len(remote_files) >= 100

    remote_commit_oids = {c.get("oid") for c in remote_commits if isinstance(c, dict) and c.get("oid")}
    local_commit_hashes = {c["hash"] for c in local_commits}
    new_local_commits = [] if commits_truncated else [c for c in local_commits if c["hash"] not in remote_commit_oids]
    remote_only_commits = [] if commits_truncated else [
        {"oid": c.get("oid"), "headline": c.get("messageHeadline")}
        for c in remote_commits
        if isinstance(c, dict) and c.get("oid") and c["oid"] not in local_commit_hashes
    ]

    remote_file_paths = [f.get("path") for f in remote_files if isinstance(f, dict) and isinstance(f.get("path"), str)]
    local_file_set = set(local_files)
    remote_file_set = set(remote_file_paths)
    added_files_vs_remote = [] if files_truncated else [f for f in local_files if f not in remote_file_set]
    removed_files_vs_remote = [] if files_truncated else [f for f in remote_file_paths if f not in local_file_set]
    deleted_in_diff = _diff_name_status_deleted(repo_root, f"{merge_base}..{head_sha}")
    if not remote_head_oid or not is_ancestor(repo_root, remote_head_oid, head_sha):
        raise SubmitPRError("remote PR head unavailable or diverged; fetch and verify fast-forward before updating")
    incremental_range = f"{remote_head_oid}..{head_sha}"
    incremental_files = git_out(repo_root, "diff", "--no-ext-diff", "--name-only", incremental_range).splitlines()
    if remote_head_oid != head_sha:
        deleted_in_diff = list(dict.fromkeys([*deleted_in_diff, *_diff_name_status_deleted(repo_root, incremental_range)]))

    parsed = parse_pr_body(target_body)
    scan_sections: list[tuple[str, str]] = [("title", target_title)]
    if parsed.is_template:
        for key in ("context", "changes", "issues", "verification", "manual_verification"):
            if sec := parsed.by_key().get(key):
                scan_sections.append((key, sec.content))
    else:
        scan_sections.append(("body", target_body))

    ident_candidates: list[tuple[str, str]] = []
    path_candidates: list[tuple[str, str]] = []
    seen_pairs: set[tuple[str, str]] = set()
    for sec_name, text in scan_sections:
        for m in BACKTICK_TOKEN_RE.finditer(text):
            tok = m.group(1).strip()
            if not tok or " " in tok or "://" in tok or (sec_name, tok) in seen_pairs:
                continue
            seen_pairs.add((sec_name, tok))
            if "/" in tok or PATH_SUFFIX_RE.search(tok):
                path_candidates.append((sec_name, tok))
            elif IDENT_TOKEN_RE.fullmatch(tok):
                ident_candidates.append((sec_name, tok))

    deleted_path_set = set(deleted_in_diff) | set(removed_files_vs_remote)
    stale_candidates: list[dict[str, str]] = []
    seen_stale: set[tuple[str, str]] = set()

    # Pre-filter unquoted deleted paths with cheap substring checks before compiling boundary regexes.
    combined_text = "\n".join(text for _, text in scan_sections)
    mentioned_deleted: list[tuple[str, str]] = []
    for tok in sorted(deleted_path_set):
        if tok not in combined_text:
            continue
        pat = re.compile(rf"(?<![A-Za-z0-9_/-]){re.escape(tok)}(?![A-Za-z0-9_/-]|\.[A-Za-z0-9_])")
        for sec_name, text in scan_sections:
            if tok in text and pat.search(text):
                mentioned_deleted.append((sec_name, tok))

    batch_specs: list[str] = []
    for _, tok in path_candidates:
        batch_specs.append(f"{head_sha}:{tok}")
        if tok not in deleted_path_set:
            batch_specs.append(f"{merge_base}:{tok}")
    for _, tok in mentioned_deleted:
        batch_specs.append(f"{head_sha}:{tok}")
    existing_objs = _existing_git_objects(repo_root, batch_specs)

    for sec_name, tok in path_candidates:
        exists_at_head = f"{head_sha}:{tok}" in existing_objs
        if not exists_at_head and (tok in deleted_path_set or f"{merge_base}:{tok}" in existing_objs):
            seen_stale.add((sec_name, tok))
            stale_candidates.append({"token": tok, "section": sec_name, "reason": "deleted_or_missing_path"})

    for sec_name, tok in mentioned_deleted:
        if (sec_name, tok) not in seen_stale and f"{head_sha}:{tok}" not in existing_objs:
            seen_stale.add((sec_name, tok))
            stale_candidates.append({"token": tok, "section": sec_name, "reason": "deleted_or_missing_path"})

    if ident_candidates:
        unique_idents = sorted({tok for _, tok in ident_candidates})
        try:
            grep_res = subprocess.run(
                ["git", "grep", "-I", "-F", "-o", "-h", "-f", "-", head_sha],
                cwd=repo_root, input="\n".join(unique_idents) + "\n", text=True, capture_output=True, check=False, timeout=60,
            )
        except (OSError, subprocess.TimeoutExpired) as err:
            raise SubmitPRError(f"git grep failed: {err}") from err
        present_idents = set(grep_res.stdout.splitlines()) if grep_res.returncode in (0, 1) else set(unique_idents)
        missing_idents = [tok for tok in unique_idents if tok not in present_idents]
        # `git grep -o` can shadow a shorter token when a longer overlapping token matches first.
        # Every substring of a fixed-string match is already present in this tree.
        overlapping = {tok for tok in missing_idents if any(tok in match for match in present_idents)}
        present_idents.update(overlapping)
        missing_idents = [tok for tok in missing_idents if tok not in present_idents]
        if missing_idents:
            deleted_blob = _deleted_diff_lines(repo_root, f"{merge_base}..{head_sha}")
            if remote_head_oid != head_sha:
                deleted_blob += "\n" + _deleted_diff_lines(repo_root, incremental_range)
            absent_deleted = {tok for tok in missing_idents if tok in deleted_blob}
            for sec_name, tok in ident_candidates:
                if tok in absent_deleted:
                    stale_candidates.append({"token": tok, "section": sec_name, "reason": "deleted_in_diff_and_absent_in_head"})

    return {
        "incremental_range": incremental_range,
        "incremental_files": incremental_files,
        "head_changed": remote_head_oid != head_sha,
        "base_moved_remotely": remote_base_sha != base_sha,
        "remote_commits_truncated": commits_truncated,
        "remote_files_truncated": files_truncated,
        "new_local_commits": new_local_commits,
        "remote_only_commits": remote_only_commits,
        "added_files_vs_remote": added_files_vs_remote,
        "removed_files_vs_remote": removed_files_vs_remote,
        "deleted_files_in_diff": deleted_in_diff,
        "stale_reference_candidates": stale_candidates,
    }


def _read_body_file(path_str: str) -> str:
    if path_str == "-":
        text = sys.stdin.buffer.read().decode("utf-8")
    else:
        p = Path(path_str)
        if not p.is_file():
            raise SubmitPRError(f"--body-file not found: {path_str}")
        text = p.read_bytes().decode("utf-8")
    if not text.strip():
        raise SubmitPRError("--body-file must not be empty")
    return text


def validate_update_flags(args: argparse.Namespace) -> None:
    if getattr(args, "reuse_asset", None) and not (args.media_files or args.attach):
        raise SubmitPRError("--reuse-asset requires local attachments")
    update_existing = bool(getattr(args, "update_existing", False))
    body_file = getattr(args, "body_file", None)
    pr_num = getattr(args, "pr", None)
    allow_media = bool(getattr(args, "allow_media_change", False))
    allow_stale = bool(getattr(args, "allow_stale_references", False))
    if getattr(args, "attach", None) and not (update_existing and allow_media and body_file and body_file != "-"):
        raise SubmitPRError("--attach requires --update-existing --allow-media-change and a local --body-file")
    if getattr(args, "attach", None) and not (args.expected_pr_body_sha256 and args.expected_pr_updated_at):
        raise SubmitPRError("--attach requires --expected-pr-body-sha256 and --expected-pr-updated-at from inspect")

    if not update_existing:
        used = [
            flag for flag, active in (
                ("--pr", pr_num is not None),
                ("--allow-media-change", allow_media), ("--allow-stale-references", allow_stale),
                ("--expected-base-sha", getattr(args, "expected_base_sha", None) is not None),
                ("--expected-pr-updated-at", getattr(args, "expected_pr_updated_at", None) is not None),
                ("--expected-pr-body-sha256", getattr(args, "expected_pr_body_sha256", None) is not None),
                ("--expected-pr-title", getattr(args, "expected_pr_title", None) is not None),
                ("--expected-new-body-sha256", getattr(args, "expected_new_body_sha256", None) is not None),
            ) if active
        ]
        if used:
            raise SubmitPRError(f"{', '.join(used)} require --update-existing")
        if body_file is not None:
            if not getattr(args, "title", None):
                raise SubmitPRError("the following arguments are required when creating a PR with --body-file: --title")
            conflicts = [
                flag for flag, active in (
                    ("--context", args.context is not None), ("--changes", args.changes is not None),
                    ("--verification", args.verification is not None),
                    ("--manual-verification", args.manual_verification is not None),
                    ("--historical-pr", bool(args.historical_pr)),
                    ("--issue", bool(args.issue)), ("--related-pr", bool(args.related_pr)),
                    ("--screenshot/--video/--compare", bool(args.media)),
                    ("--screenshot-file/--video-file/--compare-file", bool(args.media_files)),
                ) if active
            ]
            if conflicts:
                raise SubmitPRError(f"{', '.join(conflicts)} cannot be combined with --body-file")
            return
        missing = [f"--{k}" for k in ("title", "context", "changes", "verification") if not getattr(args, k, None)]
        if missing:
            raise SubmitPRError(f"the following arguments are required when creating a PR: {', '.join(missing)}")
        return

    if getattr(args, "expected_plan_sha256", None):
        raise SubmitPRError("--expected-plan-sha256 is for creation only")
    if pr_num is not None and pr_num < 1:
        raise SubmitPRError("--pr must be a positive integer")
    create_only = [
        flag for flag, active in (
            ("--context", args.context is not None), ("--changes", args.changes is not None),
            ("--verification", args.verification is not None),
            ("--manual-verification", args.manual_verification is not None),
            ("--historical-pr", bool(args.historical_pr)),
            ("--issue", bool(args.issue)), ("--related-pr", bool(args.related_pr)),
            ("--screenshot/--video/--compare", bool(args.media)),
            ("--screenshot-file/--video-file/--compare-file", bool(args.media_files)),
        ) if active
    ]
    if create_only:
        raise SubmitPRError(
            f"{', '.join(create_only)} are only for creating a PR; "
            "with --update-existing, edit the remote body from inspect and pass --body-file <path|->"
        )
    if allow_media and body_file is None:
        raise SubmitPRError("--allow-media-change requires --body-file")


def _is_unescaped(text: str, pos: int) -> bool:
    backslashes = 0
    i = pos - 1
    while i >= 0 and text[i] == "\\":
        backslashes += 1
        i -= 1
    return backslashes % 2 == 0


def _extract_media_tokens(body: str) -> Counter[tuple[str, str]]:
    visible = "\n".join(line for _, line, ok in _iter_body_lines(body) if ok)
    # Mask inline code spans and inline HTML comments with a boundary byte so skipped syntax cannot glue tokens.
    visible = re.sub(r"(`+)[^\n`]*?\1", "\x00", visible)
    visible = re.sub(r"<!--.*?-->", "\x00", visible)
    tokens: Counter[tuple[str, str]] = Counter()
    for m in re.finditer(
        r"!\[([^\]\\]*(?:\\.[^\]\\]*)*)\]\([ \t]*(?:<([^\n<>]*)>|((?:[^\s()<>]+|\([^\s()<>]*\))+))(?:[ \t]+(?:\"[^\"]*\"|'[^']*'|\([^)]*\)))?[ \t]*\)",
        visible,
    ):
        if _is_unescaped(visible, m.start()):
            dest = m.group(2) if m.group(2) is not None else m.group(3)
            if "\x00" in dest:
                raise SubmitPRError("default media protection cannot verify image destinations containing inline code or comments; pass --allow-media-change")
            tokens[("img", dest)] += 1
    for m in re.finditer(
        r"(?<!!)\[[^\]\\]*(?:\\.[^\]\\]*)*\]\([ \t]*<?(https://[^\s()<>]+\.(?:mp4|mov|webm)(?:[?#][^\s()<>]*)?)>?[ \t]*\)",
        visible,
        re.I,
    ):
        if _is_unescaped(visible, m.start()):
            tokens[("video", m.group(1))] += 1

    ref_defs: dict[str, str] = {}
    for m in re.finditer(
        r"^ {0,3}\[([^\]\\]*(?:\\.[^\]\\]*)*)\]:[ \t]*(?:<([^\n<>]*)>|([^\s<>]+))(?:[ \t]+(?:\"[^\"]*\"|'[^']*'|\([^)]*\)))?[ \t]*$",
        visible,
        re.M,
    ):
        if m.group(1).strip():
            key = " ".join(m.group(1).split()).casefold()
            dest = m.group(2) if m.group(2) is not None else m.group(3)
            ref_defs.setdefault(key, dest)

    for m in re.finditer(r"!\[([^\]\\]*(?:\\.[^\]\\]*)*)\]\[([^\]\\]*(?:\\.[^\]\\]*)*)\]", visible):
        if _is_unescaped(visible, m.start()):
            key = " ".join((m.group(2) or m.group(1)).split()).casefold()
            if key in ref_defs:
                tokens[("img", ref_defs[key])] += 1
    for m in re.finditer(r"!\[([^\]\\]*(?:\\.[^\]\\]*)*)\](?!\[|\()", visible):
        if _is_unescaped(visible, m.start()):
            key = " ".join(m.group(1).split()).casefold()
            if key in ref_defs:
                tokens[("img", ref_defs[key])] += 1
    for m in re.finditer(r"(?i)<(?:img|video)\b[^>]*\bsrc=[\"']([^\"']+)[\"']", visible):
        tokens[("html", m.group(1))] += 1
    for url in re.findall(r"https://github\.com/user-attachments/assets/[A-Za-z0-9-]+", visible):
        tokens[("asset", url)] += 1
    return tokens


def body_needs_media(body: str, ui_change: bool) -> bool:
    """Detect obvious gaps only. Loading, coverage and relevance require visual review."""
    if UI_SCREENSHOT_NOTICE in body or UI_MEDIA_NOTICE in body:
        return True
    if not ui_change:
        return False
    try:
        return not _extract_media_tokens(body)
    except SubmitPRError:
        # Ambiguous markup needs review even when no body edit was requested.
        return True


def _preserve_media(remote_body: str, new_body: str) -> str:
    remote_parsed = parse_pr_body(remote_body)
    new_parsed = parse_pr_body(new_body)
    if new_parsed.duplicate_keys:
        raise SubmitPRError(f"--body-file has duplicate template sections ({', '.join(new_parsed.duplicate_keys)})")
    remote_media = remote_parsed.by_key().get("media")
    new_media = new_parsed.by_key().get("media")
    if remote_media is not None:
        if (
            new_media is None
            or new_media.heading_line != remote_media.heading_line
            or normalize_newlines(new_media.raw_after).rstrip("\n") != normalize_newlines(remote_media.raw_after).rstrip("\n")
        ):
            raise SubmitPRError("remote media section is protected by default; pass --allow-media-change to modify media")
        start = new_media.content_start
        end = start + len(new_media.raw_after)
        if end < len(new_body) and not remote_media.raw_after.endswith(("\n", "\r")):
            raise SubmitPRError("cannot append sections after unterminated protected media")
        new_body = new_body[:start] + remote_media.raw_after + new_body[end:]
    elif new_media is not None:
        raise SubmitPRError("remote PR has no media section; pass --allow-media-change to add one")
    else:
        for notice in (UI_SCREENSHOT_NOTICE, UI_MEDIA_NOTICE):
            if notice in new_body and notice not in remote_body:
                raise SubmitPRError("remote PR has no media notice; pass --allow-media-change to add one")

    if _extract_media_tokens(new_body) != _extract_media_tokens(remote_body):
        raise SubmitPRError("remote media references are protected by default; pass --allow-media-change to add, hide, or remove media")
    return new_body


def apply_pr_body_updates(remote_body: str, args: argparse.Namespace) -> str:
    body_file = getattr(args, "body_file", None)
    if body_file is None:
        if args.issue_policy == "forbid" and AUTO_CLOSE_RE.search(remote_body):
            raise SubmitPRError("PR body contains a GitHub auto-closing Issue reference")
        return remote_body
    new_body = _read_body_file(body_file)
    if not getattr(args, "allow_media_change", False):
        new_body = _preserve_media(remote_body, new_body)
    if args.issue_policy == "forbid" and AUTO_CLOSE_RE.search(new_body):
        raise SubmitPRError("PR body contains a GitHub auto-closing Issue reference")
    return new_body


def _validate_pr_matches_context(pr: dict[str, Any], context: RepositoryContext, args: argparse.Namespace, *, check_base: bool) -> None:
    pr_num = pr.get("number")
    if pr.get("state") != "OPEN":
        raise SubmitPRError(f"PR #{pr_num} is not OPEN (state={pr.get('state')!r})")
    if check_base and pr.get("baseRefName") != context.base_branch:
        raise SubmitPRError(f"PR #{pr_num} base is {pr.get('baseRefName')!r}, expected {context.base_branch!r}")
    if bool(pr.get("isCrossRepository")) != context.cross_repository:
        raise SubmitPRError(f"PR #{pr_num} cross-repository state mismatch")
    exp_owner, exp_name = context.head_repository.split("/", 1)
    if (pr.get("headRepositoryOwner") or {}).get("login") != exp_owner or (pr.get("headRepository") or {}).get("name") != exp_name:
        raise SubmitPRError(f"PR #{pr_num} head repository does not match {context.head_repository}")
    pr_head = pr.get("headRefName")
    if not isinstance(pr_head, str) or not pr_head:
        raise SubmitPRError(f"PR #{pr_num} has no headRefName")
    if args.head_branch and args.head_branch != pr_head:
        raise SubmitPRError(f"--head-branch {args.head_branch!r} does not match PR #{pr_num} head {pr_head!r}")


def _adopt_pr_base(
    pr: dict[str, Any], context: RepositoryContext, args: argparse.Namespace, validated: set[str],
) -> tuple[RepositoryContext, set[str]]:
    pr_base = pr.get("baseRefName")
    if not context.base_explicit and isinstance(pr_base, str) and pr_base and pr_base != context.base_branch:
        context = replace(context, base_branch=pr_base)
    protected = preflight_branch_safety(context, args, validated=validated)
    return context, protected


def resolve_target_pr(
    repo_root: Path, context: RepositoryContext, protected: set[str], args: argparse.Namespace,
    head_sha: str, *, include_remote: bool, allow_missing: bool, allow_suffix: bool, validated: set[str],
) -> tuple[RepositoryContext, set[str], str, str, dict[str, Any] | None]:
    pr_num = getattr(args, "pr", None)
    base_filter = context.base_branch if context.base_explicit else None
    if pr_num is not None:
        pr = fetch_pr_view(repo_root, context.base_repository, pr_num, fields=PR_VIEW_FIELDS)
        _validate_pr_matches_context(pr, context, args, check_base=context.base_explicit)
        context, protected = _adopt_pr_base(pr, context, args, validated)
        pr_head = pr["headRefName"]
        validate_branch_name(pr_head, validated=validated)
        if pr_head in protected:
            raise SubmitPRError(f"PR #{pr_num} head branch is protected: {pr_head!r}")
        head_branch, branch_action = resolve_head_branch(
            repo_root, context, protected, pr_head, head_sha,
            include_remote=include_remote, validated=validated, allow_suffix=False,
        )
        return context, protected, head_branch, branch_action, pr

    head_owner = context.head_repository.split("/", 1)[0]
    current = context.current_branch
    # For detached/non-task inspect, check whether the literal requested branch already has an open PR before falling back to -2.
    if allow_suffix and (current is None or not branch_policy()["is_task_name"](current)) and args.head_branch:
        validate_branch_name(args.head_branch, validated=validated)
        if args.head_branch in protected:
            raise SubmitPRError(f"head branch is protected: {args.head_branch!r}")
        lit_query = f"{head_owner}:{args.head_branch}" if context.cross_repository else args.head_branch
        lit_prs = list_open_prs(
            repo_root, context.base_repository, base_filter, lit_query,
            is_cross=context.cross_repository, head_repo=context.head_repository, detailed=True,
        )
        if lit_prs:
            pr = lit_prs[0]
            _validate_pr_matches_context(pr, context, args, check_base=context.base_explicit)
            context, protected = _adopt_pr_base(pr, context, args, validated)
            head_branch, branch_action = resolve_head_branch(
                repo_root, context, protected, args.head_branch, head_sha,
                include_remote=include_remote, validated=validated, allow_suffix=False,
            )
            return context, protected, head_branch, branch_action, pr

    head_branch, branch_action = resolve_head_branch(
        repo_root, context, protected, args.head_branch, head_sha,
        include_remote=include_remote, validated=validated, allow_suffix=allow_suffix,
    )
    head_query = f"{head_owner}:{head_branch}" if context.cross_repository else head_branch
    open_prs = list_open_prs(
        repo_root, context.base_repository, base_filter, head_query,
        is_cross=context.cross_repository, head_repo=context.head_repository, detailed=True,
    )
    if not open_prs:
        if allow_missing:
            return context, protected, head_branch, branch_action, None
        raise SubmitPRError("no open PR exists for this head/base; omit --update-existing to create one")
    pr = open_prs[0]
    _validate_pr_matches_context(pr, context, args, check_base=context.base_explicit)
    context, protected = _adopt_pr_base(pr, context, args, validated)
    if head_branch in protected:
        raise SubmitPRError(f"head branch is protected: {head_branch!r}")
    return context, protected, head_branch, branch_action, pr


def _remote_pr_snapshot(pr: dict[str, Any]) -> dict[str, Any]:
    body = pr.get("body") if isinstance(pr.get("body"), str) else ""
    parsed = parse_pr_body(body)
    by_key = parsed.by_key()
    media_sec = by_key.get("media")
    return {
        "number": pr.get("number"),
        "url": pr.get("url"),
        "state": pr.get("state"),
        "title": pr.get("title") or "",
        "body": body,
        "body_sha256": body_fingerprint(body),
        "updatedAt": pr.get("updatedAt"),
        "baseRefName": pr.get("baseRefName"),
        "baseRefOid": pr.get("baseRefOid"),
        "headRefName": pr.get("headRefName"),
        "headRefOid": pr.get("headRefOid"),
        "isDraft": bool(pr.get("isDraft")),
        "isCrossRepository": bool(pr.get("isCrossRepository")),
        "commits": pr.get("commits") if isinstance(pr.get("commits"), list) else [],
        "files": pr.get("files") if isinstance(pr.get("files"), list) else [],
        "is_template_body": parsed.is_template,
        "duplicate_sections": list(parsed.duplicate_keys),
        "sections": {k: sec.content for k, sec in by_key.items()},
        "media_summary": extract_media_summary(media_sec.content) if media_sec else None,
    }


def wait_for_pr_head(repo_root: Path, repository: str, pr_number: int, head_sha: str, *, attempts: int = 4) -> dict[str, Any]:
    pr = fetch_pr_view(repo_root, repository, pr_number, fields=PR_VIEW_FIELDS)
    for _ in range(max(0, attempts - 1)):
        if pr.get("headRefOid") == head_sha:
            return pr
        if POLL_DELAY_SECONDS > 0:
            time.sleep(POLL_DELAY_SECONDS)
        pr = fetch_pr_view(repo_root, repository, pr_number, fields=PR_VIEW_FIELDS)
    return pr


def _verify_pr_concurrency(
    pr: dict[str, Any], *, expected_updated_at: str | None, expected_body_sha256: str | None,
    expected_title: str | None, require_updated_at: bool = True, context_note: str = "",
) -> None:
    prefix = f"{context_note}: " if context_note else ""
    if require_updated_at and expected_updated_at is not None and pr.get("updatedAt") != expected_updated_at:
        raise SubmitPRError(
            f"{prefix}remote PR updatedAt changed concurrently: expected {expected_updated_at!r}, got {pr.get('updatedAt')!r}; re-run inspect/plan"
        )
    actual_body = pr.get("body") if isinstance(pr.get("body"), str) else ""
    actual_fp = body_fingerprint(actual_body)
    if expected_body_sha256 is not None and actual_fp != expected_body_sha256:
        raise SubmitPRError(
            f"{prefix}remote PR body changed concurrently: expected sha256 {expected_body_sha256}, got {actual_fp}; re-run inspect/plan"
        )
    if expected_title is not None and pr.get("title") != expected_title:
        raise SubmitPRError(
            f"{prefix}remote PR title changed concurrently: expected {expected_title!r}, got {pr.get('title')!r}; re-run inspect/plan"
        )


def validate_attachments(files: Sequence[MediaAttachment]) -> None:
    if len({Path(i.source).resolve() for i in files}) != len(files):
        raise SubmitPRError("the same file cannot be attached twice")
    for item in files:
        p = Path(item.source)
        if not p.is_file() or p.stat().st_size <= 0:
            raise SubmitPRError(f"{item.kind} file is missing or empty: {item.source}")


def push_head_branch(repo_root: Path, context: RepositoryContext, branch: str, head_sha: str, *, expected_tip: str | None = None) -> str:
    out = run_command(["git", "ls-remote", "--heads", context.head_push_url, f"refs/heads/{branch}"], cwd=repo_root).stdout.strip()
    remote_sha = out.split()[0] if out else None
    if expected_tip is not None and remote_sha != expected_tip:
        raise SubmitPRError("remote branch no longer matches the inspected PR head; re-run inspect/plan")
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


def _planned_branch_action(action: str) -> str:
    return {"created": "would-create", "updated": "would-update", "reused": "would-reuse", "current": "current"}[action]


def remote_base_tip(repo_root: Path, plan: dict[str, Any], *, check: bool, note: str = "") -> str:
    # PR baseRefOid can stay behind the branch. Match the exact ref, not a suffix match.
    ref = f"refs/heads/{plan['base']}"
    remote = plan["base_remote"]
    try:
        rows = git_out(repo_root, "ls-remote", "--heads", "--", remote, ref).splitlines()
    except SubmitPRError as err:
        raise SubmitPRError(f"{note}cannot read {remote}/{ref}: {err}") from err
    tips = [row.split("\t", 1)[0] for row in rows if row.endswith(f"\t{ref}")]
    if len(tips) != 1 or not re.fullmatch(r"[0-9a-f]{40}", tips[0]):
        raise SubmitPRError(f"{note}missing or invalid base tip for {remote}/{ref}; re-run inspect/plan")
    if check and tips[0] != plan["base_sha"]:
        raise SubmitPRError(f"{note}base tip moved: expected {plan['base_sha']}, got {tips[0]}; re-run inspect/plan")
    return tips[0]


def _collect_update_state(
    args: argparse.Namespace, repo_root: Path, context: RepositoryContext, protected: set[str],
    *, include_remote: bool, allow_missing: bool, allow_suffix: bool, status_text: str | None, validated: set[str],
) -> tuple[dict[str, Any], dict[str, Any] | None, list[dict[str, str]], list[str]]:
    status = parse_status(
        run_command(["git", "status", "--porcelain=v1", "--untracked-files=all"], cwd=repo_root).stdout.rstrip("\n")
        if status_text is None else status_text
    )
    head_sha = git_out(repo_root, "rev-parse", "HEAD")
    context, protected, head_branch, branch_action, pr = resolve_target_pr(
        repo_root, context, protected, args, head_sha,
        include_remote=include_remote, allow_missing=allow_missing, allow_suffix=allow_suffix, validated=validated,
    )
    base_sha, merge_base, head_sha, commits, files = ensure_commit_range(
        repo_root, context, args.issue_policy, existing_pr=pr is not None,
    )
    head_owner = context.head_repository.split("/", 1)[0]
    head_query = f"{head_owner}:{head_branch}" if context.cross_repository else head_branch
    common: dict[str, Any] = {
        "repository": context.base_repository, "base_remote": context.base_remote, "base": context.base_branch,
        "base_sha": base_sha, "head_repository": context.head_repository, "head_remote": context.head_remote,
        "head_branch": head_branch, "head_query": head_query, "is_cross_repository": context.cross_repository,
        "current_branch": context.current_branch, "head_sha": head_sha, "branch_action": branch_action,
        "protected_branches": sorted(protected), "working_tree": status,
    }
    if pr is not None:
        common["remote_base_sha"] = remote_base_tip(repo_root, common, check=include_remote)
        common.update(merge_base_sha=merge_base, base_is_ancestor=base_sha == merge_base,
                      remote_head_sha=pr.get("headRefOid"), mergeable=pr.get("mergeable") or "UNKNOWN")
    return common, pr, commits, files


def inspect_command(args: argparse.Namespace, repo_root: Path) -> dict[str, Any]:
    with optional_git_locks():
        context = resolve_repository_context(args, repo_root)
        validated: set[str] = set()
        protected = preflight_branch_safety(context, args, validated=validated)
        common, pr, commits, files = _collect_update_state(
            args, repo_root, context, protected,
            include_remote=False, allow_missing=True, allow_suffix=True, status_text=None, validated=validated,
        )
        action = common.pop("branch_action")
        out: dict[str, Any] = {
            "mode": "inspect", **common, "planned_branch_action": _planned_branch_action(action),
            "local_range": {"base_sha": common["base_sha"], "head_sha": common["head_sha"], "commits": commits, "files": files},
            "has_open_pr": pr is not None,
        }
        if pr is not None:
            snap = _remote_pr_snapshot(pr)
            if args.issue_policy == "forbid" and (
                pr.get("closingIssuesReferences") != [] or AUTO_CLOSE_RE.search(snap["title"]) or AUTO_CLOSE_RE.search(snap["body"])
            ):
                raise SubmitPRError("remote PR has auto-closing references or missing closingIssuesReferences")
            out["remote_pr"] = snap
            out["drift_signals"] = analyze_pr_drift(
                repo_root, common["base_sha"], pr, common["head_sha"], commits, files, snap["body"], snap["title"],
                merge_base=common["merge_base_sha"], remote_base_sha=common["remote_base_sha"],
            )
    return out


ASSET_URL = r"https://github\.com/user-attachments/assets/[A-Za-z0-9-]+"
UPLOAD_FALLBACK = "stop uploading; reuse verified HTTPS URLs or obtain them on the GitHub web page"


def github_token(repo_root: Path) -> str:
    # Keep stdout out of command diagnostics even when gh exits unsuccessfully.
    if os.environ.get("GH_HOST", "github.com").lower() != "github.com":
        raise SubmitPRError(f"public fork uploads require GH_HOST=github.com; {UPLOAD_FALLBACK}")
    result = run_command(["gh", "auth", "token", "--hostname", "github.com"], cwd=repo_root, check=False)
    if result.returncode or not result.stdout.strip():
        raise SubmitPRError(f"cannot authenticate to github.com; {UPLOAD_FALLBACK}")
    return result.stdout.strip()


def github_post(token: str, path: str, payload: Any, *, size: int | None = None) -> dict[str, Any]:
    """Use fixed TLS hosts without following redirects or echoing headers/error bodies."""
    upload = size is not None
    host = "uploads.github.com" if upload else "api.github.com"
    headers = {"Authorization": f"Bearer {token}", "User-Agent": "submit-pr",
               "Content-Type": "application/octet-stream" if upload else "application/json"}
    if upload:
        headers["Content-Length"] = str(size)
    conn = http.client.HTTPSConnection(host, timeout=COMMAND_TIMEOUT_SECONDS)
    try:
        conn.request("POST", path, payload, headers)
        response = conn.getresponse()
        if not 200 <= response.status < 300:
            raise SubmitPRError(f"{host} returned HTTP {response.status}; {UPLOAD_FALLBACK}")
        data = json.load(response)
        if not isinstance(data, dict) or data.get("errors"):
            raise SubmitPRError(f"unexpected response from {host}; {UPLOAD_FALLBACK}")
        return data
    except (OSError, ValueError, http.client.HTTPException) as err:
        raise SubmitPRError(f"{host} request failed ({type(err).__name__}); {UPLOAD_FALLBACK}") from None
    finally:
        conn.close()


def public_fork_target(context: RepositoryContext, token: str) -> dict[str, Any]:
    """Bind the upload credential to the authenticated owner and direct public fork."""
    query = """query($bo:String!, $bn:String!, $ho:String!, $hn:String!) {
      viewer { login }
      base: repository(owner:$bo,name:$bn) { ...Repo }
      head: repository(owner:$ho,name:$hn) { ...Repo isFork parent { databaseId } }
    }
    fragment Repo on Repository { nameWithOwner databaseId visibility viewerPermission isArchived isDisabled }"""
    bo, bn = context.base_repository.split("/")
    ho, hn = context.head_repository.split("/")
    request = {"query": query, "variables": {"bo": bo, "bn": bn, "ho": ho, "hn": hn}}
    data = github_post(token, "/graphql", json.dumps(request).encode()).get("data")
    if not isinstance(data, dict) or not all(isinstance(data.get(k), dict) for k in ("viewer", "base", "head")):
        raise SubmitPRError(f"incomplete GitHub repository metadata; {UPLOAD_FALLBACK}")
    base, head = data["base"], data["head"]
    viewer = data["viewer"].get("login")
    for repo, name in ((base, context.base_repository), (head, context.head_repository)):
        if (repo.get("nameWithOwner") != name or repo.get("visibility") != "PUBLIC"
                or type(repo.get("databaseId")) is not int or repo["databaseId"] <= 0
                or repo.get("isArchived") is not False or repo.get("isDisabled") is not False):
            raise SubmitPRError(f"cannot confirm active public repository {name}; {UPLOAD_FALLBACK}")
    if (not context.cross_repository or viewer != ho or head.get("isFork") is not True
            or not isinstance(head.get("parent"), dict) or head["parent"].get("databaseId") != base["databaseId"]
            or base["databaseId"] == head["databaseId"] or base.get("viewerPermission") not in ("READ", "TRIAGE")
            or head.get("viewerPermission") not in UPLOAD_PERMISSIONS):
        raise SubmitPRError(f"cannot confirm viewer-owned writable public head fork; {UPLOAD_FALLBACK}")
    return {"method": "public_head_fork", "repository": context.head_repository, "repository_id": head["databaseId"],
            "base": context.base_repository, "base_id": base["databaseId"], "viewer": viewer}


def prepare_uploads(
    plan: dict[str, Any], args: argparse.Namespace, repo_root: Path, context: RepositoryContext,
    sources: dict[str, Path], stage: Path | None,
) -> None:
    permission = context.base_viewer_permission
    if permission in UPLOAD_PERMISSIONS:
        action = "edit" if args.update_existing else "create"
        help_text = run_command(["gh", "pr", action, "--help"], cwd=repo_root).stdout
        if not re.search(r"^\s*--attach\b", help_text, re.M):
            raise SubmitPRError(f"gh pr {action} --attach unavailable; {UPLOAD_FALLBACK}")
        target = {"method": "gh", "repository": context.base_repository}
    elif context.cross_repository and permission in ("READ", "TRIAGE"):
        target = public_fork_target(context, github_token(repo_root))
    else:
        raise SubmitPRError(f"no confirmed upload permission (viewerPermission={permission}); {UPLOAD_FALLBACK}")
    uploads: dict[str, str] = {}
    for ref, path in sources.items():
        if plan["body"].count(ref) != 1 or f"]({ref})" not in plan["body"]:
            raise SubmitPRError(f"ambiguous attachment reference: {ref}")
        try:
            if stage:
                (stage / ref).parent.mkdir(exist_ok=True)
                path = Path(shutil.copyfile(path, stage / ref))
            with path.open("rb") as stream:
                digest = hashlib.sha256()
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    digest.update(chunk)
            uploads[ref] = digest.hexdigest()
        except OSError as err:
            raise SubmitPRError(f"cannot prepare {ref}: {err}") from err
    reused = {}
    for digest, url in getattr(args, "reuse_asset", None) or []:
        if (target["method"] != "public_head_fork" or digest not in uploads.values()
                or digest in reused or not re.fullmatch(ASSET_URL, url)):
            raise SubmitPRError("invalid or unmatched --reuse-asset SHA256 URL for public fork upload")
        reused[digest] = url
    plan.update(upload_target=target, attachments=uploads, reused_assets=reused)


def upload_fork_media(repo_root: Path, context: RepositoryContext, plan: dict[str, Any], stage: Path) -> str:
    """Upload only after approval. Emit each receipt before the next fallible operation."""
    token = github_token(repo_root)
    target = plan["upload_target"]
    if public_fork_target(context, token) != target:
        raise SubmitPRError("public fork upload target changed; re-run plan")
    urls = dict(plan["reused_assets"])
    body = plan["body"]
    for ref, digest in plan["attachments"].items():
        if digest not in urls:
            path = stage / ref
            mime = mimetypes.guess_type(path.name)[0]
            if not mime or not mime.startswith(("image/", "video/")):
                raise SubmitPRError(f"unsupported attachment {ref}; {UPLOAD_FALLBACK}")
            query = urlencode({"name": path.name, "content_type": mime, "repository_id": target["repository_id"]})
            try:
                with path.open("rb") as stream:
                    response = github_post(token, "/user-attachments/assets?" + query, stream, size=path.stat().st_size)
            except (SubmitPRError, OSError) as err:
                raise SubmitPRError(f"upload stopped at {ref}; keep previous receipts and re-plan: {err}") from err
            url = response.get("url")
            if not isinstance(url, str) or not re.fullmatch(ASSET_URL, url):
                raise SubmitPRError(f"invalid upload URL for {ref}; {UPLOAD_FALLBACK}")
            urls[digest] = url
            print(f"uploaded {ref}: --reuse-asset {digest} {url}", file=sys.stderr, flush=True)
        slot = f"![]({ref})" if Path(ref).suffix.lower() in VIDEO_EXTS else ref
        body = body.replace(slot, urls[digest])
    return body


def update_sources(args: argparse.Namespace, remote: str, body: str) -> dict[str, Path]:
    """Freeze explicit sibling files only. Never discover uploads from remote Markdown."""
    if len(args.attach) > 50:
        raise SubmitPRError("at most 50 files can be attached")
    tokens = _extract_media_tokens(body)
    for kind, ref in tokens - _extract_media_tokens(remote):
        path = Path(ref)
        if (kind == "img" and ref == f"./{path.name}" and path.suffix.lower() in IMAGE_EXTS | VIDEO_EXTS
                and ref not in args.attach):
            raise SubmitPRError(f"new local media reference has no --attach: {ref}")
    sources: dict[str, Path] = {}
    for ref in args.attach:
        path = Path(args.body_file).parent / ref
        ext = path.suffix.lower()
        if ref != f"./{path.name}" or re.search(r"[\s()<>#?\\%]", ref) or ext not in IMAGE_EXTS | VIDEO_EXTS:
            raise SubmitPRError("--attach expects ./filename.ext beside --body-file")
        if ref in sources or tokens["img", ref] != 1:
            raise SubmitPRError(f"expected one visible Markdown image reference for {ref}")
        if ext in VIDEO_EXTS and not re.search(rf"(?:\A|\n\n)!\[\]\({re.escape(ref)}\)(?:\n\n|\n?\Z)", normalize_newlines(body)):
            raise SubmitPRError(f"place ![]({ref}) in a standalone paragraph for video playback")
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise SubmitPRError(f"expected a nonempty regular file for {ref}")
        sources[ref] = path
    return sources


def verify_update_uploads(body: str, actual: str, uploads: dict[str, str]) -> list[str]:
    """Accept only in-place asset substitutions, including an unchanged failed upload."""
    slots = {f"![]({ref})" if Path(ref).suffix.lower() in VIDEO_EXTS else ref: ref for ref in uploads}
    expected = normalize_newlines(body)
    observed = normalize_newlines(actual)
    missing = []
    for slot in sorted(slots, key=expected.index):
        prefix, _, expected = expected.partition(slot)
        if not observed.startswith(prefix):
            raise SubmitPRError("unexpected PR body change during attachment upload; re-run inspect")
        observed = observed[len(prefix):]
        if observed.startswith(slot):
            missing.append(slots[slot])
            observed = observed[len(slot):]
        elif asset := re.match(ASSET_URL, observed):
            observed = observed[asset.end():]
        else:
            raise SubmitPRError(f"unexpected replacement for {slots[slot]}; re-run inspect")
    if not bodies_equal(expected, observed):
        raise SubmitPRError("unexpected PR body change after attachment upload; re-run inspect")
    return missing


def build_update_plan(
    args: argparse.Namespace, repo_root: Path, context: RepositoryContext, protected: set[str],
    *, include_remote: bool, status_text: str | None = None, validated: set[str],
    stage: Path | None = None,
) -> tuple[dict[str, Any], dict[str, Any]]:
    common, pr, commits, files = _collect_update_state(
        args, repo_root, context, protected,
        include_remote=include_remote, allow_missing=False, allow_suffix=False, status_text=status_text, validated=validated,
    )
    assert pr is not None
    base_sha, head_sha = common["base_sha"], common["head_sha"]
    snap = _remote_pr_snapshot(pr)
    _verify_pr_concurrency(
        pr,
        expected_updated_at=getattr(args, "expected_pr_updated_at", None),
        expected_body_sha256=getattr(args, "expected_pr_body_sha256", None),
        expected_title=getattr(args, "expected_pr_title", None),
        context_note="inspect-to-plan mismatch",
    )
    if args.draft and not snap["isDraft"]:
        raise SubmitPRError("--draft cannot be enabled on an existing non-draft PR during --update-existing")

    remote_title = snap["title"]
    if args.title is not None and args.title.strip() != remote_title:
        proposed_title = validate_title_text(args.title)
        has_title_drift = True
    else:
        proposed_title = remote_title
        has_title_drift = False
    if args.issue_policy == "forbid" and AUTO_CLOSE_RE.search(proposed_title):
        raise SubmitPRError("PR title contains a GitHub auto-closing Issue reference")

    proposed_body = apply_pr_body_updates(snap["body"], args)
    has_body_drift = not bodies_equal(snap["body"], proposed_body)
    body_diff = ""
    if has_body_drift:
        body_diff = "".join(difflib.unified_diff(
            normalize_newlines(snap["body"]).splitlines(keepends=True),
            normalize_newlines(proposed_body).splitlines(keepends=True),
            fromfile=f"pr/{snap['number']}/remote.md",
            tofile=f"pr/{snap['number']}/proposed.md",
        ))

    drift_signals = analyze_pr_drift(
        repo_root, base_sha, pr, head_sha, commits, files, proposed_body, proposed_title,
        merge_base=common["merge_base_sha"], remote_base_sha=common["remote_base_sha"],
    )
    plan: dict[str, Any] = {
        **common,
        "draft": snap["isDraft"],
        "issue_policy": args.issue_policy,
        "update_existing": True,
        "pr_number": snap["number"],
        "pr_url": snap["url"],
        "remote_pr": snap,
        "expected_head_sha": head_sha,
        "expected_base_sha": base_sha,
        "expected_pr_updated_at": snap["updatedAt"],
        "expected_pr_body_sha256": snap["body_sha256"],
        "expected_pr_title": remote_title,
        "expected_new_body_sha256": body_fingerprint(proposed_body),
        "title": proposed_title,
        "body": proposed_body,
        "needs_media": args.media_incomplete or args.screenshots_incomplete or body_needs_media(proposed_body, args.ui_change),
        "has_title_drift": has_title_drift,
        "has_body_drift": has_body_drift,
        "has_substantive_drift": has_title_drift or has_body_drift,
        "body_diff": body_diff,
        "commits": commits,
        "files": files,
        "proposed_drift_signals": drift_signals,
    }
    if getattr(args, "attach", None):
        prepare_uploads(plan, args, repo_root, context, update_sources(args, snap["body"], proposed_body), stage)
        locked = [plan[k] for k in ("repository", "head_repository", "pr_number", "base", "head_branch", "title",
                                   "draft", "remote_head_sha", "upload_target", "attachments", "reused_assets")]
        plan["expected_new_body_sha256"] = body_fingerprint(proposed_body + "\0" + json.dumps(locked))
        plan["has_substantive_drift"] = True
    return plan, pr


def list_items(text: str) -> list[str]:
    return [
        match.group(1) for _, line, visible in _iter_body_lines(text)
        if visible and (match := re.match(r"^ {0,3}(?:[-*+]|\d+[.)])[ \t]+(\S.*)", line))
    ]


def quality_warnings(body: str, ui_change: bool) -> list[str]:
    """Flag visible writing patterns without rewriting prose or deciding coverage."""
    sections = parse_pr_body(body).by_key()
    prose = {key: re.sub(r"(?is)<details\b.*?</details>", "", sec.content)
             for key, sec in sections.items() if key != "media"}
    warnings = []
    if len(prose.get("context", "")) > 150:
        warnings.append("Why: consider shortening the problem, impact and goal.")
    for key, low, high in (("changes", 1, 6), ("verification", 1, 3), ("manual_verification", 0, 3)):
        if key not in prose:
            continue
        items = list_items(prose[key] if key == "changes" else sections[key].content)
        if key == "verification" and any(len(item.lstrip("✅❌⚠️ ")) > 60 for item in items):
            warnings.append("verification: shorten long items to about 60 characters.")
        if not low <= len(items) <= high:
            warnings.append(f"{key}: aim for {low}–{high} items.")
        if key == "changes" and any(len(item) > 80 for item in items):
            warnings.append("changes: shorten long items while retaining compatibility risks.")
        if key == "verification" and any(not item.startswith(("✅", "❌", "⚠")) for item in items):
            warnings.append("verification: mark outcomes with ✅, ❌ or ⚠️.")
        if key == "manual_verification" and any(not re.match(r"\[[ xX]\] .+", item) for item in items):
            warnings.append("manual_verification: use a checklist with expected results.")
    if (ui_change or "⚠" in prose.get("verification", "")) and not prose.get("manual_verification", "").strip():
        warnings.append("manual_verification: check whether uncovered scenarios need manual steps.")
    if ui_change and "media" in sections:
        media_text = sections["media"].content
        has_incomplete = UI_SCREENSHOT_NOTICE in media_text or UI_MEDIA_NOTICE in media_text
        has_comparison = (
            (bool(re.search(r"(?i)\bbefore\b", media_text)) and bool(re.search(r"(?i)\bafter\b", media_text)))
            or ("修改前" in media_text and "修改后" in media_text)
            or ("改动前" in media_text and "改动后" in media_text)
            or ("修复前" in media_text and "修复后" in media_text)
        )
        has_video = bool(
            re.search(r"^https://github\.com/user-attachments/assets/[A-Za-z0-9-]+\s*$", media_text, re.M)
            or re.search(r"(?i)\.(?:mp4|mov|webm)(?:[?#>\s)]|$)", media_text)
        )
        if not (has_incomplete or has_comparison or has_video):
            warnings.append(
                "media: UI change has no Before/After comparison; use --compare/--compare-file or note why Before is N/A (e.g. new UI)."
            )
    text = re.sub(r"https?://\S+", "", "\n".join(prose.values()))
    if re.search(r"(?:[\w.-]+/){2,}\S+|\b(?:xcodebuild|python3?|swift test|npm test|git log)\b|\x60{3}", text):
        warnings.append("Use short links and fold necessary reproduction commands.")
    if len(re.findall(r"(?i)\b[0-9a-f]{7,40}\b|第\d+轮|round \d+|追加验证", text)) >= 2:
        warnings.append("Summarize the current diff and results instead of listing history.")
    return warnings


def plan_command(args: argparse.Namespace, repo_root: Path) -> dict[str, Any]:
    validate_update_flags(args)
    with optional_git_locks():
        context = resolve_repository_context(args, repo_root)
        validated: set[str] = set()
        protected = preflight_branch_safety(context, args, validated=validated)
        if getattr(args, "update_existing", False):
            plan, _ = build_update_plan(args, repo_root, context, protected, include_remote=False, validated=validated)
        else:
            plan = build_plan(args, repo_root, context, protected, validated=validated)
    action = plan.pop("branch_action")
    plan["planned_branch_action"] = _planned_branch_action(action)
    plan["quality_warnings"] = quality_warnings(plan["body"], args.ui_change)
    plan["mode"] = "plan"
    return plan


def _list_all_open_prs_for_head(repo_root: Path, plan: dict[str, Any]) -> list[dict[str, Any]]:
    return list_open_prs(
        repo_root, plan["repository"], None, plan["head_query"],
        is_cross=plan["is_cross_repository"], head_repo=plan["head_repository"], allow_multiple=True,
    )


def _ensure_no_stale_sibling_prs(
    all_open: Sequence[dict[str, Any]],
    *,
    head_branch: str,
    head_sha: str,
    exclude_pr_number: int | None = None,
) -> None:
    if stale := [
        p for p in all_open
        if p.get("number") != exclude_pr_number and p.get("headRefOid") != head_sha
    ]:
        raise SubmitPRError(
            f"pushing {head_branch!r} would advance open PR #{stale[0].get('number')} "
            f"(base={stale[0].get('baseRefName')!r}) at head {stale[0].get('headRefOid')} without drift check; "
            "use inspect and --update-existing on that PR (or separate the branches before pushing)"
        )


def apply_update_existing(args: argparse.Namespace, repo_root: Path, stage: Path) -> dict[str, Any]:
    missing_locks = [
        flag for flag, val in (
            ("--expected-head-sha", getattr(args, "expected_head_sha", None)),
            ("--expected-base-sha", getattr(args, "expected_base_sha", None)),
            ("--expected-pr-updated-at", getattr(args, "expected_pr_updated_at", None)),
            ("--expected-pr-body-sha256", getattr(args, "expected_pr_body_sha256", None)),
        ) if not val
    ]
    if getattr(args, "body_file", None) is not None and not getattr(args, "expected_new_body_sha256", None):
        missing_locks.append("--expected-new-body-sha256")
    if missing_locks:
        raise SubmitPRError(f"apply --update-existing requires concurrency lock flags: {', '.join(missing_locks)}")

    validated: set[str] = set()
    context = resolve_repository_context(args, repo_root)
    protected = preflight_branch_safety(context, args, validated=validated)
    if not context.base_explicit:
        head_sha = git_out(repo_root, "rev-parse", "HEAD")
        context, protected, _, _, _ = resolve_target_pr(
            repo_root, context, protected, args, head_sha,
            include_remote=False, allow_missing=False, allow_suffix=False, validated=validated,
        )

    run_command(
        ["git", "fetch", "--no-tags", context.base_remote, f"refs/heads/{context.base_branch}:refs/remotes/{context.base_remote}/{context.base_branch}"],
        cwd=repo_root,
    )
    plan, pr = build_update_plan(args, repo_root, context, protected, include_remote=True, status_text="", validated=validated, stage=stage)
    if plan["base_sha"] != args.expected_base_sha:
        raise SubmitPRError(f"base moved after preview: expected {args.expected_base_sha}, got {plan['base_sha']}")
    if plan["head_sha"] != args.expected_head_sha:
        raise SubmitPRError(f"HEAD changed after preview: expected {args.expected_head_sha}, got {plan['head_sha']}")
    expected_new_fp = getattr(args, "expected_new_body_sha256", None)
    if expected_new_fp is not None and plan["expected_new_body_sha256"] != expected_new_fp:
        raise SubmitPRError(
            f"proposed PR body changed after preview: expected sha256 {expected_new_fp}, got {plan['expected_new_body_sha256']}"
        )
    stale_refs = plan["proposed_drift_signals"]["stale_reference_candidates"]
    if stale_refs and not getattr(args, "allow_stale_references", False):
        tokens = ", ".join(f"{item['token']} ({item['section']})" for item in stale_refs)
        raise SubmitPRError(
            f"PR description still references deleted/missing targets: {tokens}; "
            "update the description or pass --allow-stale-references if intentionally mentioning removals"
        )

    all_open = _list_all_open_prs_for_head(repo_root, plan)
    if any(p.get("number") != plan["pr_number"] and p.get("baseRefName") == plan["base"] for p in all_open):
        raise SubmitPRError(f"multiple open PRs exist for {plan['head_branch']!r} -> {plan['base']!r}")
    _ensure_no_stale_sibling_prs(
        all_open,
        head_branch=plan["head_branch"],
        head_sha=plan["head_sha"],
        exclude_pr_number=plan["pr_number"],
    )

    remote_base_tip(repo_root, plan, check=True)
    branch_action = ensure_local_branch(repo_root, plan["current_branch"], plan["head_branch"], plan["head_sha"])
    push_action = push_head_branch(repo_root, context, plan["head_branch"], plan["head_sha"], expected_tip=plan["remote_head_sha"])

    pr_number = plan["pr_number"]
    repository = plan["repository"]
    has_title_drift = plan["has_title_drift"]
    uploads = plan.get("attachments", {})
    has_body_drift = plan["has_body_drift"] or bool(uploads)
    warning = ""
    orig_title = plan["remote_pr"]["title"]
    push_note = f"branch push {push_action} (head_sha={plan['head_sha']}), PR edit aborted before updating PR #{pr_number}"

    fork_upload = plan.get("upload_target", {}).get("method") == "public_head_fork"

    def check_edit_target() -> None:
        remote_base_tip(repo_root, plan, check=True)
        latest = fetch_pr_view(repo_root, repository, pr_number)
        if latest.get("number") != pr_number:
            raise SubmitPRError("PR number changed concurrently")
        verify_pr(latest, {**plan, "title": orig_title}, check_body=False)
        _verify_pr_concurrency(
            latest,
            expected_updated_at=args.expected_pr_updated_at,
            expected_body_sha256=args.expected_pr_body_sha256,
            expected_title=orig_title,
            require_updated_at=(push_action == "reused"),
            context_note="pre-edit",
        )

    if has_title_drift or has_body_drift:
        try:
            if push_action != "reused":
                wait_for_pr_head(repo_root, repository, pr_number, plan["head_sha"])
            check_edit_target()
            if fork_upload:
                plan["body"] = upload_fork_media(repo_root, context, plan, stage)
                check_edit_target()
        except SubmitPRError as err:
            raise SubmitPRError(f"{push_note}: {err}") from err
        cmd = ["gh", "pr", "edit", str(pr_number), "--repo", repository]
        if has_title_drift:
            cmd.extend(("--title", plan["title"]))
        if has_body_drift:
            body_path = stage / "body.md"
            body_path.write_bytes(plan["body"].encode("utf-8"))
            cmd.extend(("--body-file", str(body_path)))
            if not fork_upload:
                for ref in uploads:
                    cmd.extend(("--attach", str(stage / ref)))
        try:
            run_command(cmd, cwd=repo_root)
        except SubmitPRError as err:
            warning = str(err)
        try:
            pr = fetch_pr_view(repo_root, repository, pr_number)
        except SubmitPRError as err:
            raise SubmitPRError(
                f"branch push {push_action} (head_sha={plan['head_sha']}) and gh pr edit executed for PR #{pr_number}, "
                f"but post-edit verification read failed: {err}\n{warning}"
            ) from err
        if warning and (not uploads or bodies_equal(pr.get("body") or "", plan["remote_pr"]["body"])):
            raise SubmitPRError(f"branch push {push_action}, PR #{pr_number} edit failed; inspect before retry: {warning}")
        pr_action = "updated"
    else:
        try:
            pr = wait_for_pr_head(repo_root, repository, pr_number, plan["head_sha"]) if push_action != "reused" else pr
        except SubmitPRError as err:
            raise SubmitPRError(
                f"branch push {push_action} (head_sha={plan['head_sha']}) succeeded for PR #{pr_number} (body untouched), "
                f"but post-push verification read failed: {err}"
            ) from err
        pr_action = "reused"

    remote_base_tip(repo_root, plan, check=True, note=f"PR #{pr_number} final verification: ")
    extra: dict[str, Any] = {}
    verification: dict[str, Any] = {}
    if fork_upload:
        verification["attachments_status"] = "uploaded"
        if warning:
            extra["attachment_warning"] = warning
    elif uploads:
        try:
            missing = verify_update_uploads(plan["body"], pr.get("body") or "", uploads)
        except SubmitPRError as err:
            raise SubmitPRError(f"branch push {push_action}, PR #{pr_number}: {err}\n{warning}") from err
        verification["attachments_status"] = "partial_failure" if missing or warning else "uploaded"
        extra["missing_attachments"] = missing
        if missing or warning:
            extra["attachment_warning"] = warning or "gh left local attachment references in the PR body"
            plan["needs_media"] = True
    verify_pr(
        pr, plan,
        require_head_sha=True,
        check_body=fork_upload or not uploads,
        exact_trailing=True,
    )
    return {
        "mode": "apply",
        "update_existing": True,
        "repository": repository,
        "base_remote": plan["base_remote"],
        "base": plan["base"],
        "base_sha": plan["base_sha"],
        "merge_base_sha": plan["merge_base_sha"],
        "base_is_ancestor": plan["base_is_ancestor"],
        "previous_remote_head_sha": plan["remote_head_sha"],
        "mergeable": pr.get("mergeable") or "UNKNOWN",
        "head_repository": plan["head_repository"],
        "head_remote": plan["head_remote"],
        "head": plan["head_branch"],
        "head_sha": plan["head_sha"],
        "is_cross_repository": plan["is_cross_repository"],
        "draft": plan["draft"],
        "issue_policy": plan["issue_policy"],
        "branch_action": branch_action,
        "push_action": push_action,
        "pr_action": pr_action,
        "title_updated": has_title_drift,
        "body_updated": has_body_drift,
        "needs_media": plan["needs_media"],
        "pr_number": pr.get("number"),
        "pr_url": pr.get("url"),
        "pr_updated_at": pr.get("updatedAt"),
        "pr_body_sha256": body_fingerprint(pr.get("body") or ""),
        **extra,
        "pr_verification": {
            **verification,
            "status": "passed",
            "state": pr.get("state"),
            "title": pr.get("title"),
            "head_sha": pr.get("headRefOid"),
        },
    }


def apply_command(args: argparse.Namespace, repo_root: Path) -> dict[str, Any]:
    validate_update_flags(args)
    if run_command(["git", "status", "--porcelain=v1", "--untracked-files=all"], cwd=repo_root).stdout.strip():
        raise SubmitPRError("apply requires a clean working tree; commit staged content and preserve unstaged/untracked files")
    with tempfile.TemporaryDirectory(prefix="submit-pr-") as tmpdir:
        if getattr(args, "update_existing", False):
            return apply_update_existing(args, repo_root, Path(tmpdir))
        return apply_create(args, repo_root, Path(tmpdir))


def apply_create(args: argparse.Namespace, repo_root: Path, stage: Path) -> dict[str, Any]:
    if not args.expected_plan_sha256:
        raise SubmitPRError("creation requires --expected-plan-sha256 from plan")
    content = prepare_content(args)
    files = expand_attachment_files(content.media_files)
    validated: set[str] = set()
    context = resolve_repository_context(args, repo_root)
    protected = preflight_branch_safety(context, args, validated=validated)

    # Fetch base first so ensure_commit_range sees the exact remote base.
    run_command(["git", "fetch", "--no-tags", context.base_remote, f"refs/heads/{context.base_branch}:refs/remotes/{context.base_remote}/{context.base_branch}"], cwd=repo_root)
    plan = build_plan(args, repo_root, context, protected, status_text="", content=content, validated=validated, stage=stage)
    if args.expected_head_sha and plan["head_sha"] != args.expected_head_sha:
        raise SubmitPRError(f"HEAD changed after preview: expected {args.expected_head_sha}, got {plan['head_sha']}")

    if plan["plan_sha256"] != args.expected_plan_sha256:
        raise SubmitPRError("PR target or content changed after preview; run plan again")

    all_open = _list_all_open_prs_for_head(repo_root, plan)
    open_prs = [p for p in all_open if p.get("baseRefName") == plan["base"]]
    other_prs = [p for p in all_open if p.get("baseRefName") != plan["base"]]
    if len(open_prs) > 1:
        raise SubmitPRError("multiple open PRs exist for the same head/base")
    if not context.base_explicit and not open_prs and other_prs:
        raise SubmitPRError(
            f"open PR #{other_prs[0].get('number')} already exists for {plan['head_branch']!r} targeting base {other_prs[0].get('baseRefName')!r}; "
            "use inspect and --update-existing (or pass explicit --base to target another base)"
        )
    _ensure_no_stale_sibling_prs(other_prs, head_branch=plan["head_branch"], head_sha=plan["head_sha"])
    if open_prs:
        if "headRepositoryOwner" not in open_prs[0]:
            open_prs = [fetch_pr_view(repo_root, plan["repository"], open_prs[0]["number"], fields=PR_JSON_FIELDS)]
        if open_prs[0].get("headRefOid") != plan["head_sha"]:
            raise SubmitPRError(
                f"open PR #{open_prs[0].get('number')} already exists at head {open_prs[0].get('headRefOid')}; "
                "use inspect and --update-existing to run drift check before pushing new commits"
            )
        verify_pr(open_prs[0], plan, require_head_sha=False, check_body=True, ignore_media_section=bool(files))

    branch_action = ensure_local_branch(repo_root, plan["current_branch"], plan["head_branch"], plan["head_sha"])
    push_action = push_head_branch(repo_root, context, plan["head_branch"], plan["head_sha"])

    warning = ""
    fork_upload = plan.get("upload_target", {}).get("method") == "public_head_fork" and not open_prs
    if open_prs:
        pr = open_prs[0]
        pr_action = "reused"
        if pr.get("headRefOid") != plan["head_sha"]:
            pr = run_json(["gh", "pr", "view", str(pr["number"]), "--repo", plan["repository"], "--json", PR_JSON_FIELDS], cwd=repo_root)
        verify_pr(pr, plan, require_head_sha=True, check_body=True, ignore_media_section=bool(files))
    else:
        if fork_upload:
            def check_create_target() -> None:
                remote_base_tip(repo_root, plan, check=True)
                ref = f"refs/heads/{plan['head_branch']}"
                if git_out(repo_root, "ls-remote", "--heads", context.head_push_url, ref) != f"{plan['head_sha']}\t{ref}":
                    raise SubmitPRError("remote head moved; re-run inspect/plan")
                if _list_all_open_prs_for_head(repo_root, plan) != all_open:
                    raise SubmitPRError("open PRs changed; re-run inspect/plan")

            try:
                check_create_target()
                plan["body"] = upload_fork_media(repo_root, context, plan, stage)
                check_create_target()
            except SubmitPRError as err:
                raise SubmitPRError(f"branch push {push_action}, PR creation aborted: {err}") from err
        body_file = stage / "body.md"
        body_file.write_text(plan["body"], encoding="utf-8")
        cmd = [
            "gh", "pr", "create", "--repo", plan["repository"], "--base", plan["base"],
            "--head", plan["head_query"], "--title", plan["title"], "--body-file", str(body_file),
            *(["--draft"] if plan["draft"] else []),
        ]
        if not fork_upload:
            for idx, item in enumerate(files, start=1):
                staged = stage / attachment_path(idx, item.source)
                cmd.extend(("--attach", f"{staged}#{item.label}" if item.kind == "screenshot" else str(staged)))
        res = run_command(cmd, cwd=repo_root, check=not files)
        url = res.stdout.strip().splitlines()[-1] if res.stdout.strip() else ""
        if not re.fullmatch(rf"https://github\.com/{re.escape(plan['repository'])}/pull/[1-9]\d*", url):
            raise SubmitPRError(f"gh pr create did not return a PR URL: {res.stderr.strip()}")
        if res.returncode != 0:
            warning = res.stderr.strip() or f"gh pr create exited {res.returncode}; check attachments"
        pr = run_json(["gh", "pr", "view", url, "--repo", plan["repository"], "--json", PR_JSON_FIELDS], cwd=repo_root)
        verify_pr(pr, plan, exact_trailing=fork_upload, ignore_media_section=bool(files) and not fork_upload)
        if fork_upload:
            remote_base_tip(repo_root, plan, check=True)
        pr_action = "created"

    verification: dict[str, Any] = {
        "status": "passed", "state": pr.get("state"), "title": pr.get("title"),
        "head_sha": pr.get("headRefOid"), "body_checked": "non_media_sections" if files and not fork_upload else "full",
    }
    if files:
        verification["attachments_status"] = (
            "skipped_reused_pr" if pr_action == "reused"
            else "partial_failure" if warning
            else "uploaded"
        )
    result: dict[str, Any] = {
        "mode": "apply", "repository": plan["repository"], "base_remote": plan["base_remote"], "base": plan["base"],
        "head_repository": plan["head_repository"], "head_remote": plan["head_remote"],
        "head": plan["head_branch"], "head_sha": plan["head_sha"],
        "is_cross_repository": plan["is_cross_repository"], "draft": plan["draft"], "issue_policy": plan["issue_policy"],
        "branch_action": branch_action, "push_action": push_action, "pr_action": pr_action,
        "pr_number": pr.get("number"), "pr_url": pr.get("url"),
        "pr_verification": verification,
        "needs_media": plan["needs_media"],
    }
    if files:
        # Only uploads can change the verified body. Keep explicit URL media types otherwise.
        result["needs_media"] = (
            content.media_incomplete or bool(warning) or pr_action == "reused"
            or body_needs_media(pr.get("body") or "", content.ui_change and not content.media)
        )
    if warning:
        result["attachment_warning"] = warning
    return result


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Preflight, inspect, plan, or submit/update a GitHub PR from the current checkout.")
    subs = parser.add_subparsers(dest="command", required=True)
    for cmd in ("preflight", "inspect", "plan", "apply"):
        sub = subs.add_parser(cmd)
        for flag in ("--repo", "--repo-root", "--base", "--base-remote", "--head-remote", "--head-branch"):
            sub.add_argument(flag)
        sub.add_argument("--protected-branch", action="append", default=[])
        if cmd == "preflight":
            continue
        if cmd == "inspect":
            sub.add_argument("--pr", type=int)
            sub.add_argument("--issue-policy", choices=("neutral", "allow", "forbid"), default="neutral")
            continue
        for flag in ("--title", "--context", "--changes", "--verification"):
            sub.add_argument(flag)
        sub.add_argument("--manual-verification", help="Markdown checklist of manual steps and expected results")
        sub.add_argument("--historical-pr", action="append", nargs=2, default=[], metavar=("URL", "RELATION"))
        sub.add_argument("--issue", action="append", default=[])
        sub.add_argument("--related-pr", action="append", nargs=2, default=[])
        sub.add_argument("--issue-policy", choices=("neutral", "allow", "forbid"), default="neutral")
        sub.add_argument("--ui-change", action="store_true")
        for opt in ("screenshot", "video"):
            sub.add_argument(f"--{opt}", action=AppendMedia, dest="media", nargs=2, default=[])
            sub.add_argument(f"--{opt}-file", action=AppendMedia, dest="media_files", nargs=2, default=[])
        sub.add_argument("--compare", action=AppendMedia, dest="media", nargs=3, default=[], metavar=("LABEL", "BEFORE_URL", "AFTER_URL"))
        sub.add_argument("--compare-file", action=AppendMedia, dest="media_files", nargs=3, default=[], metavar=("LABEL", "BEFORE_PATH", "AFTER_PATH"))
        sub.add_argument("--screenshots-incomplete", action="store_true")
        sub.add_argument("--media-incomplete", action="store_true")
        sub.add_argument("--draft", action="store_true")
        sub.add_argument("--update-existing", action="store_true")
        sub.add_argument("--pr", type=int)
        sub.add_argument("--body-file")
        sub.add_argument("--allow-media-change", action="store_true")
        sub.add_argument("--attach", action="append", default=[], help="Update only: ./filename beside --body-file (repeatable)")
        sub.add_argument("--reuse-asset", action="append", nargs=2, metavar=("SHA256", "URL"),
                         help="Reuse a verified public fork upload receipt (repeatable)")
        sub.add_argument("--allow-stale-references", action="store_true")
        sub.add_argument("--expected-pr-updated-at")
        sub.add_argument("--expected-pr-body-sha256")
        sub.add_argument("--expected-pr-title")
        if cmd == "apply":
            sub.add_argument("--expected-plan-sha256", help="Creation plan fingerprint from plan")
            sub.add_argument("--expected-head-sha")
            sub.add_argument("--expected-base-sha")
            sub.add_argument("--expected-new-body-sha256")
    return parser


def main() -> int:
    try:
        args = build_parser().parse_args()
        cwd = Path(args.repo_root).resolve() if args.repo_root else Path.cwd()
        repo_root = Path(git_out(cwd, "rev-parse", "--show-toplevel")).resolve()
        handlers = {"preflight": preflight_command, "inspect": inspect_command, "plan": plan_command, "apply": apply_command}
        print(json.dumps(handlers[args.command](args, repo_root), ensure_ascii=False, indent=2, sort_keys=True))
        return 0
    except SubmitPRError as err:
        print(f"submit-pr: error: {err}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

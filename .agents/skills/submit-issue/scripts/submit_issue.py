#!/usr/bin/env python3
"""Plan and safely create or reuse a GitHub Issue for Easydict."""

from __future__ import annotations

import argparse
from contextlib import contextmanager
from dataclasses import dataclass
from http.client import HTTPException
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any, BinaryIO, Sequence
from urllib.parse import urlsplit
from urllib.request import urlopen
from zipfile import BadZipFile, ZipFile


ASSETS_DIR = Path(__file__).resolve().parents[1] / "assets"
LANGS = ("zh", "en")
NO_RESPONSE = "_No response_"
KIND_SPECS: dict[str, tuple[str, tuple[str, ...], tuple[str, ...]]] = {
    "bug": (
        "bug",
        ("description", "reproducible", "steps", "expected", "app_version", "device", "logs"),
        ("solution",),
    ),
    "feature": (
        "enhancement",
        ("description", "use_case"),
        ("solution",),
    ),
}
ALL_CONTENT_FIELDS = (
    "description", "reproducible", "steps", "expected",
    "app_version", "device", "logs", "solution", "use_case",
)
SCREENSHOT_NOTICES = {
    "zh": "请在 GitHub Issue 页面补充截图或录屏。",
    "en": "Please add screenshots or recordings on the GitHub Issue page.",
}
SECTION_HEADERS = {
    "screenshots": {"zh": "### 截图", "en": "### Screenshot"},
    "references": {"zh": "### 关联上下文", "en": "### References"},
}
VAGUE_VERSION_VALUES = {"latest", "最新", "最新版本", "n/a", "none", "unknown", "未知", "tbd"}
VERSION_TOKEN_RE = re.compile(r"(?<!\d)\d+\.\d+(?:\.\d+)?(?:[-+][0-9A-Za-z.-]+)?(?![\d.])")
REPRODUCIBLE_TRUE = {"yes", "true", "reproducible", "可重现"}
REPRODUCIBLE_FALSE = {"no", "false", "non-reproducible", "不可重现"}
REPRODUCIBLE_PREFIXES = ("可重现", "不可重现", "reproducible", "non-reproducible")

IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg"}
VIDEO_EXTS = {".mp4", ".mov", ".webm"}
MEDIA_EXTS = IMAGE_EXTS | VIDEO_EXTS
ARCHIVE_LOG_EXTS = {".zip", ".tar", ".gz", ".tgz", ".7z", ".rar", ".log", ".txt"}
REPOSITORY = "tisfeng/Easydict"
MAX_LOG_BYTES = 100 * 1024 * 1024
TITLE_PREFIX_RE = re.compile(
    r"^(?:🐞\s*(?:反馈问题[：:]|Bug Report[：:])?|🚀\s*(?:功能建议[：:]|Feature Request[：:])?)\s*",
    re.IGNORECASE,
)
REFERENCE_RES = (
    re.compile(r"^#[1-9]\d*$"),
    re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[1-9]\d*$"),
    re.compile(r"^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/(?:issues|pull)/[1-9]\d*/?$"),
)
REPO_GRAPHQL = """query($owner:String!,$name:String!){
  repository(owner:$owner,name:$name){
    nameWithOwner isArchived hasIssuesEnabled
    labels(first:100){ nodes { name } pageInfo { hasNextPage } }
  }
}"""


class SubmitIssueError(RuntimeError):
    """Raised when Issue planning or submission is unsafe or invalid."""


@dataclass(frozen=True)
class RepoMetadata:
    name_with_owner: str
    is_archived: bool
    has_issues_enabled: bool
    labels: list[str]
    labels_complete: bool


@contextmanager
def optional_git_locks():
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
    env = dict(os.environ, GH_HOST="github.com", GH_REPO=REPOSITORY)
    try:
        res = subprocess.run(list(cmd), cwd=cwd, env=env, timeout=180, check=False, capture_output=True, text=True)
    except subprocess.TimeoutExpired as exc:
        raise SubmitIssueError("command timed out; verify remote state before retrying") from exc
    if check and res.returncode != 0:
        detail = res.stderr.strip() or res.stdout.strip()
        raise SubmitIssueError(f"command failed ({res.returncode}): {' '.join(cmd)}\n{detail}")
    return res


def run_json(cmd: Sequence[str], *, cwd: Path) -> Any:
    res = run_command(cmd, cwd=cwd)
    try:
        return json.loads(res.stdout)
    except json.JSONDecodeError as err:
        raise SubmitIssueError(f"command did not return valid JSON: {' '.join(cmd)}") from err


def validate_single_line(value: str, label: str) -> None:
    if not value.strip() or len(value.splitlines()) != 1 or re.search(r"[\x00-\x1f\x7f]", value):
        raise SubmitIssueError(f"{label} must be a non-empty single line")


def validate_https_url(url: str, label: str) -> None:
    try:
        p = urlsplit(url)
        ok = p.scheme == "https" and bool(p.hostname) and p.username is None and p.password is None
    except ValueError:
        ok = False
    if not ok or re.search(r"[\s\x00-\x1f\x7f<>\\]", url):
        raise SubmitIssueError(f"{label} must be a valid HTTPS URL")


def validate_app_version(value: str) -> str:
    cleaned = value.strip()
    validate_single_line(cleaned, "bug issue --app-version")
    if cleaned.casefold() in VAGUE_VERSION_VALUES or not VERSION_TOKEN_RE.search(cleaned):
        raise SubmitIssueError(
            "bug issue --app-version must include a concrete Easydict version number (e.g. '2.28.1'), "
            f"got {value!r}"
        )
    return cleaned


def normalize_reproducible(value: str, lang: str) -> str:
    cleaned = value.strip()
    validate_single_line(cleaned, "bug issue --reproducible")
    folded = cleaned.casefold()
    if folded in REPRODUCIBLE_TRUE:
        return "可重现" if lang == "zh" else "Reproducible"
    if folded in REPRODUCIBLE_FALSE:
        return "不可重现" if lang == "zh" else "Non-reproducible"
    for prefix in REPRODUCIBLE_PREFIXES:
        if folded.startswith(prefix) and (len(cleaned) == len(prefix) or not cleaned[len(prefix)].isalnum()):
            return cleaned
    raise SubmitIssueError(
        "bug issue --reproducible must state whether the bug is reproducible "
        "(e.g. '可重现', '不可重现', 'Reproducible', 'Non-reproducible')"
    )


def _parse_repo_node(node: dict[str, Any]) -> RepoMetadata:
    conn = node.get("labels") or {}
    names = [n["name"] for n in (conn.get("nodes") or []) if isinstance(n, dict) and isinstance(n.get("name"), str)]
    return RepoMetadata(
        name_with_owner=node["nameWithOwner"],
        is_archived=bool(node.get("isArchived")),
        has_issues_enabled=bool(node.get("hasIssuesEnabled")),
        labels=names,
        labels_complete=not (conn.get("pageInfo") or {}).get("hasNextPage", False),
    )


def fetch_repository(cwd: Path, repository: str) -> RepoMetadata:
    owner, name = repository.split("/", 1)
    payload = run_json(
        ["gh", "api", "graphql", "-f", f"query={REPO_GRAPHQL}", "-f", f"owner={owner}", "-f", f"name={name}"],
        cwd=cwd,
    )
    node = ((payload.get("data") or {}) if isinstance(payload, dict) else {}).get("repository")
    if not isinstance(node, dict) or not isinstance(node.get("nameWithOwner"), str):
        raise SubmitIssueError(f"cannot resolve GitHub repository metadata: {repository}")
    return _parse_repo_node(node)


def resolve_repository(args: argparse.Namespace, cwd: Path) -> RepoMetadata:
    if args.repo and args.repo.strip().casefold() != REPOSITORY.casefold():
        raise SubmitIssueError(f"only {REPOSITORY} is supported")
    target = fetch_repository(cwd, REPOSITORY)
    if target.name_with_owner.casefold() != REPOSITORY.casefold():
        raise SubmitIssueError("unexpected GitHub repository")
    if target.is_archived:
        raise SubmitIssueError(f"repository {target.name_with_owner} is archived and cannot accept new issues")
    if not target.has_issues_enabled:
        raise SubmitIssueError(f"issues are disabled on repository {target.name_with_owner}")
    return target


def resolve_labels(cwd: Path, target: RepoMetadata, kind: str, requested_labels: Sequence[str], *, no_default: bool) -> tuple[tuple[str, ...], bool]:
    if target.labels_complete:
        raw_names = target.labels
    else:
        payload = run_json(["gh", "label", "list", "--repo", target.name_with_owner, "--limit", "1000", "--json", "name"], cwd=cwd)
        raw_names = [item["name"] for item in payload if isinstance(item, dict) and isinstance(item.get("name"), str)]

    available = {name.casefold(): name for name in raw_names}
    if requested_labels:
        resolved: list[str] = []
        missing: list[str] = []
        seen: set[str] = set()
        for raw in requested_labels:
            cleaned = raw.strip()
            validate_single_line(cleaned, "issue label")
            folded = cleaned.casefold()
            if folded in seen:
                raise SubmitIssueError(f"duplicate issue label: {cleaned!r}")
            seen.add(folded)
            if folded in available:
                resolved.append(available[folded])
            else:
                missing.append(cleaned)
        if missing:
            raise SubmitIssueError(f"unknown repository label(s) for {target.name_with_owner}: {', '.join(missing)}")
        return tuple(resolved), False

    if not no_default:
        default_name = KIND_SPECS[kind][0]
        if canonical := available.get(default_name.casefold()):
            return (canonical,), True
    return (), False


LOG_URL = re.compile(r"https://github\.com/user-attachments/files/[1-9][0-9]*/[\w.%+-]+\.zip", re.I)


def validate_log_zip(source: Path | BinaryIO) -> None:
    try:
        with ZipFile(source) as archive:
            if any(
                entry.file_size > 0
                and not (entry.flag_bits & 1)  # encrypted
                and entry.filename.lower().endswith((".log", ".ips", ".crash"))
                for entry in archive.infolist()
            ):
                return
    except (OSError, BadZipFile, ValueError) as exc:
        raise SubmitIssueError(f"Cannot verify --logs ZIP: {exc}") from exc
    raise SubmitIssueError("--logs ZIP must contain a non-empty, unencrypted runtime log or crash report")


def verify_uploaded_logs(url: str) -> None:
    try:
        with urlopen(url, timeout=30) as response, tempfile.TemporaryFile() as tmp:
            while chunk := response.read(64 * 1024):
                if tmp.tell() + len(chunk) > MAX_LOG_BYTES:
                    raise SubmitIssueError("--logs ZIP exceeds download limit")
                tmp.write(chunk)
            validate_log_zip(tmp)
    except (OSError, HTTPException) as exc:
        raise SubmitIssueError(f"Cannot download --logs ZIP: {exc}") from exc


def log_attachment(value: str, command: str, lang: str) -> str:
    if LOG_URL.fullmatch(value):
        return f"[logs.zip]({value})"
    if command == "plan" and value.lower().endswith(".zip") and "://" not in value:
        validate_log_zip(Path(value))
        return "日志 ZIP（提交前上传）" if lang == "zh" else "Log ZIP (upload before submission)"
    raise SubmitIssueError("Bug --logs requires a GitHub ZIP attachment URL (plan also accepts a local ZIP)")


def render_issue_body(
    args: argparse.Namespace,
    *,
    staged_attachments: Sequence[tuple[str, str, bool]] = (),
) -> tuple[str, bool]:
    kind = args.kind
    lang = args.lang
    _, required, optional = KIND_SPECS[kind]
    title = args.title.strip()
    if not title or "\n" in title or "\r" in title or len(title) > 256 or re.search(r"[\x00-\x1f\x7f]", title):
        raise SubmitIssueError("Issue title must be a non-empty single line <= 256 characters")

    allowed = set(required) | set(optional)
    values: dict[str, str] = {}
    for field in ALL_CONTENT_FIELDS:
        val = getattr(args, field).strip()
        if field not in allowed and val:
            raise SubmitIssueError(f"--{field.replace('_', '-')} is not supported for issue kind {kind!r}")
        if field in allowed:
            if field == "reproducible":
                values[field] = normalize_reproducible(val, lang)
            elif field == "app_version":
                values[field] = validate_app_version(val)
            elif field == "logs":
                values[field] = log_attachment(val, args.command, lang)
            elif field == "device":
                validate_single_line(val, "bug issue --device")
                values[field] = val
            elif field in required and not val:
                raise SubmitIssueError(f"{kind} issue --{field.replace('_', '-')} must not be empty")
            else:
                values[field] = val or NO_RESPONSE

    refs: list[str] = []
    seen_refs: set[str] = set()
    for raw in args.reference:
        cleaned = raw.strip()
        validate_single_line(cleaned, "reference")
        target = cleaned.split(maxsplit=1)[0]
        if not any(p.fullmatch(target) for p in REFERENCE_RES):
            validate_https_url(target, "reference target")
        key = target.rstrip("/").casefold()
        if key in seen_refs:
            raise SubmitIssueError(f"duplicate reference: {target!r}")
        seen_refs.add(key)
        refs.append("- " + " — ".join(cleaned.split(maxsplit=1)))

    screenshots: list[str] = []
    for label, url in args.screenshot:
        validate_single_line(label, "screenshot label")
        validate_https_url(url.strip(), "screenshot URL")
        escaped = re.sub(r"([\\\[\]])", r"\\\1", label.strip())
        screenshots.append(f"![{escaped}](<{url.strip()}>)")

    for label, rel_path, is_vid in staged_attachments:
        if not is_vid:
            escaped = re.sub(r"([\\\[\]])", r"\\\1", label)
            screenshots.append(f"![{escaped}](./{rel_path})")

    screenshot_note = getattr(args, "screenshot_note", "").strip()
    if screenshot_note:
        screenshots.append(screenshot_note)

    has_media = bool(args.screenshot or staged_attachments or screenshot_note)
    needs_screenshots = args.screenshots_incomplete or (args.has_screenshots and not has_media)
    if args.screenshots_incomplete or (needs_screenshots and not staged_attachments):
        screenshots.append(SCREENSHOT_NOTICES[lang])

    values["screenshots"] = "\n\n".join(screenshots) if screenshots else NO_RESPONSE

    template = (ASSETS_DIR / f"{kind}_{lang}.md").read_text(encoding="utf-8")
    body = re.sub(r"\{\{([a-z_]+)\}\}", lambda m: values[m.group(1)], template).rstrip()

    if kind == "feature" and screenshots:
        body += f"\n\n{SECTION_HEADERS['screenshots'][lang]}\n\n" + "\n\n".join(screenshots)
    if refs:
        body += f"\n\n{SECTION_HEADERS['references'][lang]}\n\n" + "\n".join(refs)

    return body + "\n", needs_screenshots


def attachment_files(args: argparse.Namespace) -> tuple[tuple[str, Path, bool], ...]:
    raw_items = getattr(args, "screenshot_file", ())
    files: list[tuple[str, Path, bool]] = []
    for label, path_str in raw_items:
        cleaned = label.strip()
        validate_single_line(cleaned, "attachment label")
        path = Path(path_str).absolute()
        suffix = path.suffix.lower()
        if suffix not in MEDIA_EXTS:
            if suffix in ARCHIVE_LOG_EXTS:
                raise SubmitIssueError(
                    f"unsupported attachment file type {suffix!r}: {path}. "
                    "Upload the ZIP in the GitHub web editor and pass its attachment URL via --logs."
                )
            raise SubmitIssueError(f"unsupported attachment file type: {path}")
        files.append((cleaned, path, suffix in VIDEO_EXTS))
    if len(files) > 50:
        raise SubmitIssueError("--screenshot-file accepts at most 50 files")
    img_labels = [lbl for lbl, _, is_vid in files if not is_vid]
    if len(set(img_labels)) != len(img_labels):
        raise SubmitIssueError("--screenshot-file image labels must be distinct")
    if len({p.resolve() for _, p, _ in files}) != len(files):
        raise SubmitIssueError("the same attachment file cannot be attached twice")
    for _, path, _ in files:
        if not path.is_file() or path.stat().st_size <= 0:
            raise SubmitIssueError(f"attachment file is missing or empty: {path}")
    return tuple(files)


def search_duplicates(cwd: Path, repository: str, title: str, explicit_query: str | None) -> list[dict[str, Any]]:
    if explicit_query is not None:
        query = re.sub(r"[\x00-\x1f\x7f]+", " ", explicit_query).strip()[:120]
    else:
        stripped = TITLE_PREFIX_RE.sub("", title.strip())
        query = re.sub(r"\s+", " ", re.sub(r'["\'\x00-\x1f\x7f]+', " ", stripped)).strip(" :-：")[:120]
    if not query:
        return []
    payload = run_json(
        ["gh", "issue", "list", "--repo", repository, "--state", "all", "--limit", "10", "--search", query, "--json", "number,title,url,state,labels"],
        cwd=cwd,
    )
    return [
        {
            "number": item.get("number"), "title": item.get("title"), "url": item.get("url"),
            "state": item.get("state"),
            "labels": [l["name"] for l in (item.get("labels") or []) if isinstance(l, dict) and isinstance(l.get("name"), str)],
        }
        for item in payload if isinstance(item, dict)
    ]


def exact_matches(cwd: Path, title: str) -> list[dict[str, Any]]:
    query = """query($endCursor:String) {
      repository(owner:"tisfeng", name:"Easydict") {
        issues(first:100, states:OPEN, after:$endCursor) {
          nodes { number title url } pageInfo { hasNextPage endCursor }
        }
      }
    }"""
    pages = run_json(["gh", "api", "graphql", "--paginate", "--slurp", "-f", f"query={query}"], cwd=cwd)
    if not pages:
        raise SubmitIssueError("missing exact duplicate search results")
    matches = []
    for index, page in enumerate(pages):
        data = page["data"]["repository"]["issues"]
        if page.get("errors") or data["pageInfo"]["hasNextPage"] != (index + 1 < len(pages)):
            raise SubmitIssueError("incomplete exact duplicate search")
        matches.extend(row for row in data["nodes"] if row["title"] == title)
    return matches


def read_issue(cwd: Path, url: str) -> dict[str, Any]:
    return run_json(["gh", "issue", "view", url, "--repo", REPOSITORY, "--json", "number,title,url,body,state,labels"], cwd=cwd)


def verify_media(expected: str, actual: str, refs: Sequence[tuple[str, str, bool]]) -> bool:
    """Compare all text, allowing gh to rewrite only generated destinations."""
    pattern = re.escape(expected)
    videos = 0
    for label, path, video in refs:
        if video:
            videos += 1
            continue
        escaped = re.sub(r"([\\\[\]])", r"\\\1", label)
        prefix = f"![{escaped}]("
        image = f"{prefix}./{path})"
        if expected.count(image) != 1:
            raise SubmitIssueError("ambiguous staged image in Issue body")
        replacement = re.escape(prefix) + r"(https://[^\s()]+|" + re.escape("./" + path) + r")\)"
        pattern = pattern.replace(re.escape(image), replacement)
    pattern += rf"((?:\n+https://github\.com/user-attachments/assets/[\w-]+){{0,{videos}}})"
    match = re.fullmatch(pattern, actual)
    if not match:
        raise SubmitIssueError("body differs outside uploaded media")
    *images, suffix = match.groups()
    return all(url.startswith("https://") for url in images) and suffix.count("https://") == videos


def verify_issue(
    issue: dict[str, Any], title: str, labels: Sequence[str], body: str, *, logs: str, lang: str,
    refs: Sequence[tuple[str, str, bool]] = (),
) -> bool:
    mismatches: list[str] = []
    if issue.get("state") != "OPEN":
        mismatches.append(f"state: expected 'OPEN', got {issue.get('state')!r}")
    if issue.get("title") != title:
        mismatches.append(f"title: expected {title!r}, got {issue.get('title')!r}")
    actual_labels = sorted(l["name"] for l in (issue.get("labels") or []) if isinstance(l, dict) and isinstance(l.get("name"), str))
    if actual_labels != sorted(labels):
        mismatches.append(f"labels: expected {sorted(labels)!r}, got {actual_labels!r}")
    actual_body = (issue.get("body") or "").replace("\r\n", "\n").rstrip()
    expected = body.replace("\r\n", "\n").rstrip()
    if not refs and actual_body != expected:
        mismatches.append("body differs from the generated Issue body")
    if logs:
        # gh rewrites media URLs, but the log attachment must remain in its section.
        header = "### 运行日志（zip 文件）" if lang == "zh" else "### Runtime log(zip file)"
        section = f"{header}\n\n[logs.zip]({logs})"
        if section not in actual_body:
            mismatches.append("missing or changed log attachment")
    if mismatches:
        raise SubmitIssueError("existing or created Issue failed verification:\n- " + "\n- ".join(mismatches))
    return not refs or verify_media(expected, actual_body, refs)


def plan_command(args: argparse.Namespace, cwd: Path) -> dict[str, Any]:
    body, needs_screenshots = render_issue_body(args)
    title = args.title.strip()
    with optional_git_locks():
        target = resolve_repository(args, cwd)
        duplicates = search_duplicates(cwd, target.name_with_owner, title, args.search_query)
        labels, default_applied = resolve_labels(cwd, target, args.kind, args.label, no_default=args.no_default_label)
    return {
        "mode": "plan", "repository": target.name_with_owner, "kind": args.kind, "lang": args.lang,
        "labels": list(labels), "default_label_applied": default_applied,
        "title": title, "body": body, "needs_screenshots": needs_screenshots,
        "potential_duplicates": duplicates,
    }


def apply_command(args: argparse.Namespace, cwd: Path) -> dict[str, Any]:
    body, needs_screenshots = render_issue_body(args)
    files = attachment_files(args)
    if args.kind == "bug":
        verify_uploaded_logs(args.logs.strip())
    title = args.title.strip()

    target = resolve_repository(args, cwd)
    labels, default_applied = resolve_labels(cwd, target, args.kind, args.label, no_default=args.no_default_label)

    open_issues = exact_matches(cwd, title)
    if len(open_issues) > 1:
        raise SubmitIssueError("multiple open Issues exist with the same exact title")

    staged_refs = tuple(
        (lbl, f"attachments/attachment-{idx}{path.suffix.lower()}", is_vid)
        for idx, (lbl, path, is_vid) in enumerate(files, start=1)
    )
    upload_body = render_issue_body(args, staged_attachments=staged_refs)[0] if files else body
    warning = ""
    if open_issues:
        issue = read_issue(cwd, open_issues[0]["url"])
        if files:
            warning = "Reused Issue; local attachments were not uploaded"
        issue_action = "reused"
    else:
        with tempfile.TemporaryDirectory(prefix="submit-issue-") as tmpdir:
            body_file = Path(tmpdir) / "body.md"
            body_file.write_text(upload_body, encoding="utf-8")
            cmd = ["gh", "issue", "create", "--repo", target.name_with_owner, "--title", title, "--body-file", str(body_file)]
            for lbl in labels:
                cmd.extend(("--label", lbl))
            attach_dir = Path(tmpdir) / "attachments"
            if files:
                attach_dir.mkdir()
            for idx, (lbl, path, is_vid) in enumerate(files, start=1):
                staged = attach_dir / f"attachment-{idx}{path.suffix.lower()}"
                shutil.copyfile(path, staged)
                cmd.extend(("--attach", str(staged) if is_vid else f"{staged}#{lbl}"))
            res = run_command(cmd, cwd=cwd, check=not files)
        url = res.stdout.strip().splitlines()[-1] if res.stdout.strip() else ""
        if not re.fullmatch(rf"https://github\.com/{re.escape(target.name_with_owner)}/issues/[1-9]\d*", url):
            raise SubmitIssueError(f"gh issue create did not return an Issue URL: {res.stderr.strip()}")
        if res.returncode != 0:
            warning = res.stderr.strip() or "Attachment upload failed"
        issue = read_issue(cwd, url)
        issue_action = "created"

    actual = (issue.get("body") or "").replace("\r\n", "\n").rstrip()
    # Reuse or a partial create can leave the original body without media.
    use_staged = files and actual != body.rstrip()
    try:
        complete = verify_issue(issue, title, labels, upload_body if use_staged else body,
                                logs=args.logs.strip(), lang=args.lang, refs=staged_refs if use_staged else ())
    except SubmitIssueError as exc:
        raise SubmitIssueError(f"{issue.get('url')}: {exc}") from exc
    if files and (not use_staged or not complete):
        warning = warning or "Attachment upload incomplete; verify the created Issue"

    result: dict[str, Any] = {
        "mode": "apply", "repository": target.name_with_owner, "kind": args.kind, "lang": args.lang,
        "labels": list(labels), "default_label_applied": default_applied,
        "issue_action": issue_action, "issue_number": issue.get("number"), "issue_url": issue.get("url"),
        "issue_verification": {"status": "passed", "state": issue.get("state"), "title": issue.get("title"), "labels": list(labels)},
        "needs_screenshots": bool(warning) or args.screenshots_incomplete or (needs_screenshots and not files),
    }
    if warning:
        result["attachment_warning"] = warning
    return result


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Plan or submit an Easydict GitHub Issue.")
    subs = parser.add_subparsers(dest="command", required=True)
    for cmd in ("plan", "apply"):
        sub = subs.add_parser(cmd)
        sub.add_argument("--repo", help="Must match tisfeng/Easydict")
        sub.add_argument("--repo-root", help="Working directory or local git checkout")
        sub.add_argument("--label", action="append", default=[], help="Explicit repository label")
        sub.add_argument("--no-default-label", action="store_true")
        sub.add_argument("--kind", choices=tuple(KIND_SPECS), required=True)
        sub.add_argument("--lang", choices=LANGS, default="zh")
        sub.add_argument("--title", required=True)
        for field in ALL_CONTENT_FIELDS:
            help_text = "Bug: GitHub ZIP attachment URL (plan also accepts a local ZIP)" if field == "logs" else None
            sub.add_argument(f"--{field.replace('_', '-')}", default="", help=help_text)
        sub.add_argument("--reference", action="append", default=[])
        sub.add_argument("--has-screenshots", action="store_true")
        sub.add_argument("--screenshot", action="append", nargs=2, default=[], metavar=("LABEL", "URL"))
        sub.add_argument("--screenshot-note", default="")
        sub.add_argument("--screenshots-incomplete", action="store_true")
        if cmd == "plan":
            sub.add_argument("--search-query")
        else:
            sub.add_argument("--screenshot-file", action="append", nargs=2, default=[], metavar=("LABEL", "PATH"))
    return parser


def main() -> int:
    try:
        args = build_parser().parse_args()
        base = Path(args.repo_root).resolve() if args.repo_root else Path.cwd().resolve()
        if not base.is_dir():
            raise SubmitIssueError(f"--repo-root directory does not exist: {base}")
        cwd = base
        res = plan_command(args, cwd) if args.command == "plan" else apply_command(args, cwd)
        print(json.dumps(res, ensure_ascii=False, indent=2, sort_keys=True))
        return 0
    except SubmitIssueError as err:
        print(f"submit-issue: error: {err}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

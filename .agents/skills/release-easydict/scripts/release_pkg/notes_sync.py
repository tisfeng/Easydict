"""Canonical release notes parsing/rendering, PR policy & content capture, and post-release notes sync."""

from __future__ import annotations

import argparse
import base64
from contextlib import nullcontext
import copy
from datetime import datetime, timezone
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

try:
    import markdown
    from markdown.extensions import Extension
    from markdown.inlinepatterns import InlineProcessor
except ImportError:
    markdown = None  # type: ignore[assignment]
    Extension = object  # type: ignore[assignment,misc]
    InlineProcessor = object  # type: ignore[assignment,misc]

from .appcast import (
    canonical_item_without_descriptions,
    parse_appcast,
    read_item_descriptions,
    replace_item_descriptions,
)
from .core import (
    SPARKLE_NS, VERSION_RE, ReleaseContext, ReleaseError,
    atomic_write_json, now_iso8601, read_json_object, serialize_appcast, sha256_text,
)
from .locks import ReleaseLockError, acquire_python_version_writer, read_active_publication, resolve_lock_root

EXPECTED_MARKDOWN_VERSION = "3.8.1"
NOTES_SCHEMA_VERSION = 1
VERSION_PATTERN = VERSION_RE
BARE_URL_PATTERN = r"(?<![\w\"'=])(https?://[^\s<>]+)"
TRAILING_URL_PUNCTUATION = ".,;:!?]}"
RAW_EXCLUDED_TAG_PATTERN = re.compile(r"<(?P<closing>/)?(?P<tag>a|code|pre)\b[^>]*>", re.IGNORECASE)
EN_START_MARKER = "<!-- release-notes:en:start -->"
EN_END_MARKER = "<!-- release-notes:en:end -->"
ZH_START_MARKER = "<!-- release-notes:zh:start -->"
ZH_END_MARKER = "<!-- release-notes:zh:end -->"
SHARED_START_MARKER = "<!-- release-notes:shared:start -->"
SHARED_END_MARKER = "<!-- release-notes:shared:end -->"
EXPECTED_BILINGUAL_MARKERS = (
    EN_START_MARKER,
    EN_END_MARKER,
    ZH_START_MARKER,
    ZH_END_MARKER,
)
EXPECTED_BILINGUAL_WITH_SHARED_MARKERS = (
    *EXPECTED_BILINGUAL_MARKERS,
    SHARED_START_MARKER,
    SHARED_END_MARKER,
)
ALL_VALID_MARKERS = frozenset(EXPECTED_BILINGUAL_WITH_SHARED_MARKERS)
RELEASE_NOTES_MARKER_RE = re.compile(r"<!--\s*release-notes:[^>]*-->")
HORIZONTAL_RULE_RE = re.compile(r"^(?:-{3,}|\*{3,}|_{3,})$")
SPARKLE_BILINGUAL_LOCALES = ("en", "zh-Hans", "zh-Hant")

IGNORED_BOT_LOGINS = {"app/dependabot", "app/github-actions", "dependabot[bot]", "github-actions[bot]"}
ENTRY_PATTERN = re.compile(r"^(?P<bullet>\s*[*+-]\s+)(?P<title>.+?)\s+by\s+(?P<author>@\S+)\s+in\s+(?P<reference>.+?)\s*$")
MARKDOWN_PR_REFERENCE_PATTERN = re.compile(r"^\[#(?P<label_number>\d+)\]\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<url_number>\d+))\)$")
RAW_PR_REFERENCE_PATTERN = re.compile(r"^(?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<number>\d+))$")
MARKDOWN_COMMIT_REFERENCE_PATTERN = re.compile(r"^\[`?(?P<label>[0-9a-fA-F]{7,40})`?\]\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40}))\)$")
RAW_COMMIT_REFERENCE_PATTERN = re.compile(r"^(?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40}))$")
PR_URL_PATTERN = re.compile(r"https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<number>\d+)")
COMMIT_URL_PATTERN = re.compile(r"https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40})")

SPARKLE_SHORT_VERSION = f"{{{SPARKLE_NS}}}shortVersionString"
SPARKLE_VERSION = f"{{{SPARKLE_NS}}}version"
REMOTE_NAME = "origin"
MAIN_BRANCH = "main"
DEV_BRANCH = "dev"
SYNC_BRANCHES = (MAIN_BRANCH, DEV_BRANCH)
KNOWN_STATUSES = {"preview", "prepared", "remote-git-updated", "local-git-updated", "release-updating", "completed", "failed"}
UNFINISHED_STATUSES = {"prepared", "remote-git-updated", "local-git-updated", "release-updating", "failed"}


class ReleaseNotesError(RuntimeError):
    """Raised when canonical release notes validation or verification fails."""


class ReleaseContentError(RuntimeError):
    """Raised when release content or Draft metadata cannot be safely verified."""


class NotesSyncError(RuntimeError):
    """Raised when release notes synchronization cannot safely proceed."""


# MARK: - Canonical Release Notes & Markdown Renderer


class _BareUrlPattern(InlineProcessor):
    ANCESTOR_EXCLUDES = ("a", "code", "pre")

    @staticmethod
    def is_inside_raw_excluded_tag(data: str, index: int) -> bool:
        depths = {"a": 0, "code": 0, "pre": 0}
        for token in RAW_EXCLUDED_TAG_PATTERN.finditer(data, 0, index):
            tag = token.group("tag").lower()
            depths[tag] = max(0, depths[tag] - 1) if token.group("closing") else (depths[tag] + 1)
        return any(depths.values())

    def handleMatch(self, match: re.Match[str], data: str):  # type: ignore[override]
        original = match.group(1)
        if self.is_inside_raw_excluded_tag(data, match.start(1)):
            return None, None, None
        url = original.rstrip(TRAILING_URL_PUNCTUATION)
        while url.endswith(")") and url.count(")") > url.count("("):
            url = url[:-1]
        if not url:
            return None, None, None
        el = ET.Element("a", {"href": url})
        el.text = url
        return el, match.start(1), match.start(1) + len(url)


class _BareUrlExtension(Extension):
    def extendMarkdown(self, md) -> None:  # type: ignore[override]
        md.inlinePatterns.register(_BareUrlPattern(BARE_URL_PATTERN, md), "easydict_bare_url", 120)


def normalize_body(text: str) -> str:
    norm = text.replace("\r\n", "\n").replace("\r", "\n")
    return norm[:-1] if norm.endswith("\n") else norm


def notes_sha256(text: str) -> str:
    return sha256_text(normalize_body(text))


def _ensure_markdown() -> Any:
    if markdown is None:
        raise ReleaseNotesError("Python-Markdown is required; install .agents/skills/release-easydict/scripts/requirements.txt")
    installed = getattr(markdown, "__version__", "unknown")
    if installed != EXPECTED_MARKDOWN_VERSION:
        raise ReleaseNotesError(f"Python-Markdown version mismatch: expected {EXPECTED_MARKDOWN_VERSION}, found {installed}")
    return markdown


def renderer_identity() -> str:
    _ensure_markdown()
    return f"Python-Markdown/{EXPECTED_MARKDOWN_VERSION}:extra,sane_lists,easydict_bare_url"


def read_notes(path: Path, version: str) -> str:
    if not VERSION_RE.fullmatch(version):
        raise ReleaseNotesError("version must use x.y.z format")
    if path.name != f"{version}.md":
        raise ReleaseNotesError(f"release notes filename must be {version}.md: {path}")
    try:
        raw = path.read_bytes()
    except OSError as error:
        raise ReleaseNotesError(f"cannot read release notes: {path}") from error
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ReleaseNotesError(f"release notes are not valid UTF-8: {path}") from error
    if text.startswith("\ufeff"):
        raise ReleaseNotesError("release notes must not contain a UTF-8 BOM")
    if "\r" in text:
        raise ReleaseNotesError("release notes must use LF line endings")
    if "\x00" in text:
        raise ReleaseNotesError("release notes must not contain NUL bytes")
    if not normalize_body(text).strip():
        raise ReleaseNotesError("release notes must not be empty")
    if text.startswith("---\n"):
        raise ReleaseNotesError("release notes must not contain YAML front matter")
    return text


def render_markdown(text: str) -> str:
    md_mod = _ensure_markdown()
    return md_mod.markdown(normalize_body(text), extensions=["extra", "sane_lists", _BareUrlExtension()], output_format="html5")


def parse_notes_sections(text: str, *, require_bilingual: bool = False) -> dict[str, Any]:
    """Parse canonical notes into legacy single-section or validated bilingual en/zh sections."""
    norm = normalize_body(text)
    if not RELEASE_NOTES_MARKER_RE.search(norm):
        if require_bilingual:
            raise ReleaseNotesError("release notes must include bilingual en/zh sections")
        return {"mode": "legacy", "sections": {None: norm}}

    lines = norm.split("\n")
    found_markers: list[tuple[int, str]] = []
    for idx, line in enumerate(lines):
        matches = RELEASE_NOTES_MARKER_RE.findall(line)
        if not matches:
            continue
        stripped = line.strip()
        if len(matches) != 1 or stripped not in ALL_VALID_MARKERS:
            raise ReleaseNotesError(f"invalid release-notes marker on line {idx + 1}: {stripped}")
        found_markers.append((idx, stripped))

    marker_names = [m for _, m in found_markers]
    if marker_names not in (
        list(EXPECTED_BILINGUAL_MARKERS),
        list(EXPECTED_BILINGUAL_WITH_SHARED_MARKERS),
    ):
        raise ReleaseNotesError(
            "release-notes markers must appear exactly once in order: en:start, en:end, zh:start, zh:end"
            " (with optional trailing shared:start, shared:end)"
        )

    en_start, en_end, zh_start, zh_end = (idx for idx, _ in found_markers[:4])
    outside_indices = list(range(0, en_start)) + list(range(en_end + 1, zh_start))
    shared_body = ""
    if len(found_markers) == 6:
        shared_start, shared_end = found_markers[4][0], found_markers[5][0]
        outside_indices.extend(range(zh_end + 1, shared_start))
        outside_indices.extend(range(shared_end + 1, len(lines)))
        shared_body = "\n".join(lines[shared_start + 1 : shared_end]).strip()
        if not shared_body:
            raise ReleaseNotesError("bilingual release notes shared section must not be empty")
    else:
        outside_indices.extend(range(zh_end + 1, len(lines)))

    for idx in outside_indices:
        stripped = lines[idx].strip()
        if stripped and not HORIZONTAL_RULE_RE.fullmatch(stripped):
            raise ReleaseNotesError(
                f"unexpected content outside release-notes en/zh markers on line {idx + 1}"
            )

    en_body = "\n".join(lines[en_start + 1 : en_end]).strip()
    zh_body = "\n".join(lines[zh_start + 1 : zh_end]).strip()
    if not en_body or not zh_body:
        raise ReleaseNotesError("bilingual release notes en and zh sections must not be empty")
    return {"mode": "bilingual", "en": en_body, "zh": zh_body, "shared": shared_body}


def _compose_locale_markdown(section_body: str, shared_body: str) -> str:
    return f"{section_body}\n\n{shared_body}" if shared_body else section_body


def render_appcast_descriptions(
    text: str, *, require_bilingual: bool = False
) -> list[tuple[str | None, str]]:
    """Render canonical Markdown into ordered `(xml:lang, html)` descriptions for Sparkle."""
    parsed = parse_notes_sections(text, require_bilingual=require_bilingual)
    if parsed["mode"] == "legacy":
        return [(None, render_markdown(parsed["sections"][None]))]
    shared = parsed["shared"]
    en_html = render_markdown(_compose_locale_markdown(parsed["en"], shared))
    zh_html = render_markdown(_compose_locale_markdown(parsed["zh"], shared))
    return [("en", en_html), ("zh-Hans", zh_html), ("zh-Hant", zh_html)]


def descriptions_sha256(descriptions: list[tuple[str | None, str]]) -> str:
    """Compute a deterministic digest across one legacy or multi-locale description list."""
    if len(descriptions) == 1 and descriptions[0][0] is None:
        return sha256_text(descriptions[0][1])
    payload = [{"lang": lang, "html": html} for lang, html in descriptions]
    return sha256_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))


def notes_metadata(path: Path, version: str, *, require_bilingual: bool = False) -> dict[str, Any]:
    notes = read_notes(path, version)
    descriptions = render_appcast_descriptions(notes, require_bilingual=require_bilingual)
    meta: dict[str, Any] = {
        "schema_version": NOTES_SCHEMA_VERSION,
        "version": version,
        "path": f"changelog/{version}.md",
        "markdown_sha256": notes_sha256(notes),
        "renderer": renderer_identity(),
        "html_sha256": descriptions_sha256(descriptions),
    }
    if len(descriptions) > 1 or descriptions[0][0] is not None:
        meta["mode"] = "bilingual"
        meta["localized_html_sha256"] = {
            lang: sha256_text(html) for lang, html in descriptions if lang is not None
        }
    return meta


def validate_state(path: Path, version: str, state_path: Path) -> dict[str, Any]:
    saved = read_json_object(state_path, error_type=ReleaseNotesError)
    current = notes_metadata(path, version)
    for k, v in current.items():
        if saved.get(k) != v:
            raise ReleaseNotesError(f"release notes changed after snapshot: {k} differs")
    return current


def verify_release(path: Path, version: str, payload: dict[str, Any]) -> str:
    notes = read_notes(path, version)
    if payload.get("tagName") != version:
        raise ReleaseNotesError("GitHub Release tag does not match version")
    body = payload.get("body")
    if not isinstance(body, str):
        raise ReleaseNotesError("GitHub Release body is missing")
    if normalize_body(body) != normalize_body(notes):
        raise ReleaseNotesError("GitHub Release body differs from canonical changelog Markdown")
    return notes_sha256(notes)


def notes_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Canonical release notes validator and renderer.")
    sp = p.add_subparsers(dest="command", required=True)
    for name, fn, reqs in (
        ("validate", lambda a: notes_metadata(a.file, a.version), ("--require-bilingual",)),
        ("render", lambda a: None, ("--output", "--lang")),
        ("snapshot", lambda a: None, ("--state",)),
        ("verify-state", lambda a: validate_state(a.file, a.version, a.state), ("--state",)),
        ("verify-release", lambda a: None, ("--repo", "--input-json")),
    ):
        del fn
        sub = sp.add_parser(name)
        sub.add_argument("--file", type=Path, required=True)
        sub.add_argument("--version", required=True)
        for opt in reqs:
            if opt == "--require-bilingual":
                sub.add_argument(opt, action="store_true")
            elif opt == "--lang":
                sub.add_argument(opt, choices=("en", "zh"))
            elif opt == "--state":
                sub.add_argument(opt, type=Path, required=True)
            elif opt in ("--output", "--input-json"):
                sub.add_argument(opt, type=Path)
            else:
                sub.add_argument(opt)
    a = p.parse_args(argv)
    if a.command == "verify-release" and not (a.repo or a.input_json):
        p.error("verify-release requires --repo or --input-json")
    try:
        if a.command == "validate":
            print(json.dumps(notes_metadata(a.file, a.version, require_bilingual=a.require_bilingual), sort_keys=True))
        elif a.command == "render":
            notes_text = read_notes(a.file, a.version)
            parsed = parse_notes_sections(notes_text)
            if a.lang is not None:
                if parsed["mode"] != "bilingual":
                    raise ReleaseNotesError(f"--lang {a.lang} requires bilingual release notes")
                out = render_markdown(_compose_locale_markdown(parsed[a.lang], parsed["shared"]))
            elif parsed["mode"] == "bilingual":
                out = render_markdown(_compose_locale_markdown(parsed["en"], parsed["shared"]))
            else:
                out = render_markdown(notes_text)
            if a.output is None:
                print(out)
            else:
                a.output.write_text(out, encoding="utf-8")
        elif a.command == "snapshot":
            meta = notes_metadata(a.file, a.version)
            if a.state.exists():
                validate_state(a.file, a.version, a.state)
            else:
                atomic_write_json(a.state, meta)
            print(json.dumps(meta, sort_keys=True))
        elif a.command == "verify-state":
            print(json.dumps(validate_state(a.file, a.version, a.state), sort_keys=True))
        elif a.command == "verify-release":
            if a.input_json:
                payload = read_json_object(a.input_json, error_type=ReleaseNotesError)
            else:
                res = subprocess.run(["gh", "release", "view", a.version, "--repo", a.repo, "--json", "body,tagName,url"], capture_output=True, text=True, check=False)
                if res.returncode != 0:
                    raise ReleaseNotesError(res.stderr.strip() or res.stdout.strip() or "gh release view failed")
                payload = json.loads(res.stdout)
            print(json.dumps({"markdown_sha256": verify_release(a.file, a.version, payload), "url": payload.get("url")}))
        return 0
    except (ReleaseNotesError, ReleaseError, OSError, json.JSONDecodeError, subprocess.SubprocessError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1


# MARK: - PR Policy & Release Content Capture


def author_login(pr: dict[str, Any]) -> str:
    author = pr.get("author")
    login = author.get("login") if isinstance(author, dict) else author
    return login if isinstance(login, str) else ""


def author_is_bot(pr: dict[str, Any]) -> bool:
    author = pr.get("author")
    return isinstance(author, dict) and author.get("is_bot") is True


def classify_release_pr(pr: dict[str, Any]) -> dict[str, str]:
    login = author_login(pr)
    norm = login.casefold()
    if author_is_bot(pr) or norm in IGNORED_BOT_LOGINS:
        title = str(pr.get("title") or "").casefold()
        if "star-history" in title:
            reason = "generated star-history assets by a bot"
        elif "dependabot" in norm or "deps" in title:
            reason = "automated dependency update by a bot"
        else:
            reason = "automated PR authored by a bot"
        return {"decision": "ignored", "reason": reason}
    return {"decision": "included", "reason": "human-authored release change"}


def _content_json(command: list[str]) -> dict[str, Any]:
    res = subprocess.run(command, check=False, capture_output=True, text=True)
    if res.returncode != 0:
        raise ReleaseContentError(f"command failed: {' '.join(command)}\n{res.stderr.strip() or res.stdout.strip()}")
    try:
        payload = json.loads(res.stdout)
    except json.JSONDecodeError as err:
        raise ReleaseContentError("command did not return valid JSON") from err
    if not isinstance(payload, dict):
        raise ReleaseContentError("expected a JSON object")
    return payload


def verify_git_ancestry(git_dir: Path, release_ref: str, commit_oid: str, label: str) -> str:
    ref_probe = subprocess.run(["git", "-C", str(git_dir), "rev-parse", "--verify", "--quiet", f"{release_ref}^{{commit}}"], capture_output=True, text=True, check=False)
    if ref_probe.returncode != 0:
        raise ReleaseContentError(f"release ref {release_ref!r} is unavailable in {git_dir}")
    res_probe = subprocess.run(["git", "-C", str(git_dir), "rev-parse", "--verify", "--quiet", f"{commit_oid}^{{commit}}"], capture_output=True, text=True, check=False)
    if res_probe.returncode != 0:
        raise ReleaseContentError(f"commit {commit_oid} for {label} is missing from local Git history ({git_dir}); fetch full history (unshallow) before validating release content")
    full_sha = res_probe.stdout.strip()
    if subprocess.run(["git", "-C", str(git_dir), "merge-base", "--is-ancestor", full_sha, ref_probe.stdout.strip()], capture_output=True, text=True, check=False).returncode != 0:
        raise ReleaseContentError(f"commit {full_sha} for {label} is not an ancestor of release ref {release_ref}")
    return full_sha


def _check_repo(found: str, expected: str, kind: str) -> None:
    if found.casefold() != expected.casefold():
        raise ReleaseContentError(f"{kind} belongs to {found!r}, expected target repository {expected!r}")


def _collect_section_references(section_body: str, repository: str) -> tuple[set[int], set[str]]:
    """Validate repository ownership and markdown link labels in a notes section, returning all PR/commit refs."""
    for m in re.finditer(r"\[#(?P<label>\d+)\]\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<num>\d+))\)", section_body):
        _check_repo(m.group("repo"), repository, "PR link")
        if int(m.group("label")) != int(m.group("num")):
            raise ReleaseContentError(f"PR link label does not match URL: #{m.group('label')} vs #{m.group('num')}")
    for m in re.finditer(r"\[`?(?P<label>[0-9a-fA-F]{7,40})`?\]\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40}))\)", section_body):
        _check_repo(m.group("repo"), repository, "commit link")
        if not m.group("sha").lower().startswith(m.group("label").lower()):
            raise ReleaseContentError(f"commit link label {m.group('label').lower()!r} does not match SHA {m.group('sha').lower()!r}")
    prs = {int(m.group("number")) for m in PR_URL_PATTERN.finditer(section_body) if _check_repo(m.group("repo"), repository, "PR link") is None}
    commits = {m.group("sha").lower() for m in COMMIT_URL_PATTERN.finditer(section_body) if _check_repo(m.group("repo"), repository, "commit link") is None}
    return prs, commits


def _parse_section_entries(section_body: str, repository: str) -> dict[str, Any]:
    entries: list[dict[str, Any]] = []
    direct_commits: list[dict[str, Any]] = []
    seen_prs: set[int] = set()
    seen_commits: set[str] = set()
    for idx, line in enumerate(section_body.splitlines()):
        m = ENTRY_PATTERN.match(line)
        if m is None:
            continue
        ref = m.group("reference")
        m_pr, r_pr = MARKDOWN_PR_REFERENCE_PATTERN.fullmatch(ref), RAW_PR_REFERENCE_PATTERN.fullmatch(ref)
        m_cm, r_cm = MARKDOWN_COMMIT_REFERENCE_PATTERN.fullmatch(ref), RAW_COMMIT_REFERENCE_PATTERN.fullmatch(ref)
        if m_pr or r_pr:
            gm = m_pr or r_pr
            assert gm is not None
            _check_repo(gm.group("repo"), repository, "PR link")
            num = int(gm.group("url_number" if m_pr else "number"))
            if m_pr and int(m_pr.group("label_number")) != num:
                raise ReleaseContentError(f"PR link label does not match URL: #{m_pr.group('label_number')} vs #{num}")
            if num in seen_prs:
                raise ReleaseContentError(f"duplicate PR entry in release notes: #{num}")
            seen_prs.add(num)
            entries.append({"pr_number": num, "source_title": m.group("title"), "author": m.group("author"), "pr_url": gm.group("url"), "line_index": idx, "bullet": m.group("bullet")})
        elif m_cm or r_cm:
            gm = m_cm or r_cm
            assert gm is not None
            _check_repo(gm.group("repo"), repository, "commit link")
            sha = gm.group("sha").lower()
            if m_cm and not sha.startswith(m_cm.group("label").lower()):
                raise ReleaseContentError(f"commit link label {m_cm.group('label').lower()!r} does not match SHA {sha!r}")
            if sha in seen_commits:
                raise ReleaseContentError(f"duplicate commit entry in release notes: {sha}")
            seen_commits.add(sha)
            direct_commits.append({"commit_sha": sha, "source_title": m.group("title"), "author": m.group("author"), "commit_url": gm.group("url"), "line_index": idx, "bullet": m.group("bullet")})
        elif "github.com/" in ref and ("/pull/" in ref or "/commit/" in ref):
            raise ReleaseContentError(f"malformed or unsupported GitHub reference in release entry: {ref}")
    extra_prs, extra_commits = _collect_section_references(section_body, repository)
    if not entries and not direct_commits:
        raise ReleaseContentError("release body contains no valid PR or direct commit entries")
    return {
        "entries": entries,
        "direct_commits": direct_commits,
        "all_pr_numbers": sorted(seen_prs | extra_prs),
        "all_commit_shas": sorted(seen_commits | extra_commits),
    }


def parse_release_notes_entries(body: str, repository: str) -> dict[str, Any]:
    try:
        parsed_sections = parse_notes_sections(body)
    except ReleaseNotesError as error:
        raise ReleaseContentError(str(error)) from error

    if parsed_sections["mode"] == "legacy":
        return _parse_section_entries(parsed_sections["sections"][None], repository)

    en_parsed = _parse_section_entries(parsed_sections["en"], repository)
    zh_prs, zh_commits = _collect_section_references(parsed_sections["zh"], repository)
    en_prs = set(en_parsed["all_pr_numbers"])
    en_commits = set(en_parsed["all_commit_shas"])
    if en_prs != zh_prs:
        missing_in_zh = sorted(en_prs - zh_prs)
        extra_in_zh = sorted(zh_prs - en_prs)
        raise ReleaseContentError(
            f"bilingual PR references do not match between en and zh sections (missing_in_zh={missing_in_zh}, extra_in_zh={extra_in_zh})"
        )
    if en_commits != zh_commits:
        missing_in_zh = sorted(en_commits - zh_commits)
        extra_in_zh = sorted(zh_commits - en_commits)
        raise ReleaseContentError(
            f"bilingual commit references do not match between en and zh sections (missing_in_zh={missing_in_zh}, extra_in_zh={extra_in_zh})"
        )
    shared_prs: set[int] = set()
    shared_commits: set[str] = set()
    if parsed_sections["shared"]:
        shared_prs, shared_commits = _collect_section_references(parsed_sections["shared"], repository)
    return {
        "entries": en_parsed["entries"],
        "direct_commits": en_parsed["direct_commits"],
        "all_pr_numbers": sorted(en_prs | zh_prs | shared_prs),
        "all_commit_shas": sorted(en_commits | zh_commits | shared_commits),
    }


def parse_change_entries(body: str, repository: str = "tisfeng/Easydict") -> list[dict[str, Any]]:
    return parse_release_notes_entries(body, repository)["entries"]


def capture_payload(
    repository: str, version: str, release: dict[str, Any], *,
    version_commit: str | None = None, git_dir: Path | None = None, release_ref: str | None = None,
) -> dict[str, Any]:
    if release.get("tagName") != version:
        raise ReleaseContentError("release tag does not match the requested version")
    body = release.get("body")
    if not isinstance(body, str):
        raise ReleaseContentError("release body is missing")
    parsed = parse_release_notes_entries(body, repository)
    if git_dir is not None and release_ref is not None:
        resolved = {s: verify_git_ancestry(git_dir, release_ref, s, f"commit {s}") for s in parsed["all_commit_shas"]}
        for cm in parsed["direct_commits"]:
            cm["resolved_sha"] = resolved[cm["commit_sha"]]
    db_id = release.get("databaseId")
    payload: dict[str, Any] = {
        "schema_version": 2, "repository": repository, "version": version,
        "body_sha256": sha256_text(normalize_body(body)), "version_commit": version_commit,
        "release": {"database_id": db_id if isinstance(db_id, int) and not isinstance(db_id, bool) else None, "name": release.get("name"), "tag_name": release.get("tagName"), "url": release.get("url"), "is_draft": release.get("isDraft"), "is_prerelease": release.get("isPrerelease")},
        "source_body": body, "entries": parsed["entries"], "direct_commits": parsed["direct_commits"],
    }
    payload["source_sha256"] = hashlib.sha256(json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
    return payload


def capture_command(args: argparse.Namespace) -> None:
    rel = _content_json(["gh", "release", "view", args.version, "--repo", args.repo, "--json", "databaseId,body,name,isDraft,isPrerelease,tagName,url"])
    payload = capture_payload(args.repo, args.version, rel, version_commit=getattr(args, "version_commit", None), git_dir=getattr(args, "git_dir", None), release_ref=getattr(args, "release_ref", None))
    atomic_write_json(args.output, payload)
    print(json.dumps({"output": str(args.output), "entries": len(payload["entries"]), "direct_commits": len(payload["direct_commits"])}))


def validate_release_title(version: str, title: str) -> None:
    if title != version:
        raise ReleaseContentError(f"release title must equal version '{version}'")


def validate_draft(release: dict[str, Any], version: str, notes: str) -> None:
    if release.get("tagName") != version or release.get("isDraft") is not True:
        raise ReleaseContentError("release must be the expected Draft")
    body = release.get("body")
    if not isinstance(body, str) or normalize_body(body) != normalize_body(notes):
        raise ReleaseContentError("Draft body differs from canonical changelog; update the Markdown and rebuild the Draft instead of editing GitHub directly")


def fetch_draft(repo: str, version: str) -> dict[str, Any]:
    return _content_json(["gh", "release", "view", version, "--repo", repo, "--json", "body,name,isDraft,tagName,url"])


def fetch_pr_policy(repo: str, number: int) -> dict[str, Any]:
    pr = _content_json(["gh", "pr", "view", str(number), "--repo", repo, "--json", "number,title,author,state,mergedAt,mergeCommit,url"])
    if "mergedAt" in pr and (not isinstance(pr.get("mergedAt"), str) or not pr["mergedAt"]):
        raise ReleaseContentError(f"release PR #{number} is not merged")
    pr_url = pr.get("url")
    if isinstance(pr_url, str) and f"github.com/{repo.lower()}/pull/{number}" not in pr_url.lower():
        raise ReleaseContentError(f"PR #{number} URL ({pr_url}) does not belong to {repo}")
    cls = dict(classify_release_pr(pr))
    mc = (pr.get("mergeCommit") or {}).get("oid") if isinstance(pr.get("mergeCommit"), dict) else None
    if isinstance(mc, str) and mc:
        cls["merge_commit"] = mc
    return cls


def validate_pr_policy(
    notes_path: Path, version: str, repo: str, *, git_dir: Path | None = None, release_ref: str | None = None, require_bilingual: bool = False
) -> dict[str, Any]:
    notes = read_notes(notes_path, version)
    parse_notes_sections(notes, require_bilingual=require_bilingual)
    parsed = parse_release_notes_entries(notes, repo)
    ignored: list[str] = []
    for num in parsed["all_pr_numbers"]:
        dec = fetch_pr_policy(repo, num)
        if dec["decision"] == "ignored":
            ignored.append(f"#{num} ({dec['reason']})")
        elif git_dir is not None and release_ref is not None and dec.get("merge_commit"):
            verify_git_ancestry(git_dir, release_ref, str(dec["merge_commit"]), f"PR #{num}")
    if git_dir is not None and release_ref is not None:
        for sha in parsed["all_commit_shas"]:
            verify_git_ancestry(git_dir, release_ref, sha, f"commit {sha}")
    if ignored:
        raise ReleaseContentError("release notes include bot PRs that belong in the ignored list: " + ", ".join(ignored))
    return {"version": version, "entries": len(parsed["entries"]), "direct_commits": len(parsed["direct_commits"]), "validated_prs": len(parsed["all_pr_numbers"]), "ignored_prs": 0}


def validate_pr_policy_command(args: argparse.Namespace) -> None:
    summary = validate_pr_policy(args.notes, args.version, args.repo, git_dir=getattr(args, "git_dir", None), release_ref=getattr(args, "release_ref", None))
    print(json.dumps(summary))


def apply_command(args: argparse.Namespace) -> None:
    validate_release_title(args.version, args.title)
    notes = read_notes(args.notes, args.version)
    ctx_mgr = acquire_python_version_writer(Path.cwd(), args.version, "content-apply") if args.execute else nullcontext()
    with ctx_mgr:
        release = fetch_draft(args.repo, args.version)
        validate_draft(release, args.version, notes)
        plan = {"version": args.version, "release_title": args.title, "notes": str(args.notes), "execute": args.execute, "url": release.get("url")}
        if not args.execute:
            print(json.dumps(plan, ensure_ascii=False, indent=2))
            return
        subprocess.run(["gh", "release", "edit", args.version, "--repo", args.repo, "--title", args.title], check=True)
        updated = fetch_draft(args.repo, args.version)
        validate_draft(updated, args.version, notes)
        if updated.get("name") != args.title:
            raise ReleaseContentError("updated Draft title failed remote verification")
        print(json.dumps(plan, ensure_ascii=False, indent=2))


def content_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Capture and validate GitHub Release content.")
    sp = p.add_subparsers(dest="command", required=True)
    for name, handler, opts in (
        ("capture", capture_command, (("--output", Path, True), ("--version-commit", str, False), ("--git-dir", Path, False), ("--release-ref", str, False))),
        ("apply", apply_command, (("--notes", Path, True), ("--title", str, True), ("--execute", None, False))),
        ("validate-pr-policy", validate_pr_policy_command, (("--notes", Path, True), ("--git-dir", Path, False), ("--release-ref", str, False))),
    ):
        sub = sp.add_parser(name)
        sub.add_argument("--repo", required=True)
        sub.add_argument("--version", required=True)
        for flag, typ, req in opts:
            sub.add_argument(flag, **({"action": "store_true"} if typ is None else {"type": typ, "required": req}))
        sub.set_defaults(handler=handler)
    a = p.parse_args(argv)
    try:
        a.handler(a)
        return 0
    except (ReleaseContentError, ReleaseNotesError, ReleaseLockError, OSError, subprocess.SubprocessError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1


# MARK: - Post-Release Canonical Notes Synchronization


def now_utc() -> str:
    return datetime.now(timezone.utc).isoformat()


_ACTIVE_PASS_FDS: tuple[int, ...] = ()
_ACTIVE_CHILD_ENV: dict[str, str] = {}


def run_command(command: list[str], input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    extra: dict[str, Any] = {}
    if _ACTIVE_PASS_FDS:
        extra["pass_fds"] = _ACTIVE_PASS_FDS
    if _ACTIVE_CHILD_ENV:
        extra["env"] = {**os.environ, **_ACTIVE_CHILD_ENV}
    res = subprocess.run(command, input=input_text, check=False, capture_output=True, text=True, **extra)
    if res.returncode != 0:
        raise NotesSyncError(f"command failed ({res.returncode}): {' '.join(command)}\n{res.stderr.strip() or res.stdout.strip()}")
    return res


def run_json(command: list[str], input_text: str | None = None) -> dict[str, Any]:
    res = run_command(command, input_text)
    try:
        data = json.loads(res.stdout)
    except json.JSONDecodeError as err:
        raise NotesSyncError(f"command returned invalid JSON: {' '.join(command)}") from err
    if not isinstance(data, dict):
        raise NotesSyncError(f"command returned unexpected payload: {' '.join(command)}")
    return data


def git_blob_sha1(content: bytes) -> str:
    return hashlib.sha1(f"blob {len(content)}\x00".encode("ascii") + content).hexdigest()


def fetch_release_by_id(repo: str, release_id: int) -> dict[str, Any]:
    return run_json(["gh", "api", "-H", "Accept: application/vnd.github+json", f"repos/{repo}/releases/{release_id}"])


def fetch_release(repo: str, version: str) -> tuple[dict[str, Any], str]:
    rel = run_json(["gh", "api", "-H", "Accept: application/vnd.github+json", f"repos/{repo}/releases/tags/{version}"])
    if rel.get("tag_name") != version or rel.get("draft") is not False:
        raise NotesSyncError("release must already be published to sync post-release notes")
    if not isinstance(rel.get("prerelease"), bool):
        raise NotesSyncError("GitHub Release prerelease status is missing")
    return rel, ("beta" if rel["prerelease"] else "stable")


def fetch_branch_snapshot(repo: str, branch: str) -> dict[str, Any]:
    ref_payload = run_json(["gh", "api", "-H", "Accept: application/vnd.github+json", f"repos/{repo}/git/ref/heads/{branch}"])
    head = (ref_payload.get("object") or {}).get("sha") or ""
    if not re.fullmatch(r"[0-9a-f]{40}", head):
        raise NotesSyncError(f"unexpected head commit for remote {branch}: {head!r}")
    content_payload = run_json(["gh", "api", "-H", "Accept: application/vnd.github+json", f"repos/{repo}/contents/appcast.xml?ref={head}"])
    if content_payload.get("encoding") != "base64" or not isinstance(content_payload.get("content"), str):
        raise NotesSyncError(f"unexpected remote appcast payload on {branch}")
    raw = base64.b64decode(content_payload["content"])
    if content_payload.get("sha") != git_blob_sha1(raw):
        raise NotesSyncError(f"appcast blob digest mismatch on {branch}")
    return {"branch": branch, "head": head, "appcast_sha": content_payload["sha"], "appcast_content": raw, "appcast_content_sha256": hashlib.sha256(raw).hexdigest()}


def target_item(tree: ET.ElementTree, version: str) -> ET.Element:
    matches = [i for i in tree.getroot().findall("./channel/item") if i.findtext(SPARKLE_SHORT_VERSION) == version]
    if len(matches) != 1:
        raise NotesSyncError(f"expected 1 appcast item for {version}, found {len(matches)}")
    return matches[0]


def canonical_item_without_description(item: ET.Element) -> bytes:
    return canonical_item_without_descriptions(item)


def _normalize_descriptions(
    descriptions: str | list[tuple[str | None, str]],
) -> list[tuple[str | None, str]]:
    if isinstance(descriptions, str):
        return [(None, descriptions)]
    return list(descriptions)


def _parse_appcast_bytes(raw: bytes) -> ET.ElementTree:
    try:
        return ET.ElementTree(ET.fromstring(raw.decode("utf-8")))
    except (UnicodeDecodeError, ET.ParseError) as err:
        raise NotesSyncError(f"invalid appcast XML payload: {err}") from err


def build_appcast_candidate(
    original: bytes, version: str, descriptions: str | list[tuple[str | None, str]]
) -> tuple[bytes, str]:
    target_descs = _normalize_descriptions(descriptions)
    orig_tree, cand_tree = _parse_appcast_bytes(original), _parse_appcast_bytes(original)
    build = target_item(orig_tree, version).findtext(SPARKLE_VERSION)
    if not build:
        raise NotesSyncError(f"appcast {version} item has no Sparkle build number")
    cand_target = target_item(cand_tree, version)
    try:
        replace_item_descriptions(cand_target, target_descs)
    except ValueError as err:
        raise NotesSyncError(str(err)) from err
    orig_items, cand_items = orig_tree.getroot().findall("./channel/item"), cand_tree.getroot().findall("./channel/item")
    if len(orig_items) != len(cand_items) or any(canonical_item_without_descriptions(o) != canonical_item_without_descriptions(c) for o, c in zip(orig_items, cand_items)):
        raise NotesSyncError("candidate changed appcast fields outside description")
    return serialize_appcast(cand_tree), build


def _git_cmd(root: Path, args: list[str]) -> subprocess.CompletedProcess[str]:
    return run_command(["git", "-C", str(root), *args])


def _git_probe(root: Path, args: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", str(root), *args], check=False, capture_output=True, text=True)


def _git_out(root: Path, args: list[str]) -> str:
    return _git_cmd(root, args).stdout.strip()


def validate_notes_checkout(notes_file: Path, require_clean: bool) -> Path:
    root = Path(run_command(["git", "rev-parse", "--show-toplevel"]).stdout.strip()).resolve()
    try:
        rel = notes_file.resolve().relative_to(root)
    except ValueError as err:
        raise NotesSyncError("release notes must be inside the current Git worktree") from err
    run_command(["git", "ls-files", "--error-unmatch", "--", str(rel)])
    if require_clean and run_command(["git", "status", "--porcelain", "--untracked-files=all"]).stdout.strip():
        raise NotesSyncError("sync-notes --execute requires a clean Git worktree")
    return root


def create_preview_file_exclusive(path: Path, payload: dict[str, Any]) -> bool:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent, text=True)
    tmp_p = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="UTF-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        try:
            os.link(tmp_p, path)
            return True
        except FileExistsError:
            return False
    finally:
        tmp_p.unlink(missing_ok=True)


def release_body_matches(current: str, notes: str) -> bool:
    return normalize_body(current) == normalize_body(notes)


def build_preview(
    repo: str,
    version: str,
    release: dict[str, Any],
    snapshots: dict[str, dict[str, Any]],
    local_branches: dict[str, str],
    notes: str,
    descriptions: str | list[tuple[str | None, str]],
) -> dict[str, Any]:
    target_descs = _normalize_descriptions(descriptions)
    rel_body, cur_body = normalize_body(notes), release.get("body") or ""
    targets: dict[str, Any] = {}
    for br, snap in snapshots.items():
        cand, build = build_appcast_candidate(snap["appcast_content"], version, target_descs)
        cur_descs = read_item_descriptions(target_item(_parse_appcast_bytes(snap["appcast_content"]), version))
        targets[br] = {
            "branch": br,
            "head": snap["head"],
            "appcast_sha": snap["appcast_sha"],
            "appcast_build": build,
            "appcast_update_required": cur_descs != target_descs,
            "appcast_languages_before": [lang or "default" for lang, _ in cur_descs],
            "appcast_languages_after": [lang or "default" for lang, _ in target_descs],
            "appcast_before_sha256": snap["appcast_content_sha256"],
            "appcast_candidate_sha256": hashlib.sha256(cand).hexdigest(),
        }
    return {
        "repo": repo, "version": version, "release_id": release["id"], "release_url": release.get("html_url"),
        "release_draft": release.get("draft"), "release_prerelease": release.get("prerelease"),
        "release_body_sha256": sha256_text(normalize_body(cur_body)), "release_notes_sha256": notes_sha256(notes),
        "release_update_required": not release_body_matches(cur_body, notes),
        "release_diff": list(difflib.unified_diff(cur_body.splitlines(), rel_body.splitlines(), fromfile="github-release", tofile=f"changelog/{version}.md", lineterm="")),
        "targets": targets,
        "local": {"branches": local_branches, "dev_update_required": local_branches[DEV_BRANCH] != snapshots[DEV_BRANCH]["head"], "main_update_required": local_branches[MAIN_BRANCH] != snapshots[MAIN_BRANCH]["head"]},
        "state": "preview",
    }


def update_release_body(repo: str, release: dict[str, Any], expected_before_sha: str, after_body: str) -> str:
    rid = release["id"]
    after_norm = normalize_body(after_body)
    after_sha = sha256_text(after_norm)
    live = fetch_release_by_id(repo, rid)
    if live.get("tag_name") != release.get("tag_name") or live.get("draft") is not False or live.get("prerelease") != release.get("prerelease"):
        raise NotesSyncError("GitHub Release state or channel changed before PATCH")
    live_sha = sha256_text(normalize_body(live.get("body") or ""))
    if live_sha == after_sha:
        return "already_applied"
    if live_sha != expected_before_sha:
        raise NotesSyncError("GitHub Release body drifted before PATCH; rerun sync-notes to review")
    try:
        run_command(["gh", "api", "--method", "PATCH", "-H", "Accept: application/vnd.github+json", "--input", "-", f"repos/{repo}/releases/{rid}"], json.dumps({"body": after_norm}, ensure_ascii=False))
    except NotesSyncError as err:
        raise NotesSyncError(f"GitHub Release PATCH returned an ambiguous/failed response; rerun sync-notes to reconcile: {err}") from err
    verified = fetch_release_by_id(repo, rid)
    if verified.get("tag_name") != release.get("tag_name") or verified.get("draft") is not False or verified.get("prerelease") != release.get("prerelease"):
        raise NotesSyncError("GitHub Release state drifted during PATCH")
    if sha256_text(normalize_body(verified.get("body") or "")) != after_sha:
        raise NotesSyncError("GitHub Release body did not match expected notes after PATCH")
    return "updated"


def validate_origin_repository(root: Path, repo: str) -> None:
    def check_url(url: str, label: str) -> None:
        if "://" not in url and url.startswith("git@"):
            auth, sep, rpath = url.partition(":")
            host = auth.rsplit("@", 1)[-1]
            rpath = rpath if sep else ""
        else:
            p = urlsplit(url)
            if p.scheme.lower() not in ("https", "ssh") or (p.scheme.lower() == "ssh" and p.username and p.username != "git"):
                raise NotesSyncError(f"{label} ({url}) uses unsupported GitHub transport")
            host, rpath = p.hostname or "", p.path
        if host.lower() != "github.com":
            raise NotesSyncError(f"{label} is not a GitHub repository; cannot sync {repo} safely")
        if rpath.strip("/").removesuffix(".git").lower() != repo.lower():
            raise NotesSyncError(f"{label} does not match requested repository {repo}")

    for lbl, extra in ((f"{REMOTE_NAME} fetch remote", []), (f"{REMOTE_NAME} push remote", ["--push"])):
        urls = [ln.strip() for ln in _git_out(root, ["remote", "get-url", "--all", *extra, REMOTE_NAME]).splitlines() if ln.strip()]
        if not urls:
            raise NotesSyncError(f"{lbl} is missing")
        for u in urls:
            check_url(u, lbl)


def fetch_git_branches(root: Path) -> None:
    _git_cmd(root, ["fetch", "--quiet", REMOTE_NAME, "+refs/heads/main:refs/remotes/origin/main", "+refs/heads/dev:refs/remotes/origin/dev"])


def verify_fetched_heads(root: Path, snapshots: dict[str, dict[str, Any]]) -> None:
    for br, snap in snapshots.items():
        if _git_out(root, ["rev-parse", f"refs/remotes/{REMOTE_NAME}/{br}"]) != snap["head"]:
            raise NotesSyncError(f"remote {br} changed while preparing sync; rerun sync-notes")


def _branch_worktree(root: Path, branch: str) -> Path | None:
    for blk in _git_out(root, ["worktree", "list", "--porcelain"]).split("\n\n"):
        lines = blk.splitlines()
        if f"branch refs/heads/{branch}" in lines:
            for ln in lines:
                if ln.startswith("worktree "):
                    return Path(ln.removeprefix("worktree "))
    return None


def _ensure_clean(path: Path, label: str) -> None:
    if run_command(["git", "-C", str(path), "status", "--porcelain", "--untracked-files=all"]).stdout.strip():
        raise NotesSyncError(f"local {label} worktree must be clean: {path}")
    if not ReleaseContext(source_root=path).git_no_in_progress_ops(path):
        raise NotesSyncError(f"local {label} worktree has in-progress Git operation: {path}")


def push_branches(root: Path, old_heads: dict[str, str], new_heads: dict[str, str]) -> None:
    changed = [b for b in SYNC_BRANCHES if old_heads[b] != new_heads[b]]
    if not changed:
        return
    args = ["-c", "push.followTags=false", "push", "--atomic", *[f"--force-with-lease=refs/heads/{b}:{old_heads[b]}" for b in changed], REMOTE_NAME, *[f"{new_heads[b]}:refs/heads/{b}" for b in changed]]
    _git_cmd(root, args)


def update_local_branch(root: Path, branch: str, old_head: str, new_head: str) -> str:
    cur = _git_out(root, ["rev-parse", f"refs/heads/{branch}"])
    if cur == new_head:
        return "already_at_target"
    if cur != old_head:
        raise NotesSyncError(f"local {branch} moved after remote sync")
    if _git_probe(root, ["merge-base", "--is-ancestor", old_head, new_head]).returncode != 0:
        raise NotesSyncError(f"local {branch} cannot fast-forward to synchronized commit")
    wt = _branch_worktree(root, branch)
    if wt is not None:
        if _git_out(wt, ["rev-parse", "HEAD"]) != old_head:
            raise NotesSyncError(f"local {branch} worktree changed before fast-forward")
        _ensure_clean(wt, branch)
        _git_cmd(wt, ["merge", "--ff-only", new_head])
        return "worktree_fast_forward"
    _git_cmd(root, ["update-ref", f"refs/heads/{branch}", new_head, old_head])
    return "update_ref"


def _cleanup_worktrees(root: Path, wts: list[Path], *, warn: bool = False) -> None:
    for wt in wts:
        try:
            _git_cmd(root, ["-c", "status.showUntrackedFiles=all", "worktree", "remove", "--force", str(wt)])
        except NotesSyncError as err:
            if not warn:
                raise
            print(f"warning: failed to remove temporary worktree {wt}: {err}", file=sys.stderr)


def prepare_git_sync(
    root: Path,
    version: str,
    snapshots: dict[str, dict[str, Any]],
    local_branches: dict[str, str],
    descriptions: str | list[tuple[str | None, str]],
) -> dict[str, Any]:
    target_descs = _normalize_descriptions(descriptions)
    fetch_git_branches(root)
    verify_fetched_heads(root, snapshots)
    for br in SYNC_BRANCHES:
        unpushed = _git_out(root, ["rev-list", "--oneline", f"{snapshots[br]['head']}..{local_branches[br]}"])
        if unpushed:
            raise NotesSyncError(f"local {br} has unpushed commits ahead of {REMOTE_NAME}/{br}; push or isolate them before sync-notes --execute:\n{unpushed}")
        wt = _branch_worktree(root, br)
        if wt is not None:
            if _git_out(wt, ["rev-parse", "HEAD"]) != local_branches[br]:
                raise NotesSyncError(f"local {br} changed while preparing sync")
            _ensure_clean(wt, br)

    temp_wts: list[Path] = []
    parent = root / ".tmp/release" / version / "state"
    parent.mkdir(parents=True, exist_ok=True)
    try:
        def make_wt(base: str) -> Path:
            p = Path(tempfile.mkdtemp(prefix="notes-sync-", dir=parent))
            p.rmdir()
            _git_cmd(root, ["worktree", "add", "--detach", str(p), base])
            temp_wts.append(p)
            return p

        def commit_appcast(wt: Path, base: str, cand: bytes, br: str) -> str:
            ap = wt / "appcast.xml"
            if not ap.is_file():
                raise NotesSyncError(f"{br} branch does not contain appcast.xml")
            if ap.read_bytes() == cand:
                return base
            ap.write_bytes(cand)
            _git_cmd(wt, ["add", "--", "appcast.xml"])
            _git_cmd(wt, ["commit", "-m", f"chore(release): sync {version} release notes"])
            return _git_out(wt, ["rev-parse", "HEAD"])

        main_wt = make_wt(f"refs/remotes/{REMOTE_NAME}/{MAIN_BRANCH}")
        if (main_wt / "appcast.xml").read_bytes() != snapshots[MAIN_BRANCH]["appcast_content"]:
            raise NotesSyncError("Git main appcast differs from GitHub Contents; rerun sync-notes")
        main_cand, _ = build_appcast_candidate(snapshots[MAIN_BRANCH]["appcast_content"], version, target_descs)
        main_commit = commit_appcast(main_wt, snapshots[MAIN_BRANCH]["head"], main_cand, MAIN_BRANCH)
        dev_wt = make_wt(f"refs/remotes/{REMOTE_NAME}/{DEV_BRANCH}")
        if (dev_wt / "appcast.xml").read_bytes() != snapshots[DEV_BRANCH]["appcast_content"]:
            raise NotesSyncError("Git dev appcast differs from GitHub Contents; rerun sync-notes")
        main_in_dev = _git_probe(root, ["merge-base", "--is-ancestor", snapshots[MAIN_BRANCH]["head"], snapshots[DEV_BRANCH]["head"]]).returncode == 0
        if main_in_dev and main_commit != snapshots[MAIN_BRANCH]["head"]:
            cur = _git_out(dev_wt, ["rev-parse", "HEAD"])
            if _git_probe(dev_wt, ["merge-base", "--is-ancestor", main_commit, cur]).returncode != 0:
                if _git_probe(dev_wt, ["merge-base", "--is-ancestor", cur, main_commit]).returncode == 0:
                    _git_cmd(dev_wt, ["merge", "--ff-only", main_commit])
                else:
                    try:
                        _git_cmd(dev_wt, ["merge", "--no-edit", "--no-ff", main_commit])
                    except NotesSyncError as err:
                        raise NotesSyncError(f"merge conflict while integrating {MAIN_BRANCH} appcast: {err}") from err
            dev_cand, _ = build_appcast_candidate((dev_wt / "appcast.xml").read_bytes(), version, target_descs)
            if dev_cand != main_cand:
                raise NotesSyncError("integrated dev appcast differs from main candidate; reconcile the feeds before syncing")
            dev_commit = commit_appcast(dev_wt, _git_out(dev_wt, ["rev-parse", "HEAD"]), dev_cand, DEV_BRANCH)
        else:
            dev_cand, _ = build_appcast_candidate(snapshots[DEV_BRANCH]["appcast_content"], version, target_descs)
            dev_commit = commit_appcast(dev_wt, snapshots[DEV_BRANCH]["head"], dev_cand, DEV_BRANCH)
        return {"temporary_worktrees": temp_wts, "new_heads": {MAIN_BRANCH: main_commit, DEV_BRANCH: dev_commit}, "remote_main_updated": main_commit != snapshots[MAIN_BRANCH]["head"], "remote_dev_updated": dev_commit != snapshots[DEV_BRANCH]["head"], "local_main_updated": main_commit != local_branches[MAIN_BRANCH], "local_dev_updated": dev_commit != local_branches[DEV_BRANCH], "seed_source": "remote"}
    except Exception:
        _cleanup_worktrees(root, temp_wts)
        raise


def classify_resume_journal(
    existing: dict[str, Any] | None, *, repo: str, version: str, notes_digest: str, html_digest: str,
    release: dict[str, Any], snapshots: dict[str, dict[str, Any]],
) -> dict[str, str] | None:
    if not existing or existing.get("status") not in UNFINISHED_STATUSES:
        return None
    if (existing.get("repo"), existing.get("version"), existing.get("notes_sha256"), existing.get("html_sha256"), existing.get("release_id")) != (repo, version, notes_digest, html_digest, release["id"]):
        raise NotesSyncError("existing unfinished sync journal belongs to different notes, repo, or Release; inspect or resolve it before starting a new sync")
    remote_heads = existing.get("remote_heads") or existing.get("prepared_heads")
    if not isinstance(remote_heads, dict):
        if existing.get("failed_stage") == "git-preparation":
            return None
        raise NotesSyncError("existing unfinished sync journal is missing remote head checkpoints")
    old_heads = existing.get("old_heads") or {}
    out: dict[str, str] = {}
    for br in SYNC_BRANCHES:
        live = snapshots[br]["head"]
        if live == remote_heads.get(br):
            out[br] = "applied"
        elif live == old_heads.get(br):
            out[br] = "before"
        else:
            raise NotesSyncError(f"remote {br} drifted since previous sync attempt ({live})")
    cur_sha = sha256_text(normalize_body(release.get("body") or ""))
    if cur_sha == existing.get("after_body_sha256"):
        out["github_release"] = "applied"
    elif cur_sha == existing.get("before_body_sha256"):
        out["github_release"] = "before"
    else:
        raise NotesSyncError("GitHub Release body drifted since previous sync attempt")
    return out


def sync_notes(args: argparse.Namespace) -> None:
    if not VERSION_PATTERN.fullmatch(args.version):
        raise NotesSyncError("version must use x.y.z format")
    notes_file = args.notes_file.resolve()
    root = validate_notes_checkout(notes_file, args.execute)
    state_path = args.state.resolve() if args.state is not None else root / ".tmp/release" / args.version / "state/notes-sync.json"

    lock_ctx = acquire_python_version_writer(root, args.version, "sync-notes", global_publish=True) if args.execute else nullcontext()
    try:
        with lock_ctx as lock_info:
            global _ACTIVE_PASS_FDS, _ACTIVE_CHILD_ENV
            prev_fds, prev_cenv = _ACTIVE_PASS_FDS, _ACTIVE_CHILD_ENV
            if isinstance(lock_info, dict):
                _ACTIVE_PASS_FDS = tuple(int(fd) for fd in (lock_info.get("pass_fds") or ()) if int(fd) > 2)
                _ACTIVE_CHILD_ENV = dict(lock_info.get("child_env") or {})
            try:
                if args.execute:
                    active = read_active_publication(resolve_lock_root(root))
                    if active is not None:
                        raise NotesSyncError(f"active release publication is unresolved for {active.get('version')} ({active.get('status')})")
                notes = read_notes(notes_file, args.version)
                descriptions = render_appcast_descriptions(notes)
                notes_digest, html_digest = notes_sha256(notes), descriptions_sha256(descriptions)
                release, _ = fetch_release(args.repo, args.version)
                snapshots = {br: fetch_branch_snapshot(args.repo, br) for br in SYNC_BRANCHES}
                local_branches = {br: _git_out(root, ["rev-parse", f"refs/heads/{br}"]) for br in SYNC_BRANCHES}
                preview = build_preview(args.repo, args.version, release, snapshots, local_branches, notes, descriptions)

                existing: dict[str, Any] | None = None
                if state_path.exists():
                    existing = read_json_object(state_path, error_type=NotesSyncError)
                    if existing.get("status") not in KNOWN_STATUSES:
                        raise NotesSyncError(f"existing sync journal has unknown status {existing.get('status')!r}: {state_path}")

                if not args.execute:
                    if existing and existing.get("status") in (UNFINISHED_STATUSES | {"completed"}):
                        out = dict(preview)
                        out["existing_state"] = {"status": existing.get("status"), "failed_stage": existing.get("failed_stage"), "updated_at": existing.get("updated_at")}
                        if existing.get("status") in UNFINISHED_STATUSES:
                            out["existing_unfinished_state"] = out["existing_state"]
                            print("warning: preserving existing unfinished sync journal on disk", file=sys.stderr)
                        else:
                            print("warning: preserving existing completed sync journal on disk", file=sys.stderr)
                        print(json.dumps(out, ensure_ascii=False, indent=2, sort_keys=True))
                        return
                    preview_state = {"schema_version": 3, "updated_at": now_utc(), "repo": args.repo, "version": args.version, "release_id": release["id"], "notes_file": str(notes_file.relative_to(root)), "notes_sha256": notes_digest, "html_sha256": html_digest, "status": "preview", "preview": preview}
                    if existing is None and not create_preview_file_exclusive(state_path, preview_state):
                        print("warning: preview skipped writing journal because a concurrent run created it", file=sys.stderr)
                    print(json.dumps(preview, ensure_ascii=False, indent=2, sort_keys=True))
                    return

                body = normalize_body(notes)
                exp_before_sha = sha256_text(normalize_body(release.get("body") or ""))
                after_sha = sha256_text(body)
                cls = classify_resume_journal(existing, repo=args.repo, version=args.version, notes_digest=notes_digest, html_digest=html_digest, release=release, snapshots=snapshots)
                if cls and cls.get("github_release") == "before" and existing:
                    exp_before_sha = existing.get("before_body_sha256", exp_before_sha)
                old_heads = {br: snapshots[br]["head"] for br in SYNC_BRANCHES}
                state: dict[str, Any] = {
                    "schema_version": 3, "updated_at": now_utc(), "repo": args.repo, "version": args.version, "release_id": release["id"],
                    "notes_file": str(notes_file.relative_to(root)), "notes_sha256": notes_digest, "html_sha256": html_digest,
                    "before_body_sha256": exp_before_sha, "after_body_sha256": after_sha, "old_heads": old_heads, "preview": preview,
                    "stages": {"git_prepare": {"status": "pending", "seed_source": "remote"}, "remote_git": {"status": "pending", "atomic": True}, "local_git": {"status": "pending", "branches": {}}, "github_release": {"status": "pending", "atomic_with_git": False, "conditional_write_supported": False}, "verification": {"status": "pending"}},
                }
                if cls and isinstance(existing, dict):
                    ps = existing.get("stages")
                    if isinstance(ps, dict):
                        state["stages"].update({k: ps[k] for k in ("git_prepare", "remote_git", "local_git", "github_release", "verification") if k in ps})
                    state.update({k: existing[k] for k in ("prepared_heads", "remote_heads") if k in existing})
                prior_remote_done = isinstance(state["stages"].get("remote_git"), dict) and state["stages"]["remote_git"].get("status") == "completed"

                stage = "git-preparation"
                temp_wts: list[Path] = []
                local_res: dict[str, Any] = {}
                rel_action = "skipped"
                try:
                    validate_origin_repository(root, args.repo)
                    git_plan = prepare_git_sync(root, args.version, snapshots, local_branches, descriptions)
                    temp_wts, new_heads = git_plan["temporary_worktrees"], git_plan["new_heads"]
                    rm_upd, rd_upd, lm_upd, ld_upd = git_plan["remote_main_updated"], git_plan["remote_dev_updated"], git_plan["local_main_updated"], git_plan["local_dev_updated"]
                    state["stages"]["git_prepare"] = {"status": "completed", "seed_source": git_plan.get("seed_source", "remote")}
                    state.update({"updated_at": now_utc(), "status": existing["status"] if (cls and prior_remote_done and isinstance(existing, dict)) else "prepared", "prepared_heads": new_heads})
                    atomic_write_json(state_path, state)
                    for br in SYNC_BRANCHES:
                        if local_branches[br] != new_heads[br] and _git_probe(root, ["merge-base", "--is-ancestor", local_branches[br], new_heads[br]]).returncode != 0:
                            raise NotesSyncError(f"local {br} cannot fast-forward to synchronized commit; resolve it before syncing")

                    stage = "git-push"
                    if rm_upd or rd_upd:
                        fetch_git_branches(root)
                        verify_fetched_heads(root, snapshots)
                        push_branches(root, old_heads, new_heads)
                        r_status = "updated"
                    else:
                        r_status = "already_synced"
                    if r_status == "updated" or not prior_remote_done:
                        state["stages"]["remote_git"] = {"status": "completed", "atomic": True, "result": r_status, "old_heads": old_heads, "new_heads": new_heads}
                        state.update({"updated_at": now_utc(), "status": "remote-git-updated", "remote_heads": new_heads})
                        atomic_write_json(state_path, state)

                    stage = "local-update"
                    for br in SYNC_BRANCHES:
                        try:
                            local_res[br] = {"status": update_local_branch(root, br, local_branches[br], new_heads[br])}
                        except NotesSyncError as lerr:
                            local_res[br] = {"status": "pending_manual_ff", "error": str(lerr)}
                    state["stages"]["local_git"] = {"status": "partial" if any(v["status"] == "pending_manual_ff" for v in local_res.values()) else "completed", "branches": local_res}
                    state.update({"updated_at": now_utc(), "status": "local-git-updated"})
                    atomic_write_json(state_path, state)

                    stage = "release"
                    if preview["release_update_required"]:
                        for br in SYNC_BRANCHES:
                            if fetch_branch_snapshot(args.repo, br)["head"] != new_heads[br]:
                                raise NotesSyncError(f"remote {br} drifted before updating Release")
                        state.update({"updated_at": now_utc(), "status": "release-updating"})
                        atomic_write_json(state_path, state)
                        rel_action = update_release_body(args.repo, release, exp_before_sha, body)
                    state["stages"]["github_release"] = {"status": "completed", "atomic_with_git": False, "conditional_write_supported": False, "release_id": release["id"], "result": rel_action}

                    stage = "verification"
                    vrel = fetch_release_by_id(args.repo, release["id"])
                    if vrel.get("tag_name") != args.version or vrel.get("draft") is not False or vrel.get("prerelease") != release.get("prerelease"):
                        raise NotesSyncError("GitHub Release tag or publication state drifted after sync")
                    if not release_body_matches(vrel.get("body") or "", notes):
                        raise NotesSyncError("GitHub Release body does not match canonical changelog")
                    vbr: dict[str, Any] = {}
                    for br in SYNC_BRANCHES:
                        snap = fetch_branch_snapshot(args.repo, br)
                        if snap["head"] != new_heads[br]:
                            raise NotesSyncError(f"remote {br} did not reach synchronized commit")
                        if read_item_descriptions(target_item(_parse_appcast_bytes(snap["appcast_content"]), args.version)) != descriptions:
                            raise NotesSyncError(f"remote {br} appcast description does not match rendered changelog")
                        vbr[br] = {"head": snap["head"], "appcast_sha": snap["appcast_sha"], "appcast_sha256": snap["appcast_content_sha256"]}
                    verification = {"release_body_sha256": sha256_text(normalize_body(vrel.get("body") or "")), "branches": vbr}
                    state["stages"]["verification"] = {"status": "completed"}
                except NotesSyncError as err:
                    state.update({"updated_at": now_utc(), "status": "failed", "failed_stage": stage, "error": str(err)})
                    atomic_write_json(state_path, state)
                    raise
                finally:
                    _cleanup_worktrees(root, temp_wts, warn=True)

                if any(v["status"] == "pending_manual_ff" for v in local_res.values()):
                    lm_upd = local_res[MAIN_BRANCH]["status"] not in {"already_at_target", "pending_manual_ff"}
                    ld_upd = local_res[DEV_BRANCH]["status"] not in {"already_at_target", "pending_manual_ff"}
                    print("warning: remote sync succeeded, but local branch fast-forward needs manual update; rerun or ff locally", file=sys.stderr)

                state.update({"updated_at": now_utc(), "status": "completed", "verification": verification, "release_updated": preview["release_update_required"], "remote_main_updated": rm_upd, "remote_dev_updated": rd_upd, "local_main_updated": lm_upd, "local_dev_updated": ld_upd, "remote_heads": new_heads})
                atomic_write_json(state_path, state)
                print(json.dumps(state, ensure_ascii=False, indent=2, sort_keys=True))
            finally:
                _ACTIVE_PASS_FDS = prev_fds
                _ACTIVE_CHILD_ENV = prev_cenv
    except ReleaseLockError as err:
        raise NotesSyncError(str(err)) from err


def sync_notes_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="release-easydict.sh sync-notes", description="Sync edited release notes cleanly after release.")
    p.add_argument("version")
    p.add_argument("--repo", default="tisfeng/Easydict")
    p.add_argument("--notes-file", type=Path)
    p.add_argument("--state", type=Path)
    p.add_argument("--execute", action="store_true", help="write the GitHub Release body, remote main/dev appcasts, and local branches")
    a = p.parse_args(argv)
    a.notes_file = a.notes_file or Path("changelog") / f"{a.version}.md"
    try:
        sync_notes(a)
        return 0
    except (NotesSyncError, ReleaseNotesError, OSError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1

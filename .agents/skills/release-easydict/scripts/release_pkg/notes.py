"""Zero-dependency Markdown->HTML renderer, canonical notes validation, PR policy, and idempotent sync-notes."""
from __future__ import annotations
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
import hashlib
import html
from html.parser import HTMLParser
from urllib.parse import urlsplit
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any
from .core import (
    CHANGELOG_DIR,
    DEFAULT_REPOSITORY, VERSION_RE, ReleaseError,
    atomic_write_json, file_lock, read_json_object, require_idle_publication,
    resolve_lock_root, version_is_greater, sha256_text, validate_remote_url_matches_repository,
)
IGNORED_BOT_LOGINS = {"app/dependabot", "app/github-actions", "dependabot[bot]", "github-actions[bot]"}
ENTRY_PATTERN = re.compile(r"^(?P<bullet>(?:\s*[*+-]\s+)?)(?P<title>.+?)\s+by\s+(?P<author>@\S+)\s+in\s+(?P<reference>.+?)\s*$")
MARKDOWN_PR_REF = re.compile(r"^\[#(?P<label_number>\d+)\]\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<url_number>\d+))\)$")
RAW_PR_REF = re.compile(r"^(?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<number>\d+))$")
MARKDOWN_COMMIT_REF = re.compile(r"^\[`?(?P<label>[0-9a-fA-F]{7,40})`?\]\((?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40}))\)$")
RAW_COMMIT_REF = re.compile(r"^(?P<url>https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40}))$")
PR_URL_PATTERN = re.compile(r"https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/pull/(?P<number>\d+)")
COMMIT_URL_PATTERN = re.compile(r"https://github\.com/(?P<repo>[^/\s]+/[^/\s]+)/commit/(?P<sha>[0-9a-fA-F]{7,40})")
EN_START_MARKER, EN_END_MARKER = "<!-- release-notes:en:start -->", "<!-- release-notes:en:end -->"
ZH_START_MARKER, ZH_END_MARKER = "<!-- release-notes:zh:start -->", "<!-- release-notes:zh:end -->"
SHARED_START_MARKER, SHARED_END_MARKER = "<!-- release-notes:shared:start -->", "<!-- release-notes:shared:end -->"
EXPECTED_BILINGUAL_MARKERS = (EN_START_MARKER, EN_END_MARKER, ZH_START_MARKER, ZH_END_MARKER)
EXPECTED_BILINGUAL_WITH_SHARED_MARKERS = (*EXPECTED_BILINGUAL_MARKERS, SHARED_START_MARKER, SHARED_END_MARKER)
ALL_VALID_MARKERS = frozenset(EXPECTED_BILINGUAL_WITH_SHARED_MARKERS)
RELEASE_NOTES_MARKER_RE = re.compile(r"<!--\s*release-notes:[^>]*-->")
HORIZONTAL_RULE_RE = re.compile(r"^(?:-{3,}|\*{3,}|_{3,})$")
_INLINE_TOKEN_RE = re.compile(
    r"`([^`]+)`"
    r"|\[([^\]]+)\]\((https?://[^\s<>()]*(?:\([^\s<>()]*\)[^\s<>()]*)*)\)"
    r"|(<img\b[^>]*>)"
    r"|\*\*([^*]+)\*\*"
    r"|\*([^*]+)\*"
    r"|(?<![\w\"'=])(https?://[^\s<>]+)"
)
_INLINE_NO_AUTO_RE = re.compile(
    r"`([^`]+)`"
    r"|\[([^\]]+)\]\((https?://[^\s<>()]*(?:\([^\s<>()]*\)[^\s<>()]*)*)\)"
    r"|(<img\b[^>]*>)"
    r"|\*\*([^*]+)\*\*"
    r"|\*([^*]+)\*"
)
TRAILING_URL_PUNCT = ".,;:!?]}"

class ReleaseNotesError(ReleaseError):
    """Raised when canonical release notes validation or verification fails."""

class ReleaseContentError(ReleaseError):
    """Raised when release content or PR policy validation fails."""

class NotesSyncError(RuntimeError):
    """Raised when post-release notes synchronization fails."""

# MARK: - Zero-Dependency Stdlib Markdown -> HTML5 Renderer
def _format_bare_url(raw: str) -> tuple[str, str]:
    url = raw.rstrip(TRAILING_URL_PUNCT)
    while url.endswith(")") and url.count(")") > url.count("("):
        url = url[:-1]
    suffix = raw[len(url):]
    if not url:
        return html.escape(raw, quote=False), ""
    return f'<a href="{html.escape(url, quote=True)}">{html.escape(url, quote=False)}</a>', html.escape(suffix, quote=False)

def _render_inline(text: str, *, autolink: bool = True) -> str:
    out: list[str] = []
    pos = 0
    pat = _INLINE_TOKEN_RE if autolink else _INLINE_NO_AUTO_RE
    for m in pat.finditer(text):
        if m.start() > pos:
            out.append(html.escape(text[pos:m.start()], quote=False))
        groups = m.groups()
        code, link_lbl, link_url, img_tag, bold, italic = groups[:6]
        bare = groups[6] if len(groups) > 6 else None
        if code is not None:
            out.append(f"<code>{html.escape(code, quote=False)}</code>")
        elif link_lbl is not None and link_url is not None:
            out.append(f'<a href="{html.escape(link_url, quote=True)}">{_render_inline(link_lbl, autolink=False)}</a>')
        elif img_tag is not None:
            out.append(img_tag)
        elif bold is not None:
            out.append(f"<strong>{_render_inline(bold, autolink=autolink)}</strong>")
        elif italic is not None:
            out.append(f"<em>{_render_inline(italic, autolink=autolink)}</em>")
        elif bare is not None:
            anchor, tail = _format_bare_url(bare)
            out.append(anchor + tail)
        pos = m.end()
    if pos < len(text):
        out.append(html.escape(text[pos:], quote=False))
    return "".join(out)

def normalize_body(text: str) -> str:
    norm = text.replace("\r\n", "\n").replace("\r", "\n")
    return norm[:-1] if norm.endswith("\n") else norm

def notes_sha256(text: str) -> str:
    return sha256_text(normalize_body(text))

def renderer_identity() -> str:
    return "stdlib-markdown/2"

def render_markdown(text: str) -> str:
    """Deterministic zero-dependency Markdown to HTML5 renderer for release notes."""
    lines = normalize_body(text).split("\n")
    blocks: list[str] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if not stripped:
            i += 1
            continue
        if stripped.startswith("```"):
            code_lines: list[str] = []
            i += 1
            while i < len(lines) and not lines[i].strip().startswith("```"):
                code_lines.append(lines[i])
                i += 1
            i += 1
            blocks.append(f"<pre><code>{html.escape(chr(10).join(code_lines), quote=False)}</code></pre>")
            continue
        hm = re.match(r"^(#{1,6})\s+(.+?)(?:\s+#+)?$", stripped)
        if hm:
            lvl = len(hm.group(1))
            blocks.append(f"<h{lvl}>{_render_inline(hm.group(2))}</h{lvl}>")
            i += 1
            continue
        if re.match(r"^[-*+]\s+", stripped) or re.match(r"^\d+\.\s+", stripped):
            ordered = bool(re.match(r"^\d+\.\s+", stripped))
            tag, pat = ("ol", r"^\s*\d+\.\s+") if ordered else ("ul", r"^\s*[-*+]\s+")
            items: list[str] = []
            while i < len(lines) and re.match(pat, lines[i]):
                item_text = re.sub(pat, "", lines[i]).strip()
                i += 1
                while i < len(lines) and lines[i].strip() and not re.match(r"^\s*(?:[-*+]|\d+\.|#{1,6}|```)\s*", lines[i]):
                    item_text += " " + lines[i].strip()
                    i += 1
                items.append(f"<li>{_render_inline(item_text)}</li>")
            blocks.append(f"<{tag}>\n" + "\n".join(items) + f"\n</{tag}>")
            continue
        para_lines = [stripped]
        i += 1
        while i < len(lines):
            nxt = lines[i].strip()
            if not nxt or nxt.startswith("```") or re.match(r"^(?:#{1,6}\s+|[-*+]\s+|\d+\.\s+)", nxt):
                break
            para_lines.append(nxt)
            i += 1
        blocks.append(f"<p>{_render_inline(' '.join(para_lines))}</p>")
    return "\n".join(blocks)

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
    if text.startswith("\ufeff") or "\r" in text or "\x00" in text:
        raise ReleaseNotesError("release notes must be UTF-8 with LF endings and no BOM/NUL")
    if not normalize_body(text).strip():
        raise ReleaseNotesError("release notes must not be empty")
    if text.startswith("---\n"):
        raise ReleaseNotesError("release notes must not contain YAML front matter")
    return text

HEADING_PREFIXES = {
    "# ✨ feat: ": "# ✨ 新功能：",
    "# 🐞 fix: ": "# 🐞 修复：",
    "# 🔒 security: ": "# 🔒 安全：",
    "# 🚀 perf: ": "# 🚀 性能：",
    "# 🔧 chore: ": "# 🔧 维护：",
}

def _validate_headings(en: str, zh: str, shared: str) -> None:
    first = en.splitlines()[0]
    prefix = next((p for p in HEADING_PREFIXES if first.startswith(p)), None)
    if not prefix:
        choices = ", ".join(p + "<summary>" for p in HEADING_PREFIXES)
        raise ReleaseNotesError(f"invalid English heading, expected one of: {choices}")
    for lang, body, expected in (("en", en, prefix), ("zh", zh, HEADING_PREFIXES[prefix])):
        title = re.sub(r"\s+#+\s*$", "", body.splitlines()[0])
        if not re.fullmatch(re.escape(expected) + r"\S.*", title):
            raise ReleaseNotesError(f"invalid {lang} heading, expected {expected}<summary>")
        # Count rendered headings so examples in fenced code blocks do not count.
        if render_markdown(body).count("<h1>") != 1:
            raise ReleaseNotesError(f"{lang} must have exactly one level-one heading")
    if "<h1>" in render_markdown(shared):
        raise ReleaseNotesError("shared section must not contain a level-one heading")

class _ScreenshotParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.sources: set[str] = set()

    def handle_starttag(self, tag, attrs):
        if tag != "img":
            return
        values = dict(attrs)
        src = (values.get("src") or "").strip()
        try:
            url = urlsplit(src)
            valid = url.scheme == "https" and url.hostname and not url.username and not url.password
        except ValueError:
            valid = False
        if not valid or len(values) != len(attrs) or not (values.get("alt") or "").strip():
            raise ReleaseNotesError("screenshot requires a public HTTPS src and nonempty alt")
        if src in self.sources or len(self.sources) >= 2:
            raise ReleaseNotesError("use at most two distinct screenshots, each once")
        self.sources.add(src)

def _validate_screenshots(en: str, zh: str, shared: str) -> None:
    parser = _ScreenshotParser()
    for locale, section in (("en", en), ("zh", zh), ("shared", shared)):
        rendered = render_markdown(section)
        prose = re.sub(r"<code\b[^>]*>.*?</code>", "", rendered, flags=re.S)
        if re.search(r"!\[|!<a |&lt;img\b", prose, re.I):
            raise ReleaseNotesError("use shared HTML img for screenshots so Sparkle renders them")
        parser.feed(rendered)
        if locale != "shared" and parser.sources:
            raise ReleaseNotesError("screenshots belong in the shared section")
    parser.close()

def parse_notes_sections(text: str, *, require_bilingual: bool = False) -> dict[str, Any]:
    """Parse canonical notes into legacy single-section or validated bilingual en/zh sections."""
    norm = normalize_body(text)
    if not RELEASE_NOTES_MARKER_RE.search(norm):
        if require_bilingual:
            raise ReleaseNotesError("release notes must include bilingual en/zh sections")
        return {"mode": "legacy", "sections": {None: norm}}
    lines = norm.split("\n")
    found: list[tuple[int, str]] = []
    for idx, line in enumerate(lines):
        matches = RELEASE_NOTES_MARKER_RE.findall(line)
        if not matches:
            continue
        stripped = line.strip()
        if len(matches) != 1 or stripped not in ALL_VALID_MARKERS:
            raise ReleaseNotesError(f"invalid release-notes marker on line {idx + 1}: {stripped}")
        found.append((idx, stripped))
    if [m for _, m in found] not in (list(EXPECTED_BILINGUAL_MARKERS), list(EXPECTED_BILINGUAL_WITH_SHARED_MARKERS)):
        raise ReleaseNotesError("release-notes markers must appear once in order: en:start, en:end, zh:start, zh:end (optional trailing shared)")
    en_s, en_e, zh_s, zh_e = (idx for idx, _ in found[:4])
    outside = list(range(0, en_s)) + list(range(en_e + 1, zh_s))
    shared_body = ""
    if len(found) == 6:
        sh_s, sh_e = found[4][0], found[5][0]
        outside.extend(range(zh_e + 1, sh_s))
        outside.extend(range(sh_e + 1, len(lines)))
        shared_body = "\n".join(lines[sh_s + 1 : sh_e]).strip()
        if not shared_body:
            raise ReleaseNotesError("bilingual release notes shared section must not be empty")
    else:
        outside.extend(range(zh_e + 1, len(lines)))
    for idx in outside:
        st = lines[idx].strip()
        if st and not HORIZONTAL_RULE_RE.fullmatch(st):
            raise ReleaseNotesError(f"unexpected content outside release-notes markers on line {idx + 1}")
    en_body = "\n".join(lines[en_s + 1 : en_e]).strip()
    zh_body = "\n".join(lines[zh_s + 1 : zh_e]).strip()
    if not en_body or not zh_body:
        raise ReleaseNotesError("bilingual release notes en and zh sections must not be empty")
    if require_bilingual:
        _validate_headings(en_body, zh_body, shared_body)
        _validate_screenshots(en_body, zh_body, shared_body)
    return {"mode": "bilingual", "en": en_body, "zh": zh_body, "shared": shared_body}

_LAYOUT = (
    ("⚠️ Before You Upgrade", "⚠️ 升级须知"),
    ("✨ Main Updates", "✨ 主要更新"),
    ("🛠 Improvements and Fixes", "🛠 其他改进与修复"),
    ("💡 Recent Highlights", "💡 近期值得关注的更新"),
    ("👋 New Contributors", "👋 新贡献者"),
)


def validate_layout(text: str, version: str, repo: str) -> list[str]:
    """Validate new notes at authoring time. Keep historical rendering independent."""
    sections = parse_notes_sections(text, require_bilingual=True)
    signatures = []
    base = re.escape(f"https://github.com/{repo}")
    for i, lang in enumerate(("en", "zh")):
        lines = sections[lang].splitlines()
        footer = ("**Full Changelog**: ", "**完整更新日志**：")[i]
        link = re.fullmatch(re.escape(footer) + r"\[(\d+\.\d+\.\d+)\.\.\." + re.escape(version)
                            + r"\]\(" + base + r"/compare/\1\.\.\." + re.escape(version) + r"\)", lines[-1])
        if not link or sum(line.startswith(footer) for line in lines) != 1:
            raise ReleaseNotesError(f"{lang}: missing or invalid full changelog")
        headings = ["## " + pair[i] for pair in _LAYOUT]
        groups: dict[int, list[str]] = {-1: []}
        fenced = False
        for line in lines[1:-1]:
            line = line.strip()
            if line.startswith("```"):
                fenced = not fenced
            if not fenced and line.startswith("## "):
                if line not in headings or headings.index(line) <= max(groups):
                    raise ReleaseNotesError(f"{lang}: unexpected or out-of-order section {line}")
                groups[headings.index(line)] = []
            elif line:
                groups[max(groups)].append(line)
        if fenced or 1 not in groups or not all(groups.values()) or groups[-1][0].startswith(("* ", "- ", "#")):
            raise ReleaseNotesError(f"{lang}: expected introduction and nonempty ordered sections")
        versions = []
        for row in groups.get(3, []):
            match = re.fullmatch(r"\* \[(\d+\.\d+\.\d+)\]\(" + base + r"/releases/tag/\1\) — \S.*", row)
            if not match or not version_is_greater(versions[-1] if versions else version, match[1]):
                raise ReleaseNotesError(f"{lang}: invalid or repeated highlight: {row}")
            versions.append(match[1])
        if versions and not 2 <= len(versions) <= 4:
            raise ReleaseNotesError("expected 2–4 recent highlights")
        signatures.append((list(groups), versions, link[1]))
    if signatures[0] != signatures[1]:
        raise ReleaseNotesError("bilingual sections, highlights or comparison versions differ")
    parse_release_notes_entries(text, repo)
    return signatures[0][1]


def render_appcast_descriptions(text: str, release_url: str, *, require_bilingual: bool = False) -> list[tuple[str | None, str]]:
    parsed = parse_notes_sections(text, require_bilingual=require_bilingual)
    if parsed["mode"] == "legacy":
        return [(None, render_markdown(parsed["sections"][None]))]

    shared = render_markdown(parsed["shared"])
    href = f'href="{html.escape(release_url, quote=True)}"'

    def localized_html(lang: str, label: str) -> str:
        body = render_markdown(parsed[lang])
        if href not in body and href not in shared:
            link = f'<a {href}>{label} ↗</a>'
            footer = body.splitlines()[-1]
            if footer.startswith(("<p><strong>Full Changelog</strong>:", "<p><strong>完整更新日志</strong>：")):
                body = body.removesuffix("</p>") + f" · {link}</p>"
            else:
                body += f"\n<p>{link}</p>"
        return f"{body}\n{shared}" if shared else body

    en_html = localized_html("en", "View release on GitHub")
    zh_html = localized_html("zh", "在 GitHub 查看此版本")
    return [("en", en_html), ("zh-Hans", zh_html), ("zh-Hant", zh_html)]

def descriptions_sha256(descriptions: list[tuple[str | None, str]]) -> str:
    if len(descriptions) == 1 and descriptions[0][0] is None:
        return sha256_text(descriptions[0][1])
    return sha256_text(json.dumps([{"lang": l, "html": h} for l, h in descriptions], ensure_ascii=False, separators=(",", ":")))

def notes_metadata(path: Path, version: str, *, repo: str = DEFAULT_REPOSITORY, require_bilingual: bool = False) -> dict[str, Any]:
    notes = read_notes(path, version)
    descs = render_appcast_descriptions(notes, f"https://github.com/{repo}/releases/tag/{version}", require_bilingual=require_bilingual)
    meta: dict[str, Any] = {
        "schema_version": 1, "version": version, "path": f"{CHANGELOG_DIR}/{version}.md",
        "markdown_sha256": notes_sha256(notes), "renderer": renderer_identity(), "html_sha256": descriptions_sha256(descs),
    }
    if len(descs) > 1 or descs[0][0] is not None:
        meta["mode"] = "bilingual"
        meta["localized_html_sha256"] = {lang: sha256_text(h) for lang, h in descs if lang is not None}
    return meta

def verify_release(path: Path, version: str, payload: dict[str, Any]) -> str:
    notes = read_notes(path, version)
    if payload.get("tagName") != version:
        raise ReleaseNotesError("GitHub Release tag does not match version")
    body = payload.get("body")
    if not isinstance(body, str) or normalize_body(body) != normalize_body(notes):
        raise ReleaseNotesError("GitHub Release body differs from canonical changelog Markdown")
    return notes_sha256(notes)

# MARK: - PR Policy & Content Capture
def classify_release_pr(pr: dict[str, Any]) -> dict[str, str]:
    author = pr.get("author")
    login = author.get("login") if isinstance(author, dict) else (author if isinstance(author, str) else "")
    is_bot = isinstance(author, dict) and author.get("is_bot") is True
    norm = login.casefold()
    if is_bot or norm in IGNORED_BOT_LOGINS:
        title = str(pr.get("title") or "").casefold()
        if "star-history" in title:
            reason = "generated star-history assets by a bot"
        elif "dependabot" in norm or "deps" in title:
            reason = "automated dependency update by a bot"
        else:
            reason = "automated PR authored by a bot"
        return {"decision": "ignored", "reason": reason}
    return {"decision": "included", "reason": "human-authored release change"}

def _gh_json(cmd: list[str]) -> dict[str, Any]:
    res = subprocess.run(cmd, timeout=180, check=False, capture_output=True, text=True)
    if res.returncode != 0:
        raise ReleaseContentError(f"command failed: {' '.join(cmd)}\n{res.stderr.strip() or res.stdout.strip()}")
    payload = json.loads(res.stdout)
    if not isinstance(payload, dict):
        raise ReleaseContentError("expected a JSON object")
    return payload

def _resolve_ref_oid(git_dir: Path, ref: str) -> str:
    res = subprocess.run(["git", "-C", str(git_dir), "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"], capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise ReleaseContentError(f"release ref {ref!r} is unavailable in {git_dir}")
    return res.stdout.strip()

def verify_git_ancestry(git_dir: Path, release_ref: str, commit_oid: str, label: str, *, resolved_ref_oid: str | None = None) -> str:
    ref_oid = resolved_ref_oid or _resolve_ref_oid(git_dir, release_ref)
    probe = subprocess.run(["git", "-C", str(git_dir), "rev-parse", "--verify", "--quiet", f"{commit_oid}^{{commit}}"], capture_output=True, text=True, check=False)
    if probe.returncode != 0:
        raise ReleaseContentError(f"commit {commit_oid} for {label} is missing from local Git history ({git_dir})")
    full_sha = probe.stdout.strip()
    if subprocess.run(["git", "-C", str(git_dir), "merge-base", "--is-ancestor", full_sha, ref_oid], capture_output=True, text=True, check=False).returncode != 0:
        raise ReleaseContentError(f"commit {full_sha} for {label} is not an ancestor of release ref {release_ref}")
    return full_sha

def _check_repo(found: str, expected: str, kind: str) -> None:
    if found.casefold() != expected.casefold():
        raise ReleaseContentError(f"{kind} belongs to {found!r}, expected target repository {expected!r}")

def _collect_section_references(section_body: str, repository: str) -> tuple[set[int], set[str]]:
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
    entries, direct_commits, seen_prs, seen_commits = [], [], set(), set()
    for idx, line in enumerate(section_body.splitlines()):
        m = ENTRY_PATTERN.match(line)
        if not m:
            continue
        ref = m.group("reference")
        m_pr, r_pr = MARKDOWN_PR_REF.fullmatch(ref), RAW_PR_REF.fullmatch(ref)
        m_cm, r_cm = MARKDOWN_COMMIT_REF.fullmatch(ref), RAW_COMMIT_REF.fullmatch(ref)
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
                raise ReleaseContentError(f"commit link label does not match SHA {sha!r}")
            if sha in seen_commits:
                raise ReleaseContentError(f"duplicate commit entry in release notes: {sha}")
            seen_commits.add(sha)
            direct_commits.append({"commit_sha": sha, "source_title": m.group("title"), "author": m.group("author"), "commit_url": gm.group("url"), "line_index": idx, "bullet": m.group("bullet")})
        elif "github.com/" in ref and ("/pull/" in ref or "/commit/" in ref):
            raise ReleaseContentError(f"malformed GitHub reference in release entry: {ref}")
    extra_prs, extra_commits = _collect_section_references(section_body, repository)
    if not entries and not direct_commits:
        raise ReleaseContentError("release body contains no valid PR or direct commit entries")
    return {"entries": entries, "direct_commits": direct_commits, "all_pr_numbers": sorted(seen_prs | extra_prs), "all_commit_shas": sorted(seen_commits | extra_commits)}

def parse_release_notes_entries(body: str, repository: str) -> dict[str, Any]:
    try:
        parsed_sections = parse_notes_sections(body)
    except ReleaseNotesError as error:
        raise ReleaseContentError(str(error)) from error
    if parsed_sections["mode"] == "legacy":
        return _parse_section_entries(parsed_sections["sections"][None], repository)
    en_parsed = _parse_section_entries(parsed_sections["en"], repository)
    zh_prs, zh_commits = _collect_section_references(parsed_sections["zh"], repository)
    en_prs, en_commits = set(en_parsed["all_pr_numbers"]), set(en_parsed["all_commit_shas"])
    if en_prs != zh_prs:
        raise ReleaseContentError(f"bilingual PR references differ between en and zh sections (missing_in_zh={sorted(en_prs - zh_prs)}, extra_in_zh={sorted(zh_prs - en_prs)})")
    if en_commits != zh_commits:
        raise ReleaseContentError(f"bilingual commit references differ between en and zh sections (missing_in_zh={sorted(en_commits - zh_commits)}, extra_in_zh={sorted(zh_commits - en_commits)})")
    sh_prs, sh_commits = _collect_section_references(parsed_sections["shared"], repository) if parsed_sections["shared"] else (set(), set())
    return {
        "entries": en_parsed["entries"], "direct_commits": en_parsed["direct_commits"],
        "all_pr_numbers": sorted(en_prs | zh_prs | sh_prs), "all_commit_shas": sorted(en_commits | zh_commits | sh_commits),
    }

def fetch_pr_policy(repo: str, number: int) -> dict[str, Any]:
    pr = _gh_json(["gh", "pr", "view", str(number), "--repo", repo, "--json", "number,title,author,state,mergedAt,mergeCommit,url"])
    if "mergedAt" in pr and not pr.get("mergedAt"):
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
    notes_path: Path, version: str, repo: str, *, git_dir: Path | None = None, release_ref: str | None = None, require_bilingual: bool = False,
) -> dict[str, Any]:
    notes = read_notes(notes_path, version)
    parse_notes_sections(notes, require_bilingual=require_bilingual)
    parsed = parse_release_notes_entries(notes, repo)
    pr_nums = parsed["all_pr_numbers"]
    if pr_nums:
        with ThreadPoolExecutor(max_workers=min(8, len(pr_nums))) as pool:
            policies = dict(zip(pr_nums, pool.map(lambda n: fetch_pr_policy(repo, n), pr_nums)))
    else:
        policies = {}
    ref_oid = _resolve_ref_oid(git_dir, release_ref) if (git_dir is not None and release_ref is not None) else None
    ignored = []
    for num, dec in policies.items():
        if dec["decision"] == "ignored":
            ignored.append(f"#{num} ({dec['reason']})")
        elif git_dir is not None and release_ref is not None and dec.get("merge_commit"):
            verify_git_ancestry(git_dir, release_ref, str(dec["merge_commit"]), f"PR #{num}", resolved_ref_oid=ref_oid)
    if git_dir is not None and release_ref is not None:
        for sha in parsed["all_commit_shas"]:
            verify_git_ancestry(git_dir, release_ref, sha, f"commit {sha}", resolved_ref_oid=ref_oid)
    if ignored:
        raise ReleaseContentError("release notes include bot PRs that belong in the ignored list: " + ", ".join(ignored))
    return {"version": version, "entries": len(parsed["entries"]), "direct_commits": len(parsed["direct_commits"]), "validated_prs": len(pr_nums), "ignored_prs": 0}

def capture_payload(
    repository: str, version: str, release: dict[str, Any], *,
    version_commit: str | None = None, git_dir: Path | None = None, release_ref: str | None = None,
) -> dict[str, Any]:
    if release.get("tagName") != version:
        raise ReleaseContentError("release tag does not match requested version")
    body = release.get("body")
    if not isinstance(body, str):
        raise ReleaseContentError("release body is missing")
    parsed = parse_release_notes_entries(body, repository)
    if git_dir is not None and release_ref is not None and parsed["all_commit_shas"]:
        ref_oid = _resolve_ref_oid(git_dir, release_ref)
        resolved = {s: verify_git_ancestry(git_dir, release_ref, s, f"commit {s}", resolved_ref_oid=ref_oid) for s in parsed["all_commit_shas"]}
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

# MARK: - Idempotent Post-Release Notes Sync (Zero-Worktree Git Plumbing)
def _git_out(repo: Path, *args: str) -> str:
    res = subprocess.run(["git", "-C", str(repo), *args], timeout=180, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise NotesSyncError(f"git {' '.join(args)} failed: {res.stderr.strip() or res.stdout.strip()}")
    return res.stdout

def _commit_appcast_plumbing(repo: Path, parent_commit: str, new_xml: bytes, message: str) -> str:
    blob_res = subprocess.run(["git", "-C", str(repo), "hash-object", "-w", "--stdin"], input=new_xml, capture_output=True, check=False)
    if blob_res.returncode != 0:
        raise NotesSyncError("git hash-object failed for appcast.xml")
    blob_sha = blob_res.stdout.decode("utf-8").strip()
    with tempfile.TemporaryDirectory() as td:
        env = {**os.environ, "GIT_INDEX_FILE": str(Path(td) / "index")}
        subprocess.run(["git", "-C", str(repo), "read-tree", parent_commit], env=env, check=True, capture_output=True)
        subprocess.run(["git", "-C", str(repo), "update-index", "--cacheinfo", f"100644,{blob_sha},appcast.xml"], env=env, check=True, capture_output=True)
        tree_sha = subprocess.run(["git", "-C", str(repo), "write-tree"], env=env, check=True, capture_output=True, text=True).stdout.strip()
    return subprocess.run(["git", "-C", str(repo), "commit-tree", tree_sha, "-p", parent_commit, "-m", message], check=True, capture_output=True, text=True).stdout.strip()

def _checked_out_worktrees(repo: Path) -> dict[str, Path]:
    res: dict[str, Path] = {}
    cur_wt: Path | None = None
    for ln in _git_out(repo, "worktree", "list", "--porcelain").splitlines():
        if ln.startswith("worktree "):
            cur_wt = Path(ln[9:])
        elif ln.startswith("branch refs/heads/") and cur_wt is not None:
            res[ln[len("branch refs/heads/"):]] = cur_wt
    return res

def sync_notes(version: str, *, repo: str = DEFAULT_REPOSITORY, notes_file: Path | None = None, execute: bool = False, source_root: Path | None = None) -> dict[str, Any]:
    from .git_appcast import update_appcast_description_bytes
    if not VERSION_RE.fullmatch(version):
        raise NotesSyncError("invalid version")
    root = (source_root or Path.cwd()).resolve()
    nfile = notes_file or (root / f"{CHANGELOG_DIR}/{version}.md")
    notes_text = read_notes(nfile, version)
    sections = parse_notes_sections(notes_text)
    if sections["mode"] == "bilingual":
        _validate_screenshots(sections["en"], sections["zh"], sections["shared"])
    descriptions = render_appcast_descriptions(notes_text, f"https://github.com/{repo}/releases/tag/{version}")
    if execute:
        for label, extra in (("fetch URL", []), ("push URL", ["--push"])):
            for url in _git_out(root, "remote", "get-url", "--all", *extra, "origin").splitlines():
                if url.strip():
                    validate_remote_url_matches_repository(url.strip(), repo, label)
        if _git_out(root, "status", "--porcelain", "--untracked-files=all").strip():
            raise NotesSyncError("working tree must be clean before sync-notes --execute")
    lock_root = resolve_lock_root(root)
    mgr = file_lock(lock_root, "publish-global", {"version": version, "action": "sync-notes"}) if execute else nullcontext()
    with mgr, (file_lock(lock_root, version, {"version": version, "action": "sync-notes"}) if execute else nullcontext()):
        if execute:
            require_idle_publication(lock_root)
        _git_out(root, "fetch", "--no-tags", "--prune", "origin", "+refs/heads/main:refs/remotes/origin/main", "+refs/heads/dev:refs/remotes/origin/dev")
        query = ["gh", "release", "view", version, "--repo", repo, "--json", "databaseId,tagName,isDraft,isPrerelease,body,url"]
        rel = _gh_json(query)
        if (rel.get("tagName") != version or rel.get("isDraft") is not False
                or not rel.get("databaseId") or not isinstance(rel.get("isPrerelease"), bool)):
            raise NotesSyncError(f"GitHub Release {version} must be published (not Draft)")
        branch_plans: dict[str, dict[str, Any]] = {}
        for br in ("main", "dev"):
            rem_oid = _git_out(root, "rev-parse", f"refs/remotes/origin/{br}").strip()
            loc_oid = _git_out(root, "rev-parse", f"refs/heads/{br}").strip()
            if subprocess.run(["git", "-C", str(root), "merge-base", "--is-ancestor", loc_oid, rem_oid], capture_output=True, check=False).returncode != 0:
                if execute:
                    raise NotesSyncError(f"local {br} has unpushed commits ahead of origin/{br}; push or isolate before sync-notes --execute")
            cur_xml = subprocess.run(["git", "-C", str(root), "cat-file", "-p", f"{rem_oid}:appcast.xml"], capture_output=True, check=True).stdout
            new_xml, changed = update_appcast_description_bytes(cur_xml, version, descriptions)
            branch_plans[br] = {"remote_oid": rem_oid, "local_oid": loc_oid, "changed": changed, "new_xml": new_xml}
        release_changed = normalize_body(rel.get("body") or "") != normalize_body(notes_text)
        summary = {
            "version": version, "repository": repo, "execute": execute, "release_url": rel.get("url"),
            "release_body_changed": release_changed,
            "branches": {br: {"changed": info["changed"], "remote_oid": info["remote_oid"]} for br, info in branch_plans.items()},
        }
        if not execute:
            return summary
        refspecs, leases, new_heads = [], [], {}
        for br, info in branch_plans.items():
            if info["changed"]:
                new_commit = _commit_appcast_plumbing(root, info["remote_oid"], info["new_xml"], f"docs(release): sync {version} release notes in appcast")
                leases.append(f"--force-with-lease=refs/heads/{br}:{info['remote_oid']}")
                refspecs.append(f"{new_commit}:refs/heads/{br}")
                new_heads[br] = new_commit
        expected = {br: new_heads.get(br, info["remote_oid"]) for br, info in branch_plans.items()}
        before = sha256_text(normalize_body(rel.get("body") or ""))
        target = sha256_text(normalize_body(notes_text))
        journal = lock_root / f"sync-notes-{version}.json"
        def verify_snapshot(expected_heads: dict[str, str], allowed: set[str]) -> str:
            refs = _git_out(root, "ls-remote", "origin", "refs/heads/main", "refs/heads/dev")
            heads = {ref.split("/")[-1]: oid for oid, ref in (line.split() for line in refs.splitlines())}
            if heads != expected_heads:
                raise NotesSyncError("remote branches changed during notes sync")
            current = _gh_json(query)
            digest = sha256_text(normalize_body(current.get("body") or ""))
            if digest not in allowed or any(current.get(k) != rel[k] for k in ("databaseId", "tagName", "isDraft", "isPrerelease")):
                raise NotesSyncError("GitHub Release changed during notes sync")
            return digest

        bases = {br: info["remote_oid"] for br, info in branch_plans.items()}
        checkpoint = {"repo": repo, "id": rel["databaseId"], "beta": rel["isPrerelease"],
                      "before": before, "target": target, "heads": expected, "bases": bases}
        if journal.exists():
            saved = read_json_object(journal)
            if (any(saved.get(k) != checkpoint[k] for k in ("repo", "id", "beta", "target"))
                    or before not in (saved["before"], target) or bases not in (saved["heads"], saved["bases"])):
                raise NotesSyncError(f"unfinished notes sync has drifted; review {journal}")
            # An atomic push may already have succeeded before local branches were updated.
            checkpoint["bases"] = saved["bases"]
        if refspecs:
            verify_snapshot(bases, {before, target})
        atomic_write_json(journal, checkpoint)
        if refspecs:
            _git_out(root, "-c", "push.followTags=false", "push", "--atomic", *leases, "origin", *refspecs)
        local_updates = {br: oid for br, oid in expected.items()
                         if oid != checkpoint["bases"][br] and oid != branch_plans[br]["local_oid"]}
        if local_updates:
            checked_out = _checked_out_worktrees(root)
            for br, new_oid in local_updates.items():
                co_wt = checked_out.get(br)
                loc_oid = branch_plans[br]["local_oid"]
                if co_wt is not None:
                    dirty = _git_out(co_wt, "status", "--porcelain", "--untracked-files=all").strip()
                    head_oid = _git_out(co_wt, "rev-parse", "HEAD").strip()
                    if not dirty and head_oid == loc_oid:
                        _git_out(co_wt, "merge", "--ff-only", new_oid)
                        summary["branches"][br]["local_update"] = "fast-forward"
                    else:
                        summary["branches"][br]["local_update"] = "pending_manual_ff"
                elif subprocess.run(["git", "-C", str(root), "merge-base", "--is-ancestor", loc_oid, new_oid], capture_output=True, check=False).returncode == 0:
                    _git_out(root, "update-ref", f"refs/heads/{br}", new_oid, loc_oid)
                    summary["branches"][br]["local_update"] = "update-ref"
        if verify_snapshot(expected, {before, target}) != target:
            rid = rel["databaseId"]
            subprocess.run(["gh", "api", "--method", "PATCH", f"repos/{repo}/releases/{rid}", "-f", f"body={notes_text}"], timeout=120, check=True, capture_output=True, text=True)
            verify_snapshot(expected, {target})
        journal.unlink()
        return summary

# MARK: - CLI Shims
def notes_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Canonical release notes validator and renderer.")
    sp = p.add_subparsers(dest="command", required=True)
    for name in ("validate", "render", "verify-release"):
        sub = sp.add_parser(name)
        sub.add_argument("--file", type=Path, required=True)
        sub.add_argument("--version", required=True)
        if name in ("render", "validate"):
            sub.add_argument("--repo", default=os.environ.get("RELEASE_REPOSITORY", DEFAULT_REPOSITORY))
        if name == "validate":
            sub.add_argument("--require-bilingual", action="store_true")
        elif name == "render":
            sub.add_argument("--output", type=Path)
            sub.add_argument("--lang", choices=("en", "zh"))
        elif name == "verify-release":
            sub.add_argument("--repo")
            sub.add_argument("--input-json", type=Path)
    a = p.parse_args(argv)
    try:
        if a.command == "validate":
            if a.require_bilingual and VERSION_RE.fullmatch(a.version) and version_is_greater(a.version, "2.30.0"):
                validate_layout(read_notes(a.file, a.version), a.version, a.repo)
            print(json.dumps(notes_metadata(a.file, a.version, repo=a.repo, require_bilingual=a.require_bilingual), sort_keys=True))
        elif a.command == "render":
            notes_text = read_notes(a.file, a.version)
            descriptions = dict(render_appcast_descriptions(notes_text, f"https://github.com/{a.repo}/releases/tag/{a.version}"))
            if a.lang and None in descriptions:
                raise ReleaseNotesError(f"--lang {a.lang} requires bilingual release notes")
            out = descriptions["zh-Hans"] if a.lang == "zh" else next(iter(descriptions.values()))
            if a.output is None:
                print(out)
            else:
                a.output.write_text(out, encoding="utf-8")
        else:
            if not (a.repo or a.input_json):
                p.error("verify-release requires --repo or --input-json")
            payload = read_json_object(a.input_json, error_type=ReleaseNotesError) if a.input_json else _gh_json(["gh", "release", "view", a.version, "--repo", a.repo, "--json", "body,tagName,url"])
            print(json.dumps({"markdown_sha256": verify_release(a.file, a.version, payload), "url": payload.get("url")}))
        return 0
    except (ReleaseError, OSError, json.JSONDecodeError, subprocess.SubprocessError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1

def content_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Capture and validate GitHub Release content.")
    sp = p.add_subparsers(dest="command", required=True)
    cap = sp.add_parser("capture")
    for fl, kw in (("--repo", {"required": True}), ("--version", {"required": True}), ("--output", {"type": Path, "required": True}), ("--version-commit", {}), ("--git-dir", {"type": Path}), ("--release-ref", {})):
        cap.add_argument(fl, **kw)
    pol = sp.add_parser("validate-pr-policy")
    for fl, kw in (("--repo", {"required": True}), ("--version", {"required": True}), ("--notes", {"type": Path, "required": True}), ("--git-dir", {"type": Path}), ("--release-ref", {})):
        pol.add_argument(fl, **kw)
    a = p.parse_args(argv)
    try:
        if a.command == "capture":
            rel = _gh_json(["gh", "release", "view", a.version, "--repo", a.repo, "--json", "databaseId,body,name,isDraft,isPrerelease,tagName,url"])
            payload = capture_payload(a.repo, a.version, rel, version_commit=a.version_commit, git_dir=a.git_dir, release_ref=a.release_ref)
            atomic_write_json(a.output, payload)
            print(json.dumps({"output": str(a.output), "entries": len(payload["entries"]), "direct_commits": len(payload["direct_commits"])}))
        else:
            print(json.dumps(validate_pr_policy(a.notes, a.version, a.repo, git_dir=a.git_dir, release_ref=a.release_ref)))
        return 0
    except (ReleaseContentError, ReleaseError, OSError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1

def sync_notes_cli(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="release-easydict.sh sync-notes")
    p.add_argument("version")
    p.add_argument("--repo", default=os.environ.get("RELEASE_REPOSITORY", DEFAULT_REPOSITORY))
    p.add_argument("--notes-file", type=Path)
    p.add_argument("--execute", action="store_true")
    a = p.parse_args(argv)
    try:
        print(json.dumps(sync_notes(a.version, repo=a.repo, notes_file=a.notes_file, execute=a.execute), ensure_ascii=False, indent=2))
        return 0
    except (NotesSyncError, ReleaseError, OSError, subprocess.CalledProcessError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1

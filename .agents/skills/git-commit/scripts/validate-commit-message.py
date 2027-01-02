#!/usr/bin/env python3
"""Validate the deterministic structure of a commit message."""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
from pathlib import Path
import re
import sys
from urllib.parse import urlsplit


ALLOWED_TYPES = {"build", "ci", "chore", "docs", "feat", "fix", "perf", "refactor", "revert", "style", "test"}
SEPARATOR = "-" * 70
DIVIDER_RE = re.compile(r"-{3,}")
HEADER_RE = re.compile(r"^(?P<type>[a-z]+)(?:\((?P<scope>[^()\s]+)\))?(?P<breaking>!)?: (?P<subject>\S(?:.*\S)?)$")
FOOTER_LIKE_RE = re.compile(
    r"^(?:BREAKING[ -]CHANGE|(?:Close[sd]?|Fix(?:e[sd])?|Resolve[sd]?|Signed-off-by|Acked-by|Reviewed-by|Tested-by|Reported-by|Co-authored-by))(?::| #)",
    re.I,
)
BREAKING_FOOTER_RE = re.compile(r"^BREAKING CHANGE: \S")
ENGLISH_LABELS = ("Context: ", "Changes: ", "Impact: ", "Trade-offs: ")
CHINESE_LABELS = ("背景：", "变更：", "影响：", "设计取舍：")
# Reserve heading syntax without treating ports, times or C++ names as headings.
WRAPPED_LABEL_RE = re.compile(
    r"^(?:context|changes?|impact|trade-offs):|^[^\W\d_][\w-]*(?:[ \t]+[\w-]+)*[ \t]*(?:：|:(?=\s|$))",
    re.I,
)
REF_HEADING_LIKE_RE = re.compile(r"^[ \t]*references?[ \t]*:", re.I)
REF_ITEM_RE = re.compile(r"^- (?:(?P<label>\S(?:.*\S)?): )?(?P<url>https?://\S+)$")
CO_AUTHOR_LIKE_RE = re.compile(r"^[ \t]*co-authored-by[ \t]*:", re.I)
CO_AUTHOR_RE = re.compile(r"^Co-authored-by: (?P<name>\S(?:[^<>\r\n]*\S)?) <(?P<email>[^@\s<>]+@[^@\s<>]+\.[^@\s<>]+)>$")
HAN_RE = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")
ASCII_RE = re.compile(r"[A-Za-z]")


class ValidationError(RuntimeError):
    """Raised when a commit message violates the repository commit format."""


@dataclass(frozen=True)
class Header:
    commit_type: str
    scope: str | None
    breaking: bool
    has_breaking_footer: bool = False
    subject: str = field(default="", compare=False)
    section_count: int = field(default=0, compare=False)
    issues: tuple[str, ...] = ()


def normalize_message(text: str) -> str:
    return text.replace("\r\n", "\n").replace("\r", "\n").rstrip("\n") + "\n"


def strip_co_authors(message: str) -> str:
    lines = message.rstrip("\n").split("\n")
    first = next((i for i, line in enumerate(lines) if CO_AUTHOR_LIKE_RE.match(line)), None)
    if first is None:
        return message
    seen: set[str] = set()
    for line in lines[first:]:
        m = CO_AUTHOR_RE.fullmatch(line)
        if m is None:
            raise ValidationError("Co-authored-by trailers must form a contiguous 'Co-authored-by: Name <email>' block at the end")
        email = m.group("email").lower()
        if email in seen:
            raise ValidationError(f"Co-authored-by block contains duplicate email '{m.group('email')}'")
        seen.add(email)
    if first < 2 or lines[first - 1] != "" or not lines[first - 2].strip():
        raise ValidationError("Co-authored-by block must have exactly one blank line before it")
    return "\n".join(lines[: first - 1]) + "\n"


def strip_references(block: str) -> tuple[str, list[str]]:
    lines = block.rstrip("\n").split("\n")
    if any(REF_HEADING_LIKE_RE.match(l) and l != "References:" for l in lines):
        raise ValidationError("References section heading must be exactly 'References:'")
    positions = [i for i, l in enumerate(lines) if l == "References:"]
    if not positions:
        return block.rstrip("\n"), []
    if len(positions) != 1:
        raise ValidationError("language block allows at most 1 References section")
    idx = positions[0]
    if idx < 2 or lines[idx - 1] != "" or lines[idx - 2] == "":
        raise ValidationError("References section must have exactly one blank line before it")
    entries = lines[idx + 1 :]
    if not entries:
        raise ValidationError("References section requires at least 1 entry")
    urls: list[str] = []
    for entry in entries:
        m = REF_ITEM_RE.fullmatch(entry)
        if m is None:
            raise ValidationError("References entries must use '- [label: ]http(s)://...' on one line")
        url = m.group("url")
        try:
            parsed = urlsplit(url)
        except ValueError as err:
            raise ValidationError("References entries must end with an absolute HTTP(S) URL") from err
        if parsed.scheme not in {"http", "https"} or not parsed.netloc:
            raise ValidationError("References entries must end with an absolute HTTP(S) URL")
        if url in urls:
            raise ValidationError(f"References section contains duplicate URL '{url}'")
        urls.append(url)
    return "\n".join(lines[: idx - 1]), urls


def validate_body(body: list[str], name: str, labels: tuple[str, ...], short: bool) -> None:
    if short:
        if body:
            raise ValidationError(f"{name}: --short allows no body paragraphs")
        return
    if len(body) not in (3, 4):
        raise ValidationError(f"{name}: expected 3 or 4 labeled paragraphs separated by blank lines")
    for paragraph, label in zip(body, labels):
        first, *continuations = paragraph.splitlines()
        if not first.startswith(label) or len(first) == len(label) or first[len(label)].isspace():
            raise ValidationError(f"{name}: expected {label!r} immediately followed by text")
        for line in continuations:
            line = line.lstrip()
            if WRAPPED_LABEL_RE.match(line) or FOOTER_LIKE_RE.match(line):
                raise ValidationError(f"{name}: unexpected label on a continuation line: {line[:30]!r}")


def split_issue_suffix(subject: str, name: str) -> tuple[str, tuple[str, ...]]:
    """Reserve numeric hash references for the suffix, leaving names like C# intact."""
    suffix = re.search(r"(?: #[1-9][0-9]*){1,2}$", subject)
    title = subject[:suffix.start()] if suffix else subject
    issues = tuple(suffix.group().split()) if suffix else ()
    # Mixed hexadecimal colors are unambiguous. Pure digits remain reserved for Issues.
    plain = re.sub(r"(?<!\w)#(?![0-9]+\b)(?:[0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})\b", "color", title, flags=re.I)
    if not title or title[-1].isspace() or re.search(r"[#＃]\d|(?<!\S)#(?:$|\s*[-+]?\d)", plain):
        raise ValidationError(f"{name}: expected a subject followed by at most two Issue numbers like ' #12 #34'")
    if len(set(issues)) != len(issues):
        raise ValidationError(f"{name}: duplicate Issue number")
    return title, issues


def validate_block(block: str, name: str, labels: tuple[str, ...], short: bool) -> Header:
    paragraphs = [p for p in re.split(r"\n[ \t]*\n+", block) if p]
    if not paragraphs:
        raise ValidationError(f"{name}: block is empty")
    subject_line = paragraphs[0]
    if "\n" in subject_line or len(subject_line) > 80:
        raise ValidationError(f"{name}: subject must be a single line <= 80 characters")
    m = HEADER_RE.fullmatch(subject_line)
    if m is None or m.group("type") not in ALLOWED_TYPES:
        raise ValidationError(f"{name}: subject must use allowed Angular 'type(scope): subject' syntax")
    subject, issues = split_issue_suffix(m.group("subject"), name)
    if subject.endswith((".", "。", "!", "！", "?", "？", ";", "；")):
        raise ValidationError(f"{name}: subject must not end with sentence punctuation")

    content = paragraphs[1:]
    has_breaking_footer = False
    for idx, para in enumerate(content):
        if BREAKING_FOOTER_RE.match(para):
            if idx != len(content) - 1:
                raise ValidationError(f"{name}: BREAKING CHANGE footer must be the final paragraph")
            has_breaking_footer = True
        elif FOOTER_LIKE_RE.match(para):
            raise ValidationError(f"{name}: unsupported or malformed footer paragraph")

    body = content[:-1] if has_breaking_footer else content
    validate_body(body, name, labels, short)
    return Header(m.group("type"), m.group("scope"), m.group("breaking") == "!",
                  has_breaking_footer, subject, len(body), issues)


def validate_message(message: str, mode: str, *, short: bool = False) -> None:
    message = normalize_message(message)
    if re.match(r"^[ \t]*\n", message):
        raise ValidationError("subject must be the first line of the message")
    if "```" in message:
        raise ValidationError("commit message must not contain Markdown code fences")
    message = strip_co_authors(message)

    if mode == "english":
        body, _ = strip_references(message)
        if any(DIVIDER_RE.fullmatch(l) for l in body.splitlines()):
            raise ValidationError("english message must not contain a language separator")
        validate_block(body, "English block", ENGLISH_LABELS, short)
        return

    lines = message.rstrip("\n").split("\n")
    if any(DIVIDER_RE.fullmatch(l) and l != SEPARATOR for l in lines):
        raise ValidationError("bilingual separator must contain exactly 70 hyphens")
    positions = [i for i, l in enumerate(lines) if l == SEPARATOR]
    if len(positions) != 1:
        raise ValidationError(f"bilingual message requires exactly 1 separator, found {len(positions)}")
    idx = positions[0]
    if idx < 2 or idx + 2 >= len(lines) or lines[idx - 1] != "" or lines[idx + 1] != "" or not lines[idx - 2] or not lines[idx + 2]:
        raise ValidationError("bilingual separator must have exactly one blank line before and after it")

    local_raw, eng_raw = "\n".join(lines[: idx - 1]), "\n".join(lines[idx + 2 :])
    local_body, local_urls = strip_references(local_raw)
    eng_body, eng_urls = strip_references(eng_raw)
    local_hdr = validate_block(local_body, "Chinese block", CHINESE_LABELS, short)
    eng_hdr = validate_block(eng_body, "English block", ENGLISH_LABELS, short)

    if local_hdr != eng_hdr:
        raise ValidationError("language blocks must match in type, scope, breaking marker, BREAKING CHANGE footer and Issue numbers in order")
    if local_hdr.section_count != eng_hdr.section_count:
        raise ValidationError("language blocks must have matching section counts")
    if local_hdr.subject == eng_hdr.subject:
        raise ValidationError("language blocks must use distinct local-language and English subjects")
    if HAN_RE.search(eng_hdr.subject) or not ASCII_RE.search(eng_hdr.subject):
        raise ValidationError("English block: subject must contain English text without Han characters")
    if not HAN_RE.search(local_hdr.subject):
        raise ValidationError("Local-language block: Chinese subject must contain Han characters")
    if local_urls != eng_urls:
        raise ValidationError("language blocks must use matching References URLs in the same order")


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate the commit-message structure.")
    parser.add_argument("--file", required=True, help="UTF-8 message file path or '-' for stdin")
    parser.add_argument("--mode", required=True, choices=("english", "bilingual"))
    parser.add_argument("--short", action="store_true", help="Require title-only blocks for trivial edits")
    args = parser.parse_args()
    try:
        raw = sys.stdin.read() if args.file == "-" else Path(args.file).read_text(encoding="utf-8")
        validate_message(raw, args.mode, short=args.short)
    except (ValidationError, OSError, UnicodeError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1
    print(f"ok: valid {args.mode} commit message")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

"""Shared extraction for direct PR follow-up and release evidence."""
import re
from typing import Any

ISSUE_URL_PATTERN = re.compile(r"https://github\.com/(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/issues/(?P<number>\d+)(?:#issuecomment-\d+)?", re.IGNORECASE)
REPO_REF_PATTERN = re.compile(r"(?<![A-Za-z0-9_.-])(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(?P<number>\d+)\b")
LOCAL_REF_PATTERN = re.compile(r"(?<![A-Za-z0-9_./-])#(?P<number>\d+)\b")
ISSUE_HEADING_LABEL = (
    r"(?:关联[ \t]*Issues?(?:[ \t]*与[ \t]*PR)?|Linked[ \t]+Issues?|Related[ \t]+Issues[ \t]*&[ \t]*PRs)"
)
LINKED_ISSUES_HEADING = re.compile(
    rf"^##[ \t]+{ISSUE_HEADING_LABEL}(?:[ \t]*/[ \t]*{ISSUE_HEADING_LABEL})?[ \t]*\r?$",
    re.IGNORECASE | re.MULTILINE,
)
H2_PATTERN = re.compile(r"^##(?!#)[ \t]+.*$", re.MULTILINE)

HIDDEN = re.compile(
    r"<!--.*?(?:-->|\Z)|<details\b[^>]*>.*?(?:</details>|\Z)"
    r"|^[ \t]*(?P<fence>\x60{3,}|~{3,})[^\n]*\n.*?(?:^[ \t]*(?P=fence)[\x60~]*[ \t]*\r?$|\Z)"
    r"|^[ \t]*>[^\n]*|\x60+[^\n\x60]*\x60+",
    re.MULTILINE | re.DOTALL | re.IGNORECASE,
)


def mask_hidden(text: str) -> str:
    """Replace code blocks, HTML comments, <details>, blockquotes, and inline code with '|', preserving offsets."""
    if not text:
        return text
    return HIDDEN.sub(lambda m: re.sub(r"[^\n]", "|", m[0]), text)


def extract_text_references(text: str, repository: str, source: str, *, visible_only: bool = False) -> list[dict[str, Any]]:
    if not text:
        return []
    scan_text = mask_hidden(text) if visible_only else text
    # A Markdown link may display a different issue number or point outside this repository.
    occupied = [m.span() for m in re.finditer(r"\[[^\]\n]*\](?=\(|\[)", scan_text)]
    refs: list[dict[str, Any]] = []
    ranges: list[tuple[int, int]] = []
    visible = scan_text
    if source == "pr_body":
        # Preserve offsets and ordinary history references, including hidden headings.
        visible = scan_text if visible_only else mask_hidden(text)
        for h in LINKED_ISSUES_HEADING.finditer(visible):
            nxt = H2_PATTERN.search(visible, h.end())
            ranges.append((h.end(), nxt.start() if nxt else len(text)))
    for pat, kind in ((ISSUE_URL_PATTERN, "issue_url"), (REPO_REF_PATTERN, "repository_number"), (LOCAL_REF_PATTERN, "local_number")):
        for m in pat.finditer(scan_text):
            if any(s <= m.start() < e for s, e in occupied):
                continue
            occupied.append(m.span())
            repo = m.groupdict().get("repo") or repository
            if repo.casefold() != repository.casefold():
                continue
            k = "linked_issue" if any(s <= m.start() < e for s, e in ranges) and visible[m.start()] != "|" else kind
            line = text[text.rfind("\n", 0, m.start()) + 1 : text.find("\n", m.start()) if text.find("\n", m.start()) != -1 else len(text)].strip()
            refs.append({"issue_number": int(m.group("number")), "source": source, "kind": k, "reference": m.group(0), "context": line})
    return refs

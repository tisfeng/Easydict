"""Read-only detection of potential GitHub issue closing references."""

import re

_REPO = r"[a-z0-9_.-]+/[a-z0-9_.-]+"
_CLOSURE = re.compile(
    r"\b(?:close[sd]?|fix(?:es|ed)?|resolve[sd]?)\b(?u:[\s:：]*)"
    r"(?:\[[^\]\r\n]{0,256}\]\()?[\[<(]*"
    rf"(?:https?://github\.com/(?P<url>{_REPO})/issues/|(?P<short>{_REPO})?#|GH-)"
    r"(?P<number>[0-9]{1,18})(?![a-z0-9_-]|\.[0-9]|/\w)",
    re.I | re.ASCII,
)
_FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
_MARKUP = re.compile(r"<!--|-->|`+")


def scan(text: str, repository: str) -> list[dict]:
    """Return candidates in source order. Lines are 1-based, example is advisory."""
    hits = []
    fence = ""
    comment = False
    matches = _CLOSURE.finditer(text)
    found = next(matches, None)
    offset = 0
    for line, value in enumerate(text.splitlines(keepends=True), 1):
        if found is None:
            break
        marker = _FENCE.match(value)
        if fence:
            if marker and marker[1].startswith(fence) and not value[marker.end():].strip():
                fence = ""
        elif marker and not comment:
            fence = marker[1]
        quoted = value.lstrip().startswith(">") or value.startswith(("    ", "\t"))
        ticks = ""
        markup = _MARKUP.finditer(value) if not fence else iter(())
        token = next(markup, None)
        end = offset + len(value)
        while token or (found and found.start() < end):
            if token and (not found or offset + token.start() < found.start()):
                if token[0].startswith("`") and not comment:
                    if not ticks or token[0] == ticks:
                        ticks = "" if ticks else token[0]
                elif not ticks:
                    comment = token[0] != "-->"
                token = next(markup, None)
                continue
            hits.append({
                "repo": found["url"] or found["short"] or repository,
                "number": int(found["number"]), "line": line, "match": found[0][:512],
                "example": bool(fence or quoted or comment or ticks),
            })
            found = next(matches, None)
        offset = end
    return hits

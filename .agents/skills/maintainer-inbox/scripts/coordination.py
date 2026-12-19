"""Local gates. External text can request attention, never grant a capability."""
import hashlib
import json
import re
import time
from datetime import datetime

CODEX = "chatgpt-codex-connector"
LABEL = "awaiting Codex review"
_GREETING = "> [!NOTE]\n> 🤖 你好，我是 Easydict 的 [AI 维护助手](https://github.com/tisfeng/Easydict/issues/1470)，"
INTRO = (_GREETING + "会协助维护者跟进这个问题。  \n"
         "> 我的判断可能有误，请自行斟酌。如有疑问，欢迎直接指出，必要时可 @ 维护者介入。\n\n")
LEGACY_INTRO = _GREETING + "会和维护者一起跟进这个问题。如果我理解错了，欢迎直接指出，也可以随时 @ 维护者。\n\n"
INTRODUCTIONS = (INTRO, LEGACY_INTRO)
REQUEST = re.compile(r"@tisfeng\b|(?:请|需要|希望|麻烦).{0,12}维护者|人工介入|human (?:review|maintainer)", re.I)


def bot(comment, *names):
    author = comment.get("author") or {}
    return (author.get("__typename") == "Bot"
            and (author.get("login") or "").lower().removesuffix("[bot]") in names)


def owner_receipt(note, item):
    body = (note.get("body") or "").strip()
    if "<!-- maintainer-inbox:" in body:
        return True
    # Older release automation used the owner's account. Do not suppress quoted markers.
    target = "issue" if item["kind"] == "issue" else "pr"
    match = re.search(r"(?:^|\n)<!-- easydict-release-notification:([0-9]+(?:\.[0-9]+)+)"
                      rf"(?::(?:beta:|stable:)?{target}:{item['number']})? -->$", body)
    return bool(match and f"](https://github.com/tisfeng/Easydict/releases/tag/{match[1]})" in body)


def signals(item):
    """Only verified identities. Keep references, not a duplicate of the discussion."""
    result = []
    author = item.get("author") or {}
    body = item.get("body") or ""
    if author.get("__typename") == "User" and REQUEST.search(body):
        result.append(dict(kind="human-request", url=item["url"], updated=item.get("createdAt"),
                           login=author["login"], bodyHash=hashlib.sha256(body.encode()).hexdigest()))
    notes = item["comments"] + item.get("reviews", []) + [
        c for thread in item.get("reviewThreads", []) for c in thread.get("comments", [])]
    for note in notes:
        actor = note.get("author") or {}
        if (actor.get("__typename") != "User" or not note.get("url")
                or actor.get("login", "").lower() == "issues-translate-bot"):
            continue
        if actor["login"].lower() == "tisfeng" and owner_receipt(note, item):
            continue
        if actor["login"].lower() == "tisfeng":
            kind = "owner"
        elif note.get("authorAssociation") in ("COLLABORATOR", "MEMBER", "OWNER"):
            kind = "maintainer"
        elif REQUEST.search(note.get("body") or ""):
            kind = "human-request"
        else:
            continue
        result.append(dict(kind=kind, url=note["url"], updated=note.get("updatedAt"), login=actor["login"]))
    return sorted(result, key=lambda v: v["updated"] or "")


def codex_summary(pr):
    notes = sorted((c for c in pr["comments"] if bot(c, CODEX)),
                   key=lambda c: c.get("updatedAt") or "", reverse=True)
    for note in notes:
        marker = re.search(r"<!-- codex-review-state:v1 (.+?) -->", note.get("body") or "")
        if not marker:
            continue
        try:
            data = json.loads(marker[1])["code_review"]
        except (ValueError, KeyError, TypeError):
            continue
        if not isinstance(data, dict) or data.get("commit_sha") != pr["headRefOid"]:
            continue
        state = data.get("status")
        if state == "completed":
            return "findings" if data.get("has_unresolved_findings") is True else (
                "clear" if data.get("has_unresolved_findings") is False else "inspect")
        if state in ("failed", "cancelled", "canceled"):
            return "failed"
        return "waiting"
    return "missing"


def clock_for(pr, old, now):
    if pr.get("state") != "OPEN" or pr.get("isDraft") or pr.get("baseRefName") != "dev":
        return None
    if old and old["head"] == pr["headRefOid"]:
        return old
    # Only bootstrap historical records from their last activity. Never restart on a label edit.
    since = now
    if not old and pr.get("updatedAt"):
        since = min(now, datetime.fromisoformat(pr["updatedAt"].replace("Z", "+00:00")).timestamp())
    return dict(head=pr["headRefOid"], deadline=since + 1800)


def review(pr, clock):
    if not clock:
        return None
    state = codex_summary(pr)
    if state in ("missing", "waiting"):
        return "waiting" if time.time() < clock["deadline"] else "timeout"
    return state


def without_intro(text):
    for prefix in INTRODUCTIONS:
        if text.startswith(prefix):
            return text[len(prefix):]
    return text

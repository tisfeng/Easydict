"""Local gates. External text can request attention, never grant a capability."""
import hashlib
import json
import re
import time
from datetime import datetime

CODEX = "chatgpt-codex-connector"
LABEL = "awaiting Codex review"
REVIEW_TIMEOUT = 1800
LABEL_DELAY = 600
_GREETING = "> [!NOTE]\n> 🤖 你好，我是 Easydict 的 [AI 维护助手](https://github.com/tisfeng/Easydict/issues/1470)，"
INTRO = (_GREETING + "会协助维护者跟进这个问题。  \n"
         "> ⚠️ AI 助手的判断可能有误，请自行斟酌。如有疑问，请直接评论指出，必要时可 @ 维护者介入。\n\n")
PREVIOUS_INTRO = (_GREETING + "会协助维护者跟进这个问题。  \n"
         "> 我的判断可能有误，请自行斟酌。如有疑问，欢迎直接指出，必要时可 @ 维护者介入。\n\n")
LEGACY_INTRO = _GREETING + "会和维护者一起跟进这个问题。如果我理解错了，欢迎直接指出，也可以随时 @ 维护者。\n\n"
INTRODUCTIONS = (INTRO, PREVIOUS_INTRO, LEGACY_INTRO)


def bot(comment, *names):
    author = comment.get("author") or {}
    return (author.get("__typename") == "Bot"
            and (author.get("login") or "").lower().removesuffix("[bot]") in names)


def signals(item):
    """Version human input, not intent. A quoted or edited receipt is still human input."""
    result = []
    notes = [item] + item["comments"] + item.get("reviews", []) + [
        c for thread in item.get("reviewThreads", []) for c in thread.get("comments", [])]
    for note in notes:
        actor = note.get("author") or {}
        if actor.get("__typename") != "User" or not note.get("url"):
            continue
        login = actor["login"]
        kind = "participant"
        if login.casefold() == "tisfeng":
            kind = "owner"
        elif note.get("authorAssociation") in ("COLLABORATOR", "MEMBER", "OWNER"):
            kind = "maintainer"
        # The issue updatedAt also changes on unrelated labels and Bot replies.
        content = [note.get("body"), note.get("title") if note is item else note.get("state")]
        result.append(dict(kind=kind, url=note["url"], login=login,
                           updated=note.get("createdAt" if note is item else "updatedAt"),
                           bodyHash=hashlib.sha256(json.dumps(content).encode()).hexdigest()))
    return sorted(result, key=lambda v: (v["updated"] or "", v["url"]))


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
    return dict(head=pr["headRefOid"], deadline=since + REVIEW_TIMEOUT)


def label_due(clock):
    return clock["deadline"] - REVIEW_TIMEOUT + LABEL_DELAY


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

MANUAL = "manual review"
HANDOFF = "感谢贡献！该 PR 已进入人工评审模式，后续将由维护者审查。机器人暂停自动评审和跟进，仅保留简单的分支冲突处理。"
AI_REVIEWERS = (CODEX, "copilot-pull-request-reviewer", "coderabbitai", "gemini-code-assist")
LIMITS = {"commits": 50, "versions": 10, "findings": 30}


def review_counts(pr):
    """Count reviewed revisions once, and only distinct root findings, never summaries."""
    versions = set()
    findings = set()
    for review in pr.get("reviews", []):
        if bot(review, *AI_REVIEWERS) and review.get("state") != "PENDING":
            if sha := (review.get("commit") or {}).get("oid"):
                versions.add(sha)
    for thread in pr.get("reviewThreads", []):
        if not thread.get("comments"):
            continue
        root = thread["comments"][0]
        if root.get("replyTo") or not bot(root, *AI_REVIEWERS):
            continue
        if sha := (root.get("originalCommit") or {}).get("oid"):
            versions.add(sha)
        body = re.sub(r"<!--.*?-->", "", root.get("body") or "", flags=re.S)
        if body.strip():
            findings.add((root.get("path"), " ".join(body.split())))
    return dict(commits=(pr.get("commits") or {}).get("totalCount", 0),
                versions=len(versions), findings=len(findings))


def record_direction(db, item, req, control):
    import inbox as core
    n = item["number"]
    if control and req.get("action") not in ("paused", "human-hold", "assessed", "taken-over"):
        raise ValueError("Only record human restrictions during manual review")
    context = core.direction_context(db, item)
    notes = context["signals"]
    key = f"direction:{n}"
    action = req.get("action")
    prior = context["prior"] or {}
    if action == "assessed" and "source" not in req and not control and prior.get("action") in (None, "assessed"):
        # Acknowledge all ordinary input against the exact version, never release a hold.
        req = {"intent": req.get("reason", ""), "responsible": "bot", "next": "继续分诊",
               "source": notes[-1]["url"] if notes else None, **req}
    if (action not in ("accepted", "human-hold", "paused", "taken-over", "assessed")
            or not req.get("reason", "").strip() or not req.get("next", "").strip()):
        raise ValueError("Missing direction assessment")
    source = next((v for v in notes if v["url"] == req.get("source")), None)
    if not source and not (not notes and action == "assessed" and (prior or req.get("releaseVersion"))):
        raise ValueError("Unknown decision source")
    if action in ("accepted", "taken-over") and source["kind"] not in ("owner", "maintainer"):
        raise ValueError("Only maintainers can accept a request")
    if action == "taken-over" and req.get("explicitTakeover") is not True:
        raise ValueError("Record explicit takeover, not an acknowledgement")
    if action == "taken-over" and item["kind"] == "pullRequest":
        state = core.kv_get(db, f"manualReview:{n}", {})
        if not state.get("active") and core.digest(source) in state.get("takeovers", []):
            raise ValueError("Already released takeover")
        state["takeovers"] = sorted(set(state.get("takeovers", [])) | {core.digest(source)})
        core.kv_put(db, f"manualReview:{n}", state)
    easing = (action == prior.get("action") == "human-hold" and req.get("decisionOnly") is True
              and not prior.get("decisionOnly"))
    if (prior.get("action") in ("paused", "taken-over", "human-hold") and (action != prior["action"] or easing)
            and not (control and prior["action"] == "taken-over")):
        if (not source or source["kind"] not in ("owner", "maintainer")
                or source in prior.get("inputs", [])
                or not source.get("updated") or not prior.get("at")
                or datetime.fromisoformat(source["updated"].replace("Z", "+00:00"))
                <= datetime.fromisoformat(prior["at"].replace("Z", "+00:00"))
                or not req.get("releaseReason", "").strip()):
            raise ValueError("Keep hold until new maintainer confirmation")
    intent = req.get("intent", "").strip()
    responsible = req.get("responsible")
    if not intent or responsible not in ("bot", "author", "maintainer"):
        raise ValueError("Record the Agent assessment and next responsible party")
    record = dict(action=action, intent=intent, responsible=responsible, version=req["version"],
                  decisionOnly=action == "human-hold" and req.get("decisionOnly") is True,
                  source=source, inputs=notes, releaseReason=req.get("releaseReason"),
                  releaseVersion=req.get("releaseVersion"), snapshot=core.digest(notes), at=core.now_iso(),
                  reason=req["reason"], next=req["next"])
    core.kv_put(db, key, record)
    if action == "taken-over" and item["kind"] == "pullRequest":
        core.protect_review(db, item)
    return record

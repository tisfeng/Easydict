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


def review_state(note):
    if not bot(note, CODEX):
        return
    marker = re.search(r"<!-- codex-review-state:v1 (.+?) -->", note.get("body") or "")
    if marker:
        try:
            data = json.loads(marker[1])
        except ValueError:
            return
        if isinstance(data, dict):
            return data


def review_record(note):
    data = (review_state(note) or {}).get("code_review")
    return data if isinstance(data, dict) else None


def routine_summary(note, heads):
    """Only the connector's structured progress or clean result for these revisions."""
    state = review_state(note)
    if not state or "code_review" not in state or not state.keys() <= {"code_review", "security_review"}:
        return False
    for key, review in state.items():
        if not isinstance(review, dict):
            return False
        if key == "security_review" and all(value is None for value in review.values()):
            continue
        if review.get("commit_sha") not in heads:
            return False
        status = review.get("status")
        if status not in ("running", "queued", "pending", "completed"):
            return False
        for field in ("has_any_findings", "has_unresolved_findings"):
            if review.get(field) is not False and not (status != "completed" and review.get(field) is None):
                return False
    return True


def codex_summary(pr):
    notes = sorted((c for c in pr["comments"] if bot(c, CODEX)),
                   key=lambda c: c.get("updatedAt") or "", reverse=True)
    for note in notes:
        data = review_record(note)
        if not data or data.get("commit_sha") != pr["headRefOid"]:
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


def review_risk(pr):
    """Daily evidence only. Ignore resolved threads and repeated replies."""
    roots = [t["comments"][0] for t in pr.get("reviewThreads", [])
             if not t.get("isResolved") and t.get("comments")]
    revisions = {(root.get("originalCommit") or {}).get("oid") for root in roots}
    revisions.discard(None)
    if len(revisions) > 1:
        return dict(openThreads=len(roots), originalRevisions=len(revisions),
                    examples=[root["url"] for root in roots if root.get("url")][:3])


def record_direction(db, item, req, control):
    """Record simplified direction state: ack / hold / release (with legacy aliases).

    Preserves releaseVersion in direction:{number} KV for outreach.close_released.
    """
    import inbox as core
    import policy
    n = item["number"]
    action = req.get("action")
    aliases = {"ack": "assessed", "hold": "human-hold", "release": "assessed"}
    releasing = action == "release"
    canonical = aliases.get(action, action)
    if canonical not in ("accepted", "human-hold", "paused", "taken-over", "assessed"):
        raise ValueError("Unknown direction action")
    if control and canonical not in ("paused", "human-hold", "assessed", "taken-over"):
        raise ValueError("Only record human restrictions during manual review")
    prior = core.kv_get(db, f"direction:{n}", {})
    holds = {"human-hold", "paused", "taken-over"}
    manual = policy.manual_trigger()
    if prior.get("action") in holds and not (manual and (releasing or canonical in holds)):
        raise policy.Blocked("Keep hold until explicit maintainer release")
    if not manual and (canonical in holds or releasing):
        policy.note(automationOnly=True)
        raise policy.Blocked("Manual direction required")
    notes = core.human_inputs(db, item)
    source = next((v for v in notes if v["url"] == req.get("source")), None)
    goal = req.get("ownerGoal")
    if goal is not None:
        allowed = ("deliver-pr",) if item["kind"] == "issue" else ("fix", "merge")
        if (item["state"] != "OPEN" or control or not source or source["kind"] != "owner"
                or canonical != "accepted" or req.get("responsible", "bot") != "bot"
                or goal not in (*allowed, "cancel")):
            raise ValueError("Expected a verified owner instruction and applicable goal")
        if goal == "cancel":
            canonical = "assessed"
            core.end_owner_goal(db, item, "cancelled")
        else:
            previous = core.kv_get(db, f"ownerGoal:{n}", {})
            # A requested fix can be an intermediate step toward an outstanding merge.
            if not (goal == "fix" and previous.get("goal") == "merge" and not previous.get("outcome")):
                record = dict(goal=goal, source=source, at=core.now_iso())
                if goal == "merge":
                    if (previous.get("source") == source and previous.get("goal") == goal
                            and (previous.get("head") or previous.get("outcome"))):
                        record = previous  # Replaying an instruction cannot move its authorization.
                    else:
                        import pr_review
                        head, base = req.get("orderHead", ""), req.get("orderBase", "")
                        if not pr_review.incremental(head, base, item["headRefOid"], item["baseRefOid"]):
                            raise ValueError("Verify the head and base at the time of the owner instruction")
                        record.update(head=head, base=base)
                core.kv_put(db, f"ownerGoal:{n}", record)
    if releasing and item["kind"] == "pullRequest":
        core.release_local_review(db, item)
    reason = (req.get("reason") or ("Released hold" if releasing else "Acknowledged")).strip()
    record = dict(
        action=canonical, trigger=policy.trigger(),
        intent=(req.get("intent") or reason).strip(),
        responsible=req.get("responsible") if req.get("responsible") in ("bot", "author", "maintainer") else "bot",
        version=req.get("version") or core.discussion_version(item),
        decisionOnly=canonical == "human-hold" and req.get("decisionOnly") is True,
        source=source,
        inputs=notes,
        releaseReason=req.get("releaseReason"),
        releaseVersion=req.get("releaseVersion"),
        snapshot=core.digest(notes),
        at=core.now_iso(),
        reason=reason,
        next=(req.get("next") or "继续跟进").strip(),
    )
    core.kv_put(db, f"direction:{n}", record)
    if canonical == "taken-over" and item["kind"] == "pullRequest":
        core.protect_review(db, item)
    return record

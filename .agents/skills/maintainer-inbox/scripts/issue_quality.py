"""Review missing information and track reversible closures per Issue."""
from datetime import datetime
import re
import time

import policy

LABEL = "insufficient information"
UNREPRODUCED = "cannot reproduce"
LABELS = {LABEL, UNREPRODUCED, "low quality"}  # Historical closures may still carry the previous label.
DESCRIPTION = "Closed because there wasn't enough information to investigate. Can be reopened with more details."
WAITING = "need more info"


def submitted(item):
    author = (item.get("author") or {}).get("login")
    return [item.get("body") or ""] + [
        c.get("body") or "" for c in item.get("comments", [])
        if author and (c.get("author") or {}).get("login") == author
    ]


def is_bug(item):
    return (any(l["name"].lower() == "bug" for l in item["labels"])
            or bool(re.search(r"(?im)^### (?:运行日志|Runtime log)", item.get("body") or "")))


def evidence(item):
    # A link is a candidate, never proof of the contents of a ZIP.
    text = "\n".join(submitted(item))
    return dict(bug=is_bug(item),
                zipCandidate=bool(re.search(r"(?i)https://[^\s)<>]+\.zip(?:[?#\s)<>]|$)", text)))


def eligible(item, since, *, warned=False):
    author = item.get("author") or {}
    return (item["kind"] == "issue" and item["state"] == "OPEN"
            and author.get("__typename") == "User" and author.get("login") != "tisfeng"
            and (warned or is_bug(item) or (since and datetime.fromisoformat(item["createdAt"].replace("Z", "+00:00"))
                                  >= datetime.fromisoformat(since))))


def confirmed(entry):
    return entry.get("confirmation") in ("reproduced", "source") and bool((entry.get("evidence") or "").strip())


def sufficient(entry):
    return entry.get("logsVerified") is True or confirmed(entry)


def assessment(entry):
    return dict(logsVerified=entry.get("logsVerified") is True, confirmation=entry.get("confirmation"),
                evidence=entry["evidence"])


def explanation(item, entry, warning):
    reason = entry.get("reason", "").strip()
    summary = entry.get("summary", "").strip() if warning else "提醒已满 24 小时，仍缺少排查所需的信息，先暂时关闭此 Issue。"
    if warning and not summary and entry.get("attempt") != "not-reproduced":
        summary = "目前的信息还不足以进一步排查。"
    for paragraph in (summary, reason):
        if not paragraph or len(paragraph) > 200 or len(paragraph.splitlines()) != 1 or "@" in paragraph:
            raise ValueError("Provide short public paragraphs without mentions")
    if entry["problem"] == "logs":
        reason += "请在复现后从菜单栏 Easydict → 帮助 → 导出日志，检查隐私后附上运行日志 ZIP。"
    ending = ("⚠️ 如果本条提醒发出后 **24 小时内**仍缺少必要信息，将暂时关闭此 Issue。补充后可以重新打开。"
              if warning else "欢迎在原帖补充信息，核实后会重新打开并继续排查。")
    return f"@{item['author']['login']} {summary}\n\n{reason}\n\n{ending}"


def warning_state(db, item, notice):
    from inbox import ISSUE, _verified_explanation, digest
    if not _verified_explanation(db, item, notice["token"]):
        return "checkReceipt"
    if digest(submitted(item)) != notice["submission"]:
        return "reassess"
    if {l["name"].casefold() for l in item["labels"]} & ISSUE != {WAITING}:
        return "checkLabel"
    return "due" if time.time() >= notice["deadline"] else "waiting"


def closure_label(record):
    # Older records used attempt=not-reproduced for reports missing logs.
    return record.get("label", LABEL)


def matches(item, record):
    if not active(item):
        return False
    labels = {l["name"].casefold() for l in item["labels"]} & LABELS
    if closure_label(record) == UNREPRODUCED:
        return labels == {UNREPRODUCED}
    return labels in ({LABEL}, {"low quality"})


def version(value):
    if not isinstance(value, str) or not re.fullmatch(r"v?[0-9]+[.][0-9]+[.][0-9]+", value):
        raise ValueError("Expected a stable release version")
    return tuple(map(int, value.lstrip("v").split(".")))


def active(item):
    return (item["state"] == "CLOSED" and item.get("stateReason") == "NOT_PLANNED"
            and any(l["name"].lower() in LABELS for l in item["labels"]))


def status(db):
    from workflow import entries
    from inbox import get_item, digest, protected, fingerprint

    review, warnings = {}, {}
    for key, notice in entries(db, "qualityWarning:"):
        item = get_item(db, int(key))
        if item and item["state"] == "OPEN" and not protected(db, item):
            warnings[key] = dict(state=warning_state(db, item, notice), deadline=notice["deadline"],
                                 reason=notice["reason"], receipt=notice["receipt"])

    for key, record in entries(db, "quality:"):
        item = get_item(db, int(key))
        if not item or not matches(item, record) or item.get("closedAt") != record["closedAt"] or protected(db, item):
            continue
        if digest(submitted(item)) != record["submission"]:
            review[key] = dict(version=fingerprint(item, True), reason=record["reason"], label=closure_label(record), **evidence(item))
    return dict(warnings=warnings, reassess=review)


def require_deadline(db, item, token):
    import inbox as core
    notice = core.kv_get(db, f"qualityWarning:{item['number']}")
    if (not notice or notice["token"] != token or not core.needs_quality_check(db, item)
            or warning_state(db, item, notice) != "due"):
        raise ValueError("Expected a verified 24-hour warning and reviewed current submission")


def check_unreproduced(db, item, action):
    import inbox as core
    n = item["number"]
    record = action["quality"]
    passed = core.kv_get(db, f"qualityPass:{n}", {})
    if (core.kv_get(db, f"qualityWarning:{n}") or core.kv_get(db, f"quality:{n}")
            or record["submission"] != core.digest(submitted(item))
            or confirmed(passed)
            or any(l["name"].casefold() in LABELS | {"fixed in next release"} for l in item["labels"])):
        raise ValueError("Conflicting closure or changed report")
    if action["op"] == "quality-tag":
        if not policy.directed(n, "quality-tag") or item["state"] != "CLOSED":
            raise ValueError("Backfill requires a directed manual request")
        core.require_explanation(item, action["explanation"])
        verify_closure(item, record)
        return
    if policy.directed(n, "close"):
        return
    if passed.get("logsVerified") is not True:
        raise ValueError("Verify Bug logs before automatic closure")
    test = core.kv_get(db, f"uiResult:{n}", {})
    if (policy.trigger() not in ("scheduled", "webhook") or record["safeToClose"] is not True
            or not eligible(item, None) or any(l["name"].casefold() == "p0" for l in item["labels"])
            or test.get("channel") != "stable" or test.get("outcome") != "verified" or test.get("attempt") != "not-reproduced"
            or test.get("submission") != record["submission"] or test != record["test"]):
        raise ValueError("Automatic closure requires a current, low-risk reproduction result")
    latest = core.api(f"repos/{core.REPO}/releases/latest")["tag_name"]
    if not version(record["reportedVersion"]) < version(test["testedVersion"]) == version(latest):
        raise ValueError("Only historical reports tested on the latest stable release qualify")


def verified_author(item):
    import inbox as core
    remote = core.api(f"repos/{core.REPO}/issues/{item['number']}")
    if remote["user"]["login"] != item["author"]["login"] or remote["state"] != item["state"].lower():
        raise ValueError("Issue author or state changed")
    return remote["user"]["id"]


def unreproduced_action(db, item, entry):
    import inbox as core
    n = item["number"]
    test = core.kv_get(db, f"uiResult:{n}") or {}
    if entry["op"] == "quality-close" and not policy.directed(n, "close"):
        # Reuse the exact verified test, never infer success from an empty queue.
        entry = dict(entry)
        entry.setdefault("attempt", test.get("attempt"))
        entry.setdefault("reviewed", test.get("outcome") == "verified")
        entry.setdefault("evidence", test.get("reason"))
    if (not is_bug(item) or entry.get("reviewed") is not True or entry.get("attempt") != "not-reproduced"
            or not entry.get("evidence", "").strip() or confirmed(entry)):
        raise ValueError("Review the Bug and provide actual reproduction evidence")
    tag = entry["op"] == "quality-tag"
    if tag and (not policy.directed(n, "quality-tag") or item.get("stateReason") != "NOT_PLANNED"
                or not item.get("closedAt") or any(l["name"].casefold() == WAITING for l in item["labels"])):
        raise ValueError("Only explicitly requested not-planned closures can be tagged")
    user = verified_author(item)
    record = dict(label=UNREPRODUCED, userId=user, reason="实测未复现",
                  submission=core.digest(submitted(item)), bug=True, attempt=entry["attempt"], evidence=entry["evidence"])
    if tag:
        record["closedAt"] = item["closedAt"]
        return dict(quality=record, explanation=entry["explanation"])
    if not entry.get("comment", "").strip():
        raise ValueError("Explain the test environment, result and next step")
    record.update(reportedVersion=entry.get("reportedVersion"), safeToClose=entry.get("safeToClose"),
                  test=test)
    return dict(op="close", state_reason="not_planned", comment=entry["comment"].strip(), quality=record)


def prepare(db, item, entry):
    import inbox as core
    n = item["number"]
    key = f"quality:{n}"
    core.guard(db, item, entry, operation="close" if entry["op"] == "quality-close" else None)
    if item["kind"] != "issue" or core.ui_blocked(db, item):
        raise ValueError("Expected an Issue outside the UI queue")
    record = core.kv_get(db, key)
    if entry["op"] == "quality-tag" or (entry["op"] == "quality-close" and entry.get("problem") == "unreproduced"):
        return unreproduced_action(db, item, entry)
    if entry["op"] == "quality-reopen":
        if (not record or not matches(item, record) or entry.get("complete") is not True
                or not (entry.get("evidence") or "").strip()
                or (core.digest(submitted(item)) == record["submission"] and not confirmed(entry))
                or ((record["bug"] or is_bug(item)) and not sufficient(entry))):
            raise ValueError("Reopening requires verified new evidence for this quality closure")
        verify_closure(item, record)
        return dict(closure=record, **assessment(entry))
    if (not core.needs_quality_check(db, item) or record
            or entry.get("reviewed") is not True or entry.get("problem") not in ("logs", "missing", "description")):
        raise ValueError("Review the report and its attachments first")
    reason = entry.get("reason", "")
    notice = core.kv_get(db, f"qualityWarning:{n}")
    bug = is_bug(item) or entry["problem"] == "logs" or bool(notice and notice["bug"])
    if bug and (entry["problem"] != "logs" or entry.get("logsVerified") is not False
                or entry.get("attempt") not in ("not-reproduced", "insufficient-context")
                or not (entry.get("evidence") or "").strip() or confirmed(entry)):
        raise ValueError("Review context and confirm missing logs and an inconclusive investigation")
    warning = entry["op"] == "quality-warn"
    comment = explanation(item, entry, warning)
    if warning:
        if notice:
            raise ValueError("Already warned; reassess without resetting the deadline")
        return dict(op="comment", value=comment, warning=dict(reason=reason, bug=bug, attempt=entry.get("attempt"),
                    evidence=entry.get("evidence"),
                    submission=core.digest(submitted(item))))
    token = notice and notice["token"]
    require_deadline(db, item, token)
    user = verified_author(item)
    return dict(op="close", state_reason="not_planned", comment=comment, warningToken=token,
                quality=dict(userId=user, reason=reason, submission=core.digest(submitted(item)),
                             bug=bug, attempt=entry.get("attempt"), evidence=entry.get("evidence")))


def verify_closure(item, record):
    import inbox as core
    remote = core.api(f"repos/{core.REPO}/issues/{item['number']}")
    if (remote["user"]["id"] != record["userId"] or not remote.get("closed_at")
            or remote["closed_at"] != record["closedAt"] or remote["state_reason"] != "not_planned"):
        raise ValueError("Closure changed; review manually")


def record_transition(db, rec, live):
    import inbox as core
    action = rec["action"]
    num = action["number"]
    if action.get("warning"):
        receipt = core._observed_comment(live, action["token"], action)
        if not receipt or (rec.get("receipt") and rec["receipt"] != receipt):
            raise ValueError("Unconfirmed quality warning")
        comment = next(c for c in live["comments"] if c["url"] == receipt)
        sent = datetime.fromisoformat(comment["createdAt"].replace("Z", "+00:00")).timestamp()
        core.kv_put(db, f"qualityWarning:{num}", dict(action["warning"], token=action["token"],
                                               receipt=receipt, deadline=sent + 86400))
    elif action.get("quality") or action["op"] == "quality-reopen":
        if not core.observed(live, action)["matched"]:
            raise ValueError("Unconfirmed quality transition")
        if action.get("quality"):
            if action["op"] == "quality-tag":
                rec["closedAt"] = action["quality"]["closedAt"]
            if not rec.get("closedAt") or live.get("closedAt") != rec["closedAt"]:
                raise ValueError("Missing quality closure receipt; reconcile manually")
            db.execute("DELETE FROM kv WHERE key=?", (f"qualityWarning:{num}",))
            core.kv_put(db, f"quality:{num}", dict(action["quality"], closedAt=rec["closedAt"]))
        else:
            core.kv_put(db, f"qualityPass:{num}", assessment(action))
            db.execute("DELETE FROM kv WHERE key=?", (f"quality:{num}",))
    else:
        return
    core._upsert_item(db, live, fetched=True)


def review(db, item, req):
    import inbox as core
    n = item["number"]
    core.guard(db, item, req)
    notice = core.kv_get(db, f"qualityWarning:{n}")
    if (not core.needs_quality_check(db, item) or req.get("version") != core.fingerprint(item, True)
            or not req.get("evidence", "").strip()):
        raise ValueError("Review current evidence before updating quality")
    if req["op"] == "quality-incomplete":
        if not notice or warning_state(db, item, notice) != "reassess":
            raise ValueError("No new submission to reassess")
        notice["submission"] = core.digest(submitted(item))
        core.kv_put(db, f"qualityWarning:{n}", notice)
        return n
    corrected = notice and not is_bug(item) and req.get("reclassified") is True
    if not corrected and (is_bug(item) or (notice and notice["bug"])) and not sufficient(req):
        raise ValueError("Review current evidence and verify Bug logs or confirm the problem first")
    db.execute("DELETE FROM kv WHERE key=?", (f"qualityWarning:{n}",))
    core.kv_put(db, f"qualityPass:{n}", assessment(req))
    return n


def validate(db, item, action):
    import inbox as core
    if (action.get("warning") or action.get("quality")) and (core.ui_blocked(db, item) or item["number"] in core.active_tasks(db)):
        raise ValueError("Finish verification and reconcile the UI queue first")
    assessment = action.get("warning") or action.get("quality")
    if assessment and (assessment.get("bug") or is_bug(item)) and (
            assessment.get("attempt") not in ("not-reproduced", "insufficient-context")
            or not (assessment.get("evidence") or "").strip()):
        raise ValueError("Preview again with the current Bug investigation")
    if assessment and closure_label(assessment) == UNREPRODUCED:
        check_unreproduced(db, item, action)
    elif action.get("quality"):
        require_deadline(db, item, action.get("warningToken"))
    elif (action["op"] == "close" and action.get("state_reason") == "not_planned"
          and core.kv_get(db, f"qualityWarning:{item['number']}")):
        raise ValueError("Use quality-close for a pending quality warning")
    elif action.get("warning") and (not core.needs_quality_check(db, item)
                                    or core.kv_get(db, f"qualityWarning:{item['number']}")):
        raise ValueError("Quality warning already handled")

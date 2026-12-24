"""Quality checks on open reports. Only confirmed, reversible closures count."""
from datetime import datetime
import re
import time

LABEL = "low quality"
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


def explanation(item, reason, logs_missing, warning):
    reason = reason.strip()
    if not reason or len(reason) > 200 or "\n" in reason or "@" in reason:
        raise ValueError("Provide one short, concrete explanation without mentions")
    logs = ("请复现后从菜单栏 Easydict 图标 → 帮助 → 导出日志，检查隐私后附上运行日志 ZIP。"
            if logs_missing else "")
    intro = f"@{item['author']['login']} {reason} {logs}"
    if warning:
        return (intro + "请在本条提醒发出后 24 小时内编辑原帖或回复补充。"
                "届时如仍缺少必要信息，将标记为低质量反馈并暂时关闭此帖。")
    return (intro + "提醒已满 24 小时，仍缺少必要信息，将标记为低质量反馈并暂时关闭此帖。"
            "可直接在原帖补充，核实补齐后会重新打开此帖、移除标签并撤销本次记录。")


def warning_state(db, item, notice):
    from inbox import ISSUE, _verified_explanation, digest
    if not _verified_explanation(db, item, notice["token"]):
        return "checkReceipt"
    if digest(submitted(item)) != notice["submission"]:
        return "reassess"
    if {l["name"].casefold() for l in item["labels"]} & ISSUE != {WAITING}:
        return "checkLabel"
    return "due" if time.time() >= notice["deadline"] else "waiting"


def active(item):
    return (item["state"] == "CLOSED" and item.get("stateReason") == "NOT_PLANNED"
            and any(l["name"].lower() == LABEL for l in item["labels"]))


def status(db):
    from workflow import entries
    from inbox import get_item, kv_get, digest, protected, fingerprint

    review, authors, alerts, warnings = {}, {}, {}, {}
    for key, notice in entries(db, "qualityWarning:"):
        item = get_item(db, int(key))
        if item and item["state"] == "OPEN" and not protected(db, item):
            warnings[key] = dict(state=warning_state(db, item, notice), deadline=notice["deadline"],
                                 reason=notice["reason"], receipt=notice["receipt"])

    for key, record in entries(db, "quality:"):
        item = get_item(db, int(key))
        if not item or not active(item) or item.get("closedAt") != record["closedAt"] or protected(db, item):
            continue
        uid = str(record["userId"])
        authors.setdefault(uid, []).append(dict(number=int(key), url=item["url"], reason=record["reason"],
                                               login=(item.get("author") or {}).get("login")))
        if digest(submitted(item)) != record["submission"]:
            review[key] = dict(version=fingerprint(item, True), reason=record["reason"], **evidence(item))
    for uid, reports in authors.items():
        ids = sorted(r["number"] for r in reports)
        if len(ids) >= 3 and set(ids).difference(kv_get(db, "qualityAlert:" + uid, [])):
            alerts[uid] = dict(numbers=ids, reports=reports)
    return dict(warnings=warnings, reassess=review, alerts=alerts)

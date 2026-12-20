"""Quality checks on new reports. Only confirmed, reversible closures count."""
from datetime import datetime
import re

LABEL = "low quality"


def submitted(item):
    author = (item.get("author") or {}).get("login")
    return [item.get("body") or ""] + [
        c.get("body") or "" for c in item.get("comments", [])
        if author and (c.get("author") or {}).get("login") == author
    ]


def evidence(item):
    # A link is a candidate, never proof of the contents of a ZIP.
    text = "\n".join(submitted(item))
    return dict(bug=any(l["name"].lower() == "bug" for l in item["labels"])
                or bool(re.search(r"(?im)^### (?:运行日志|Runtime log)", item.get("body") or "")),
                zipCandidate=bool(re.search(r"(?i)https://[^\s)<>]+\.zip(?:[?#\s)<>]|$)", text)))


def new_report(item, since):
    author = item.get("author") or {}
    return (since and item["kind"] == "issue" and item["state"] == "OPEN"
            and author.get("__typename") == "User" and author.get("login") != "tisfeng"
            and datetime.fromisoformat(item["createdAt"].replace("Z", "+00:00")) >= datetime.fromisoformat(since))


def explanation(item, reason, bug):
    reason = reason.strip()
    if not reason or len(reason) > 200 or "\n" in reason or "@" in reason:
        raise ValueError("Provide one short, concrete explanation without mentions")
    logs = ("请复现后从菜单栏 Easydict 图标 → 帮助 → 导出日志，检查隐私后附上运行日志 ZIP。"
            if bug else "")
    return (f"@{item['author']['login']} {reason} 因缺少有效信息，将标记为低质量反馈并暂时关闭此帖。"
            f"{logs}请直接编辑原帖或在下方补充缺项。核实补齐后会重新打开此帖、移除标签并撤销本次记录。")


def active(item):
    return (item["state"] == "CLOSED" and item.get("stateReason") == "NOT_PLANNED"
            and any(l["name"].lower() == LABEL for l in item["labels"]))


def status(db):
    from workflow import entries
    from inbox import get_item, kv_get, digest, protected, fingerprint

    review, authors, alerts = {}, {}, {}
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
    return dict(reassess=review, alerts=alerts)

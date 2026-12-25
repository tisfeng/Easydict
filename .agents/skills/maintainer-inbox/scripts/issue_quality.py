"""Review missing information and track reversible closures per Issue."""
from datetime import datetime
import re
import time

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
        if not item or not active(item) or not matches(item, record) or item.get("closedAt") != record["closedAt"] or protected(db, item):
            continue
        if digest(submitted(item)) != record["submission"]:
            review[key] = dict(version=fingerprint(item, True), reason=record["reason"], label=closure_label(record), **evidence(item))
    return dict(warnings=warnings, reassess=review)

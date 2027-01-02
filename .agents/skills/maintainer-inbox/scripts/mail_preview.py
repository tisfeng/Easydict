"""Read-only Gmail reconciliation. Never enter the write-capable flow dispatcher."""
import json
import re
import sqlite3
import sys
from datetime import datetime

import inbox
from mail_evidence import Notifications


def decision(db, msg, verifier):
    target = inbox.mail_target(msg)
    if msg["is_read"] is not False or "UNREAD" not in msg["labels"]:
        return "keep", "已读或标签不一致"
    if "STARRED" in msg["labels"]:
        return "keep", "已加星标"
    record = inbox.kv_get(db, "gmail:" + msg["id"], {})
    if record.get("status") in ("read", "keep"):
        return "keep", "曾确认已读或明确要求保留"
    if not target or not verifier:
        return "keep", "无法核对原帖或需单独核实 CI"
    item = verifier.item
    number, kind, reply = target
    if (item["kind"] != kind or item["number"] != number or record.get("number", number) != number
            or inbox.mail_blocked(db, item)):
        return "keep", "帖子受保护或关联不一致"
    path = "issues" if kind == "issue" else "pull"
    header = re.fullmatch(rf"<{inbox.REPO}/{path}/{number}(/[^@]+)?@github\.com>", msg["message_id"])
    if (not header or bool(header[1]) != reply
            or not any(u.split("#")[0] == item["url"] or u.startswith(item["url"] + "/")
                       for u in msg["links"])):
        return "keep", "邮件标识与原帖链接不符"
    if record.get("status") == "processed":
        return "review", "待确认 Gmail 回执"
    terminal = item.get("mergedAt") if item["state"] == "MERGED" else item.get("closedAt")
    if item["state"] in ("MERGED", "CLOSED") and not terminal:
        return "keep", "缺少结帖时间"
    if terminal and datetime.fromisoformat(msg["email_ts"]) > datetime.fromisoformat(terminal):
        # A verified translation can arrive after closure. Never include later feedback.
        reason = verifier.translation(msg)
        if not reason:
            return "keep", "结帖后收到的消息"
    elif terminal and not reply and not any(not t["isResolved"] for t in item.get("reviewThreads", [])):
        reason = "合并前的原始投稿" if item["state"] == "MERGED" else "关帖前的原始反馈"
    else:
        reason = verifier.check(msg)
    if record.get("status") == "manual":
        if reason or terminal:
            return "review", "复核原待决理由，" + (reason or "帖子已结束")
        return "keep", "人工待决"
    if reason:
        return "candidate", reason
    if terminal:
        return "review", "帖子已结束，需核对具体评论或审查意见"
    return "keep", "尚无充分处理证据"


def preview(db, messages, items):
    verifiers = {n: Notifications(item) for n, item in items.items()}
    for msg in messages:
        target = inbox.mail_target(msg)
        number = target[0] if target else None
        status, reason = decision(db, msg, verifiers.get(number))
        yield dict(id=msg["id"], number=number, status=status, reason=reason)


def main():
    request = json.load(sys.stdin)
    messages = request["messages"]
    if request["account"] != "Primary" or request["complete"] is not True or not isinstance(messages, list):
        raise ValueError("Expected a complete Primary Gmail search")
    ids = {m["id"] for m in messages}
    if len(ids) != len(messages) or not all(isinstance(mid, str) and mid.strip() for mid in ids):
        raise ValueError("Missing or duplicate Gmail message ID")
    numbers = sorted({t[0] for m in messages if (t := inbox.mail_target(m))})
    items, _ = inbox.fetch_many(numbers)
    path = inbox.ROOT / "inbox.sqlite3"
    with sqlite3.connect(path.as_uri() + "?mode=ro", uri=True) as db:
        result = list(preview(db, messages, items))
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()

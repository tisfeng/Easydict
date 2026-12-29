"""Narrow exceptions to open-only inbox comments for release and new PR follow-up."""
import argparse
from contextlib import closing, contextmanager
import fcntl
import json
import os
import re
import sqlite3
import sys

import comment_bot
import inbox
import policy
from issue_refs import extract_text_references


@contextmanager
def locked():
    # Same lock as preview/apply. A missing ledger cannot establish manual holds.
    with (inbox.ROOT / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if inbox.api("user")["login"] != "tisfeng":
            raise ValueError("Expected maintainer account")
        path = (inbox.ROOT / "inbox.sqlite3").as_uri()
        with closing(sqlite3.connect(path + "?mode=rw", uri=True)) as db:
            yield db


class Protected(ValueError):
    """A maintainer explicitly excluded this thread from automation."""


class ThreadNeedsUI(ValueError):
    """Only this manual thread lacks evidence. Other decisions remain independent."""


def checked(db, kind, number, operation="comment", *, decision=None):
    item = next(inbox.fetch(kind, inbox._parse_positive_number(number)))
    require_allowed(db, item, operation, decision)
    return item


def require_allowed(db, item, operation, decision=None):
    number = item["number"]
    row = db.execute("SELECT inflight_token FROM items WHERE number=?", (number,)).fetchone()
    # A shipped-version notice makes no claim about UI verification.
    merged_notice = operation == "release-comment" and item["kind"] == "pullRequest" and item["state"] == "MERGED"
    ui = None if merged_notice else policy.ui_reason(operation, inbox.ui_blocked(db, item), decision or {})
    reason = inbox.restriction(db, item, operation, ui=ui, inflight=bool(row and row[0]))
    if reason in ("manual review", "no bot/manualHold"):
        if any(label["name"].casefold() == "no bot" for label in item["labels"]):
            inbox.kv_put(db, f"manualHold:{number}", "label")
            db.commit()
        raise Protected("Manual-only thread: " + reason)
    if reason:
        if operation == "threads" and reason == ui and policy.manual_trigger():
            raise ThreadNeedsUI(reason)
        raise ValueError(f"{item['url']} paused: {reason}")


def checkpoint(db, key, number, status, url=None, *, item=None):
    if status == "verified" and inbox.kv_get(db, "outreach:" + key, {}).get("status") != "verified":
        inbox.queue_mail_review(db, number, "reply", item=item)
    inbox.kv_put(db, "outreach:" + key, dict(key=key, number=number, status=status,
                                            at=inbox.now_iso(), url=url))
    db.commit()


def send(db, item, body, marker):
    number = item["number"]
    key = marker.strip()
    for note in item["comments"]:
        if inbox._sender(note) == comment_bot.SLUG and note["body"].rstrip().endswith(key):
            url = note["url"]
            cid = int(url.split("#issuecomment-")[-1])
            checkpoint(db, key, number, "verified", url, item=item)
            return dict(id=cid, url=url, author=comment_bot.SLUG)
    if inbox.kv_get(db, "outreach:" + key):
        raise ValueError("Missing or uncertain receipt; reconcile before retrying")
    if not body.rstrip().endswith(key) or inbox.OWNER_MENTION.search(body):
        raise ValueError("Missing marker or unauthorized owner mention")
    token = comment_bot.installation_token(inbox.api, inbox.ROOT, item["kind"])
    path = f"repos/{inbox.REPO}/issues/{number}"
    text = inbox.discussion_body(db, item, body)
    checkpoint(db, key, number, "pending")
    try:
        url = comment_bot.post(inbox.api, path, text, token)
    except inbox.ApiError as exc:
        if inbox._is_definite_rejection(exc):
            db.execute("DELETE FROM kv WHERE key=?", ("outreach:" + key,))
            db.commit()
        raise
    cid = int(url.split("#issuecomment-")[-1])
    result = inbox.api(f"repos/{inbox.REPO}/issues/comments/{cid}")
    if (result["id"] != cid or result["html_url"] != url or result["issue_url"] != "https://api.github.com/" + path
            or result["user"]["type"] != "Bot" or result["user"]["login"] != comment_bot.SLUG + "[bot]"
            or result["body"].strip() != text.strip()):
        raise ValueError("Unverified comment. Reconcile before retrying.")
    checkpoint(db, key, number, "verified", url, item=item)
    return dict(id=cid, url=url, author=comment_bot.SLUG)


def reconcile(db, marker, number, url):
    prior = inbox.kv_get(db, "outreach:" + marker)
    if prior and prior["status"] == "pending":
        checkpoint(db, marker, number, "verified", url)


def release_notice(repo, number, body, marker, kind):
    if repo != inbox.REPO:
        raise ValueError("Unexpected repository")
    with locked() as db, policy.audit(db, "release-comment", number=number):
        item = checked(db, kind, number, "release-comment")
        if kind == "pullRequest" and item["state"] != "MERGED":
            raise ValueError("PR is not merged")
        return send(db, item, body, marker)


def close_released(repo, number, receipt, transition, require_label, verify, version):
    """Only the release executor calls this after verifying the release decision."""
    if repo != inbox.REPO or not receipt:
        raise ValueError("Invalid release closure")
    with locked() as db, policy.audit(db, "release-close", number=number):
        verify()
        item = checked(db, "issue", number, "close")
        premature = transition() is True
        decision = inbox.kv_get(db, f"direction:{number}", {})
        if decision.get("releaseVersion") != version:
            raise ValueError("Assess current feedback for this release before closing")
        if (item["state"] != "OPEN" or (item.get("stateReason") == "REOPENED") != premature
                or (require_label or premature) and not any(l["name"] == "fixed in next release" for l in item["labels"])
                or not any(c["url"] == receipt and inbox._sender(c) for c in item["comments"])):
            raise ValueError("Release state or notification changed")
        inbox.api(f"repos/{repo}/issues/{number}", {"state": "closed", "state_reason": "completed"}, "PATCH")


def linked(db, req):
    issue = checked(db, "issue", req["issue"])
    pr = next(inbox.fetch("pullRequest", inbox._parse_positive_number(req["pr"])))
    if inbox.pause_reason(db, pr, manual=True):
        raise ValueError("Review human feedback on the source PR first")
    if (pr["state"] != "OPEN" or inbox.protected(db, pr) or pr["headRefOid"] != req["head"]
            or not re.search(re.escape(pr["url"]) + r"(?![\w/])", req["body"])
            or not any(ref["kind"] == "linked_issue" and ref["issue_number"] == issue["number"]
                       for ref in extract_text_references(pr["body"], inbox.REPO, "pr_body"))):
        raise ValueError("Verify new PR, direct link and current head")
    marker = f"<!-- easydict-linked-pr:{pr['number']}:issue:{issue['number']} -->"
    for note in issue["comments"]:
        if inbox._sender(note) and note["body"].rstrip().endswith(marker):
            reconcile(db, marker, issue["number"], note["url"])
            return dict(reused=note["url"])
    if inbox.OWNER_MENTION.search(req["body"]) or "<!--" in req["body"]:
        raise ValueError("Invalid linked PR notice")
    body = req["body"].strip() + "\n\n" + marker
    preview = dict(sender=comment_bot.SLUG, issue=issue["url"], pr=pr["url"],
                   body=inbox.discussion_body(db, issue, body),
                   version=inbox.fingerprint(issue, True), source=inbox.fingerprint(pr, True))
    token = inbox.digest(preview)
    if "approved" not in req:
        return dict(preview, token=token)
    if req["approved"] != token:
        raise ValueError("Stale preview")
    return send(db, issue, body, marker)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["linked"])
    parser.parse_args()
    if os.getenv("EASYDICT_MAINTENANCE") == "1":
        raise SystemExit("Manual new-PR follow-up only")
    with locked() as connection, policy.audit(connection, "linked"):
        print(inbox.encode(linked(connection, json.load(sys.stdin))))

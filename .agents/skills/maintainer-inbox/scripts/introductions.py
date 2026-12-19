"""Repair a missing disclosure on the first existing Easydict Bot discussion comment."""
import argparse
import os

import comment_bot
import inbox
import outreach


def target(item):
    if item["state"] != "OPEN":
        return None
    note = inbox.missing_intro(item)
    if note is None:
        return None
    url = note["url"]
    cid = int(url.split("#issuecomment-")[-1])
    if url != f"{item['url']}#issuecomment-{cid}" or not note["body"].strip():
        raise ValueError("Invalid discussion comment")
    return dict(number=item["number"], url=url, id=cid, sender=comment_bot.SLUG,
                before=note["body"], after=inbox.coord.INTRO + note["body"], updated=note["updatedAt"])


def verify(note, plan, field):
    if (note["id"] != plan["id"] or note["html_url"] != plan["url"]
            or note["issue_url"] != f"https://api.github.com/repos/{inbox.REPO}/issues/{plan['number']}"
            or note["user"]["type"] != "Bot" or note["user"]["login"] != comment_bot.SLUG + "[bot]"
            or note["body"] != plan[field] or (field == "before" and note["updated_at"] != plan["updated"])):
        raise ValueError("Comment author, target or content changed")


def repair(db, number, approved):
    item = inbox.get_item(db, number)
    if not item:
        raise ValueError("Sync item first")
    kind = item["kind"]
    token = comment_bot.installation_token(inbox.api, inbox.ROOT, kind) if approved else None
    item = next(inbox.fetch(kind, number))
    inbox._upsert_item(db, item, fetched=True)
    db.commit()
    inbox.guard(db, item, {"op": "intro"})
    if db.execute("SELECT inflight_token FROM items WHERE number=?", (number,)).fetchone()[0]:
        raise ValueError("Reconcile existing action first")
    key = f"intro:{number}"
    prior = inbox.kv_get(db, "outreach:" + key)
    if prior and prior["status"] == "pending":
        for c in item["comments"]:
            if (c["url"] == prior["url"] and inbox._sender(c) == comment_bot.SLUG
                    and inbox.digest(c["body"]) == prior.get("expected")):
                outreach.reconcile(db, key, number, prior["url"])
                return dict(number=number, status="verified", url=prior["url"])
        raise ValueError("Reconcile uncertain edit first")
    plan = target(item)
    if not plan:
        return dict(number=number, status="skip")
    digest = inbox.digest(plan)
    if not approved:
        return dict(plan, token=digest)
    if approved != digest or not token:
        raise ValueError("Stale introduction preview or missing Bot credential")
    path = f"repos/{inbox.REPO}/issues/comments/{plan['id']}"
    verify(inbox.api(path), plan, "before")
    inbox.kv_put(db, "outreach:" + key, dict(key=key, number=number, status="pending",
                                            at=inbox.now_iso(), url=plan["url"], expected=inbox.digest(plan["after"])))
    db.commit()
    inbox.api(path, {"body": plan["after"]}, "PATCH", bearer=token)
    verify(inbox.api(path), plan, "after")
    current = next(inbox.fetch(kind, number))
    if not any(c["url"] == plan["url"] and c["body"] == plan["after"]
               and inbox._sender(c) == comment_bot.SLUG for c in current["comments"]):
        raise ValueError("Reconcile edited comment before retry")
    inbox._upsert_item(db, current, fetched=True)
    outreach.checkpoint(db, key, number, "verified", plan["url"])
    return dict(number=number, status="verified", url=plan["url"])


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("number", type=int)
    parser.add_argument("--approved")
    args = parser.parse_args()
    with outreach.locked() as db:
        print(inbox.encode(repair(db, args.number, args.approved)))

"""Reply to and resolve verified Easydict review threads as easydict-bot."""
import argparse
import json
from pathlib import Path
import sys

import comment_bot
import inbox
import outreach
import policy

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "review-pr/scripts"))
import pr_review_api as review
sys.path.pop(0)


def bot_graphql(token, query, **variables):
    if not token:
        raise ValueError("Missing Bot token")
    result = inbox.api("graphql", {"query": query, "variables": variables}, bearer=token)
    if result.get("errors"):
        raise ValueError("Bot request failed; reconcile before retry: " + str(result["errors"]))
    return result["data"]


def resolved_by_bot(thread):
    # GitHub exposes resolvedBy as User ("slug[bot]"), unlike comment.author (Bot).
    return thread["isResolved"] and (thread.get("resolvedBy") or {}).get("login") == comment_bot.SLUG + "[bot]"


def snapshot(number, thread_id, head, token):
    data = bot_graphql(token, """
      query($number:Int!, $id:ID!) {
        viewer { login }
        repository(owner:"tisfeng", name:"Easydict") { pullRequest(number:$number) { id headRefOid state } }
        node(id:$id) { ... on PullRequestReviewThread {
          id isResolved resolvedBy { login } pullRequest { id }
          comments(last:22) { totalCount nodes { id url state body updatedAt author { login __typename } } }
        } }
      }""", number=number, id=thread_id)
    if data["viewer"]["login"] != comment_bot.SLUG + "[bot]":
        raise ValueError("Expected Easydict Bot")
    pr = data["repository"]["pullRequest"]
    thread = data["node"]
    if (not pr or pr["headRefOid"] != head or pr["state"] != "OPEN" or not thread
            or thread["id"] != thread_id or thread["pullRequest"]["id"] != pr["id"]):
        raise policy.Blocked("Review target changed")
    return thread


def evaluate(thread, decision):
    if thread["isResolved"]:
        return "already_resolved"
    return reply_action(thread, decision)


def reply_index(comments):
    # Only ignore a translation of our own immediately preceding reply.
    if len(comments) >= 2 and inbox.coord.bot(comments[-1], "github-actions"):
        source = comments[-2]
        cid = source.get("url", "").partition("#discussion_r")[2]
        if (inbox._sender(source) == comment_bot.SLUG and cid.isdigit()
                and comments[-1]["body"].startswith(f"<!-- issues-translate-action:review-comment:{cid} -->")):
            return -2
    return -1


def reply_action(thread, decision):
    comments = thread["comments"]["nodes"]
    total = thread["comments"]["totalCount"]
    index = reply_index(comments)
    last = comments[index]
    same = (last["state"] == "SUBMITTED" and inbox._sender(last) == comment_bot.SLUG
            and last["body"] == decision["reply_body"])
    expected = decision["expected_thread_fp"]
    if review.thread_state_fingerprint(comments, total) == expected:
        return "reuse" if same else "reply"
    if same:
        # The plan may predate the reply or just its automatic translation.
        for offset in range(index, 0):
            if review.thread_state_fingerprint(comments[:offset], total + offset) == expected:
                return "reuse"
    raise policy.Blocked("Review thread changed")


def validate_plan(plan, resolve):
    if resolve:
        review.validate_plan(plan)
        return
    # Progress replies never enter the shared resolver's fixed/not_applicable plan.
    seen = set()
    for decision in plan["decisions"]:
        if decision.get("assessment") not in ("partial", "pending_verification", "open"):
            raise ValueError("Expected an open thread assessment")
        for field in ("thread_id", "expected_thread_fp", "evidence", "permalink", "reply_body", "evidence_head"):
            if not isinstance(decision.get(field), str) or not decision[field].strip():
                raise ValueError("Missing decision field: " + field)
        if decision["evidence_head"] != plan["headRefOid"] or decision["thread_id"] in seen:
            raise ValueError("Stale or duplicate progress decision")
        seen.add(decision["thread_id"])


def apply(db, number, head, decision, *, resolve):
    tid, body = decision["thread_id"], decision["reply_body"]
    if inbox.OWNER_MENTION.search(body):
        raise ValueError("Owner mentions require a separate decision")
    token = comment_bot.installation_token(inbox.api, inbox.ROOT, "pullRequest")
    thread = snapshot(number, tid, head, token)
    action = evaluate(thread, decision)
    key = f"review:{number}:{tid}:{head}:{decision['expected_thread_fp']}"
    if action == "already_resolved":
        prior = inbox.kv_get(db, "outreach:" + key)
        if prior and prior["status"] == "pending":
            comments = thread["comments"]["nodes"]
            url = comments[reply_index(comments)]["url"]
            if not resolved_by_bot(thread) or prior["url"] != url or reply_action(thread, decision) != "reuse":
                raise policy.Blocked("Reconcile resolved thread manually")
            outreach.reconcile(db, key, number, url)
        return dict(thread=tid, status=action)
    if action == "reply" and inbox.kv_get(db, "outreach:" + key):
        raise policy.Blocked("Reconcile earlier reply first")
    # GitHub can report viewerCanResolve=false for an authorized installation.
    # Check the required grant before posting, then verify the actual resolver.
    resolver = comment_bot.resolution_token(inbox.api, inbox.ROOT) if resolve else None
    if resolve and not resolver:
        raise ValueError("Missing Bot resolution token")
    posted = None
    if action == "reply":
        outreach.checked(db, "pullRequest", number, "threads", decision=decision)
        if evaluate(snapshot(number, tid, head, token), decision) != "reply":
            raise policy.Blocked("Review thread changed before reply")
        outreach.checkpoint(db, key, number, "pending")
        result = bot_graphql(token, """
          mutation($id:ID!, $body:String!) {
            addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$id,body:$body}) {
              comment { id }
            }
          }""", id=tid, body=body)
        posted = result["addPullRequestReviewThreadReply"]["comment"]["id"]
    outreach.checked(db, "pullRequest", number, "threads", decision=decision)
    current = snapshot(number, tid, head, token)
    comments = current["comments"]["nodes"]
    last = comments[reply_index(comments)]
    if evaluate(current, decision) != "reuse" or (posted and last["id"] != posted):
        raise policy.Blocked("Cannot verify current reply")
    if not resolve:
        outreach.checkpoint(db, key, number, "verified", last["url"])
        return dict(thread=tid, status="replied" if posted else "reused", reply=last["url"])
    outreach.checkpoint(db, key, number, "pending", last["url"])
    result = bot_graphql(resolver, """
      mutation($id:ID!) {
        resolveReviewThread(input:{threadId:$id}) {
          thread { id isResolved resolvedBy { login } }
        }
      }""", id=tid)
    receipt = result["resolveReviewThread"]["thread"]
    if receipt["id"] != tid or not resolved_by_bot(receipt):
        raise policy.Blocked("Unverified Bot resolution")
    final = snapshot(number, tid, head, token)
    if not resolved_by_bot(final) or reply_action(final, decision) != "reuse":
        raise policy.Blocked("Reconcile thread resolution")
    outreach.checkpoint(db, key, number, "verified", last["url"])
    return dict(thread=tid, status="resolved", reply=last["url"])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--plan", type=Path, required=True)
    parser.add_argument("--allow-reply", action="store_true", required=True)
    parser.add_argument("--allow-resolve", action="store_true")
    args = parser.parse_args()
    plan = json.loads(args.plan.read_text())
    if plan["repo"] != inbox.REPO:
        raise SystemExit("Only for Easydict review threads")
    validate_plan(plan, args.allow_resolve)
    number = inbox._parse_positive_number(plan["number"])
    for decision in plan["decisions"]:
        with outreach.locked() as db, policy.audit(db, "threads", number=number, head=plan["headRefOid"],
                                                   reviewThread=decision["thread_id"]) as log:
            try:
                outreach.checked(db, "pullRequest", number, "threads", decision=decision)
            except outreach.ThreadNeedsUI as exc:
                result = dict(thread=decision["thread_id"], status="deferred", reason=str(exc))
                log.update(reason=str(exc), automationOnly=False)
            else:
                result = apply(db, number, plan["headRefOid"], decision, resolve=args.allow_resolve)
            log.update(result=result["status"], receipt=result.get("reply"))
            print(inbox.encode(result), flush=True)


if __name__ == "__main__":
    main()

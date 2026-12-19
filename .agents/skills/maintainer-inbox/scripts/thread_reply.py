"""Manual review-pr only. Bot replies, existing reviewer resolves verified threads."""
import argparse
import json
import os
from pathlib import Path
import sys

import comment_bot
import inbox
import outreach

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "review-pr/scripts"))
import pr_review_api as review
sys.path.pop(0)


def snapshot(number, thread_id, head):
    data = review.graphql("""
      query($number:Int!, $id:ID!) {
        viewer { login }
        repository(owner:"tisfeng", name:"Easydict") { pullRequest(number:$number) { id headRefOid state } }
        node(id:$id) { ... on PullRequestReviewThread {
          id isResolved viewerCanResolve pullRequest { id }
          comments(last:21) { totalCount nodes { id url state body updatedAt author { login __typename } } }
        } }
      }""", number=number, id=thread_id)
    if data["viewer"]["login"] != "tisfeng":
        raise ValueError("Expected maintainer account")
    pr = data["repository"]["pullRequest"]
    thread = data["node"]
    if (not pr or pr["headRefOid"] != head or pr["state"] != "OPEN" or not thread
            or thread["id"] != thread_id or thread["pullRequest"]["id"] != pr["id"]):
        raise ValueError("Review target changed")
    return thread


def evaluate(thread, decision):
    if thread["isResolved"]:
        return "already_resolved"
    if not thread["viewerCanResolve"]:
        raise ValueError("Reviewer cannot resolve this thread")
    return reply_action(thread, decision)


def reply_action(thread, decision):
    comments = thread["comments"]["nodes"]
    total = thread["comments"]["totalCount"]
    last = comments[-1]
    same = (last["state"] == "SUBMITTED" and inbox._sender(last) and last["body"] == decision["reply_body"])
    expected = decision["expected_thread_fp"]
    if review.thread_state_fingerprint(comments, total) == expected:
        return "reuse" if same else "reply"
    if same and review.thread_state_fingerprint(comments[:-1], total - 1) == expected:
        return "reuse"
    raise ValueError("Review thread changed")


def apply(db, number, head, decision):
    tid, body = decision["thread_id"], decision["reply_body"]
    if inbox.OWNER_MENTION.search(body):
        raise ValueError("Owner mentions require a separate decision")
    thread = snapshot(number, tid, head)
    action = evaluate(thread, decision)
    key = f"review:{number}:{tid}:{head}:{decision['expected_thread_fp']}"
    if action == "already_resolved":
        prior = inbox.kv_get(db, "outreach:" + key)
        if prior and prior["status"] == "pending":
            url = thread["comments"]["nodes"][-1]["url"]
            if prior["url"] != url or reply_action(thread, decision) != "reuse":
                raise ValueError("Reconcile resolved thread manually")
            outreach.reconcile(db, key, number, url)
        return dict(thread=tid, status=action)
    posted = None
    if action == "reply":
        if inbox.kv_get(db, "outreach:" + key):
            raise ValueError("Reconcile earlier reply first")
        token = comment_bot.installation_token(inbox.api, inbox.ROOT, "pullRequest")
        outreach.checkpoint(db, key, number, "pending")
        result = inbox.api("graphql", {"query": """
          mutation($id:ID!, $body:String!) {
            addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$id,body:$body}) {
              comment { id }
            }
          }""", "variables": {"id": tid, "body": body}}, bearer=token)
        if result.get("errors"):
            raise ValueError("Reconcile Bot reply before retry")
        posted = result["data"]["addPullRequestReviewThreadReply"]["comment"]["id"]
    outreach.checked(db, "pullRequest", number)
    current = snapshot(number, tid, head)
    last = current["comments"]["nodes"][-1]
    if evaluate(current, decision) != "reuse" or (posted and (
            last["id"] != posted or inbox._sender(last) != comment_bot.SLUG)):
        raise ValueError("Cannot verify current reply")
    outreach.checkpoint(db, key, number, "pending", last["url"])
    result = inbox.api("graphql", {
        "query": "mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{id isResolved}}}",
        "variables": {"id": tid},
    })
    if result.get("errors"):
        raise ValueError("Reconcile thread resolution")
    if not snapshot(number, tid, head)["isResolved"]:
        raise ValueError("Thread still open")
    outreach.checkpoint(db, key, number, "verified", last["url"])
    return dict(thread=tid, status="resolved", reply=last["url"])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--plan", type=Path, required=True)
    parser.add_argument("--allow-reply", action="store_true", required=True)
    parser.add_argument("--allow-resolve", action="store_true", required=True)
    args = parser.parse_args()
    plan = json.loads(args.plan.read_text())
    if os.getenv("EASYDICT_MAINTENANCE") == "1" or plan["repo"] != inbox.REPO:
        raise SystemExit("Only for explicitly authorized manual Easydict review")
    review.validate_plan(plan)
    number = inbox._parse_positive_number(plan["number"])
    for decision in plan["decisions"]:
        with outreach.locked() as db:
            outreach.checked(db, "pullRequest", number)
            print(inbox.encode(apply(db, number, plan["headRefOid"], decision)), flush=True)


if __name__ == "__main__":
    main()

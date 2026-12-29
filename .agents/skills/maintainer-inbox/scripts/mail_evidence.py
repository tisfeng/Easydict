"""Verify individual GitHub notifications against the current PR and workflow runs."""
import re
from datetime import datetime
from functools import cached_property

import coordination
import inbox


ROOT = f"https://github.com/{inbox.REPO}"
CODEX = coordination.CODEX + "[bot]"


def same_pull_request(number, failed, success):
    """Fork runs may lack PR links. Require a unique source PR at both run times."""
    missing = []
    for run in (failed, success):
        linked = {pr["number"] for pr in run["pull_requests"]}
        if linked and linked != {number}:
            return False
        if not linked:
            missing.append(run["created_at"])
    if not missing:
        return True
    branch = inbox.encode(failed["head_branch"])
    page = inbox.query(f"pullRequests(first:100,headRefName:{branch})"
                       "{pageInfo{hasNextPage} nodes{number createdAt closedAt headRepository{databaseId}}}")["pullRequests"]
    if page["pageInfo"]["hasNextPage"]:
        return False
    for at in missing:
        candidates = {p["number"] for p in page["nodes"] if p["createdAt"] <= at
                      and (not p["closedAt"] or p["closedAt"] >= at)
                      and (not p["headRepository"] or p["headRepository"]["databaseId"] == failed["head_repository"]["id"])}
        if candidates != {number}:
            return False
    return True


def ci_recovery(number, msg):
    match = re.fullmatch(rf"\[{re.escape(inbox.REPO)}\] (?:PR )?Run failed(?: at startup)?: (.+?) - .+ \(([a-f0-9]{{7,40}})\)",
                         msg["subject"], re.I)
    runs = {url.removeprefix(ROOT + "/actions/runs/") for url in msg["links"]
            if re.fullmatch(re.escape(ROOT) + r"/actions/runs/[1-9][0-9]*", url)}
    if not match or len(runs) != 1 or not inbox.github_sender(msg["from_"]):
        return
    repo = "repos/" + inbox.REPO
    failed = inbox.api(f"{repo}/actions/runs/{runs.pop()}")
    if (failed["event"] not in ("pull_request", "pull_request_target", "pull_request_review_comment")
            or failed["conclusion"] not in ("failure", "startup_failure") or failed["name"] != match[1]
            or not failed["head_sha"].startswith(match[2]) or not failed.get("head_repository")):
        return
    pr = inbox.api(f"{repo}/pulls/{number}")
    head = pr["head"]
    if (not head.get("repo") or head["ref"] != failed["head_branch"]
            or head["repo"]["id"] != failed["head_repository"]["id"]):
        return
    if not re.fullmatch("[1-9][0-9]*", str(msg["success"])):
        return
    success = inbox.api(f"{repo}/actions/runs/{msg['success']}")
    if (success["conclusion"] != "success" or success["created_at"] <= failed["created_at"]
            or any(success[k] != failed[k] for k in ("workflow_id", "head_branch", "event"))
            or (success.get("head_repository") or {}).get("id") != head["repo"]["id"]
            or not same_pull_request(number, failed, success)):
        return
    for base, tip in ((failed["head_sha"], success["head_sha"]), (success["head_sha"], head["sha"])):
        if base != tip and inbox.api(f"{repo}/compare/{base}...{tip}?per_page=1")["status"] != "ahead":
            return
    return f"CI {failed['id']} recovered in {success['id']}"


class Notifications:
    def __init__(self, item):
        self.item = item
        self.threads = {note["url"]: thread for thread in item.get("reviewThreads", [])
                        for note in thread["comments"]}

    @cached_property
    def commits(self):
        # A force-pushed or missing commit is not evidence of a handled push.
        pr = inbox.query("pullRequest(number:%d){headRefOid commits(last:100){nodes{commit{oid}}}}"
                         % self.item["number"])["pullRequest"]
        if pr["headRefOid"] != self.item["headRefOid"]:
            return set()
        return {row["commit"]["oid"] for row in pr["commits"]["nodes"]} - {pr["headRefOid"]}

    def check(self, msg):
        item = self.item
        number = item["number"]
        target = inbox.mail_target(msg)
        if not target:
            if item["kind"] == "pullRequest" and msg.get("success"):
                return ci_recovery(number, msg)
            return
        if target[:2] != (number, "pullRequest") or item["kind"] != "pullRequest" or not target[2]:
            return
        text, urls = msg["snippet"], set(msg["links"])
        pushed = re.match(r"^@[\w-]+ pushed ([1-9]\d*) commits?\. ", text)
        if pushed:
            commits = {u.rsplit("/", 1)[1] for u in urls if re.fullmatch(
                re.escape(ROOT) + rf"/(?:pull/{number}/commits|commit)/[0-9a-f]{{40}}", u)}
            if len(commits) != int(pushed[1]) or not commits <= self.commits:
                return
            if any(not t["isResolved"] and (not t["comments"] or
                   (t["comments"][0].get("originalCommit") or {}).get("oid") in commits | {None})
                   for t in item["reviewThreads"]):
                return
            return "Superseded push " + ", ".join(sorted(c[:10] for c in commits))
        if not re.fullmatch(r'"?' + re.escape(CODEX) + r'"?\s+<?notifications@github\.com>?', msg["from_"]):
            return
        if text.startswith(f"@{CODEX} commented on this pull request."):
            links = {u for u in urls if "#discussion_r" in u}
            if links and all(self.threads.get(u, {}).get("isResolved") and
                             coordination.bot(self.threads[u]["comments"][0], coordination.CODEX) for u in links):
                return f"All {len(links)} linked review threads resolved"
        if text.startswith(f"{CODEX} left a comment ({inbox.REPO}#{number}) Codex Review Summary: 🔄 Running"):
            for note in item["comments"]:
                if (note["url"] in urls and (coordination.review_record(note) or {}).get("status") == "completed"
                        and datetime.fromisoformat(note["updatedAt"]) >= datetime.fromisoformat(msg["email_ts"])):
                    return "Running notification superseded by completed Codex review"

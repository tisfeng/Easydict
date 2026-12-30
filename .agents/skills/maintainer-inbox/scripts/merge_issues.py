"""Read-only GitHub checks around a merge. Keep the before image in the local inbox."""
from pathlib import Path
import re
import subprocess
import sys

import contribution
import inbox
from maintenance_time import manual_trigger
from issue_refs import extract_text_references, mask_hidden

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "review-pr/scripts"))
import pr_review_api as review
sys.path.pop(0)

ROOT = Path(__file__).resolve().parents[4]
SHA = re.compile(r"[0-9a-f]{40}")


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", "-C", ROOT, *args],
                                   timeout=60, text=True)


def messages(base, tip):
    if not all(SHA.fullmatch(sha) for sha in (base, tip)):
        raise ValueError("Expected full commit IDs")
    if git("rev-parse", "--is-shallow-repository").strip() != "false":
        raise ValueError("Full git history required for merge closure check")
    fields = git("log", "--format=%H%x00%B", "-z", base + ".." + tip).split("\0")
    if fields.pop() or len(fields) % 2:
        raise ValueError("Incomplete commit log")
    return dict(zip(fields[::2], fields[1::2]))


def inspect(sources):
    """Scan PR body (masked) and raw title/commit/candidate messages for closing keywords and issue refs."""
    issues, blocked = set(), []
    for source, text in sources.items():
        if not text:
            continue
        is_body = source == "pr_body"
        scan_text = mask_hidden(text) if is_body else text
        for hit in review.scan_closures(scan_text, inbox.REPO):
            blocked.append(f"{source} line {hit['line']}: {hit['match']}")
        issues.update(r["issue_number"] for r in extract_text_references(text, inbox.REPO, source, visible_only=is_body))
    if blocked:
        raise ValueError("Automatic issue closure blocked: " + "; ".join(blocked))
    return issues


def states(numbers):
    result = {}
    ordered = sorted(numbers)
    for offset in range(0, len(ordered), 40):
        batch = ordered[offset:offset + 40]
        data = inbox.query(" ".join(
            f'i{n}:issueOrPullRequest(number:{n}){{__typename ... on Issue{{state url}}}}'
            for n in batch))
        for n in batch:
            node = data[f"i{n}"]
            if not node or node["__typename"] not in ("Issue", "PullRequest"):
                continue
            if node["__typename"] == "Issue":
                result[node["url"]] = node["state"]
    return result


def current(number):
    data = inbox.query(f"""
        defaultBranchRef {{name target {{oid}}}}
        pullRequest(number:{number}) {{
            state title body author {{login __typename}} mergedAt headRefOid baseRefName baseRefOid commits {{totalCount}}
            closingIssuesReferences(first:1) {{totalCount nodes {{url}}}}
            mergeCommit {{oid}}
        }}""")
    pr, branch = data["pullRequest"], data["defaultBranchRef"]
    if pr["baseRefName"] != branch["name"]:
        raise ValueError(f"Expected PR targeting default branch {branch['name']}")
    return pr, branch["target"]["oid"]


def remember_credits(db, number, head, credits, withdrawals=None, *, preparing=False):
    """Keep reviewed identities across failed candidates, separately from merge approval."""
    key = f"mergeCredits:{number}:{head}"
    previous = inbox.kv_get(db, key, {})
    known = previous.get("authors", {})
    authors = {str(c["userId"]): c["author"] for c in credits}
    if preparing:
        authors = known | authors
    missing = known.keys() - authors.keys()
    withdrawn = previous.get("withdrawn", {})
    if withdrawals is not None:
        if (not manual_trigger() or not missing or not isinstance(withdrawals, dict)
                or set(withdrawals) != missing
                or not all(isinstance(reason, str) and reason.strip() for reason in withdrawals.values())):
            raise ValueError("Manual confirmation required for each withdrawn contributor")
        withdrawn.update({uid: dict(author=known[uid], reason=reason) for uid, reason in withdrawals.items()})
    elif missing:
        raise ValueError("Missing previously reviewed contributors for this head")
    if authors.keys() & withdrawn.keys():
        raise ValueError("Previously withdrawn contributor")
    if authors != known:
        inbox.kv_put(db, key, dict(authors=authors, withdrawn=withdrawn))
        # The enclosing flow rolls back on trailer failure. Never persist an approval here.
        if not preparing:
            db.commit()
    return withdrawn


def before(db, number, base, head, *, credits, local=None, message=None, withdrawals=None, integration=None):
    pr, tip = current(number)
    if (pr["state"], tip, pr["headRefOid"]) != ("OPEN", base, head):
        raise ValueError("PR or target changed")
    if local is None:
        import pr_review
        pr_review.verify_integration(head, tip, integration)
    commits = messages(base, head)
    total = pr["commits"]["totalCount"]
    if not commits or (total <= 250 and len(commits) != total):
        raise ValueError("Incomplete PR history")
    if local is not None:
        if local == head:
            git("merge-base", "--is-ancestor", base, head)
        elif isinstance(local, str) and SHA.fullmatch(local) and git("show", "-s", "--format=%P", local).split() == [base, head]:
            commits[local] = git("show", "-s", "--format=%B", local)
        else:
            raise ValueError("Expected the reviewed fast-forward or a merge of base and head")
        if message is not None:
            raise ValueError("Local merge uses the actual commit, omit the candidate message")
        message = commits[local]
    elif not isinstance(message, str) or not message.strip():
        raise ValueError("Include the final merge message")
    withdrawn = remember_credits(db, number, head, credits, withdrawals)
    contribution.check_trailers(credits, message, withdrawn=withdrawn.values())
    refs = inspect(dict(commits, pr_body=pr["body"], title=pr["title"], candidate=message))
    closing = pr["closingIssuesReferences"]
    if closing["totalCount"]:
        raise ValueError(f"GitHub reports closing links: {closing['nodes']}")
    snapshot = dict(number=number, base=base, head=head, local=local, credits=credits, issues=states(refs),
                    description=inbox.digest([pr["title"], pr["body"]]),
                    count=len(commits), checkedAt=inbox.now_iso())
    if local:
        snapshot["refspec"] = f"{local}:refs/heads/{pr['baseRefName']}"
    else:
        snapshot["tree"] = git("merge-tree", "--write-tree", base, head).strip()
    inbox.kv_put(db, f"mergeIssues:{number}", snapshot)
    return snapshot


def reply_plan(snapshot, author, replies):
    """PR and Issue numbers share a namespace. Keep published assignments on retries."""
    pr = str(snapshot["number"])
    if not isinstance(replies, dict) or pr not in replies:
        raise ValueError("Include the PR in the complete set of merge replies")
    root = f"https://github.com/{inbox.REPO}"
    destinations = {}
    for credit in snapshot["credits"]:
        source = str(credit["source"])
        destinations.setdefault(credit["login"], source if source in replies else pr)
    external = author.get("login") if author.get("__typename") == "User" else None
    if external and external != "tisfeng":
        destinations[external] = pr
    plan = {}
    mentions = {}
    for key, body in replies.items():
        n = inbox._parse_positive_number(key)
        if key != str(n) or (key != pr and f"{root}/issues/{n}" not in snapshot["issues"]):
            raise ValueError("Unrelated merge reply")
        visible = mask_hidden(body)
        mentions[key] = re.findall(r"(?<![a-zA-Z0-9_\\])@([a-zA-Z0-9-]+)", visible)
        credited = set(mentions[key]).intersection(snapshot.get("creditReceipt", {}).get("verified", {}))
        if credited:
            if "共同作者" not in visible or f"]({root}/commit/{snapshot['merged']})" not in visible:
                raise ValueError("Link the verified co-author commit")
        elif "共同作者" in visible:
            raise ValueError("Unexpected co-author claim")
        if ("已合并" if key == pr else "合并") not in visible:
            raise ValueError("Confirm the merge in each reply")
        if key != pr and (f"]({root}/pull/{pr})" not in visible or "发布" not in visible):
            raise ValueError("Include the PR link and release progress on the Issue")
        plan[key] = inbox.digest(body.strip())
    for key, old in snapshot.get("replyPlan", {}).items():
        # Earlier versions thanked the PR author on an Issue. Never mention them again.
        if key in snapshot.get("replyReceipts", {}) or published_reply(key, old, pr):
            if plan.get(key) != old:
                raise ValueError(f"Preserve the published reply on thread {key} when retrying")
            for login in mentions[key]:
                if login in destinations:
                    destinations[login] = key
    for key, actual in mentions.items():
        expected = sorted(login for login, target in destinations.items() if target == key)
        if sorted(actual) != expected:
            raise ValueError(f"Expected mentions for thread {key}: {expected}")
    return plan


def published_reply(key, digest, pr):
    item = next(inbox.fetch("pullRequest" if key == pr else "issue", int(key)))
    return inbox.merge_reply_url(item, digest)


def verify_replies(snapshot, fixed, *, partial=None):
    plan = snapshot.get("replyPlan", {})
    pr = str(snapshot["number"])
    required = {key for key in plan if key != pr and key not in (partial or {})
                and snapshot["issues"][f"https://github.com/{inbox.REPO}/issues/{key}"] == "OPEN"}
    if pr not in plan or {str(n) for n in fixed} != required:
        raise ValueError("Preview all PR and fixed Issue replies before completion")
    receipts = {}
    for key, digest in plan.items():
        receipts[key] = published_reply(key, digest, pr)
        if not receipts[key] or (partial and key in partial and receipts[key] != partial[key]):
            raise ValueError(f"Missing verified merge reply on thread {key}")
    return receipts


def after(db, number, fixed=None, replies=None):
    key = f"mergeIssues:{number}"
    snapshot = inbox.kv_get(db, key)
    if not snapshot:
        raise ValueError("Missing pre-merge issue snapshot")
    pr, tip = current(number)
    if pr["state"] == "CLOSED" and not pr["mergeCommit"] and not snapshot.get("merged"):
        db.execute("DELETE FROM kv WHERE key=?", (key,))
        return dict(number=number, status="closed-without-merge")
    if pr["state"] != "MERGED" or not pr["mergeCommit"]:
        raise ValueError("Merge not confirmed")
    merged = pr["mergeCommit"]["oid"]
    if snapshot["local"] and merged != snapshot["local"]:
        raise ValueError("Unexpected merge commit")
    if pr["headRefOid"] != snapshot["head"]:
        raise ValueError("Merged head changed")
    git("merge-base", "--is-ancestor", merged, tip)
    git("merge-base", "--is-ancestor", snapshot["base"], merged)
    if snapshot.get("tree") and git("show", "-s", "--format=%T %P", merged).split() != [
            snapshot["tree"], snapshot["base"]]:
        raise ValueError("Squash parent or tree changed; recheck actual integration before reporting")
    original = snapshot["issues"]
    numbers = {int(url.rsplit("/", 1)[1]) for url in original}
    latest = states(numbers)
    closed = [url for url, state in original.items() if state == "OPEN" and latest.get(url) != "OPEN"]
    if closed:
        raise ValueError("Unexpected closure, check events before recovery: " + ", ".join(closed))
    actual = messages(snapshot["base"], merged)
    after_refs = inspect(dict(actual, pr_body=pr["body"], title=pr["title"]))
    extra_states = states(after_refs - numbers)
    extra_closed = [url for url, st in extra_states.items() if st != "OPEN"]
    if pr["closingIssuesReferences"]["totalCount"] or extra_closed:
        raise ValueError("Merge references changed: check issue events" + (": " + ", ".join(extra_closed) if extra_closed else ""))
    if "credits" not in snapshot:
        raise ValueError("Missing pre-merge contribution review")
    reviewed = inbox.kv_get(db, f"mergeCredits:{number}:{snapshot['head']}", {})
    if {str(c["userId"]): c["author"] for c in snapshot["credits"]} != reviewed.get("authors", {}):
        raise ValueError("Contribution review changed since merge approval")
    if reviewed.get("withdrawn"):
        contribution.check_trailers([], actual[merged], withdrawn=reviewed["withdrawn"].values())
    if snapshot["credits"]:
        snapshot["creditReceipt"] = contribution.verify(merged, snapshot["credits"])
    extra_open = {url: st for url, st in extra_states.items() if st == "OPEN"}
    all_issues = {**original, **extra_open}
    latest.update(extra_open)
    if not snapshot.get("merged"):
        inbox.queue_mail_review(db, number, "merged", activity=pr.get("mergedAt"))
    snapshot.update(merged=merged, issues=all_issues, current=latest,
                    finalDescription=inbox.digest([pr["title"], pr["body"]]))
    if replies is not None:
        if fixed is not None:
            raise ValueError("Preview replies separately before publishing")
        snapshot["replyPlan"] = reply_plan(snapshot, pr.get("author") or {}, replies)
        snapshot.pop("verifiedAt", None)
    if extra_open and fixed is None:
        snapshot.pop("verifiedAt", None)
        snapshot.pop("fixed", None)
    if fixed is not None:
        if not isinstance(fixed, list):
            raise ValueError("Expected a list of fully fixed Issue numbers")
        for n in fixed:
            issue = inbox.api(f"repos/{inbox.REPO}/issues/{inbox._parse_positive_number(n)}")
            labels = {label["name"] for label in issue["labels"]}
            if all_issues.get(issue["html_url"]) != "OPEN" or issue["state"] != "open" or "fixed in next release" not in labels:
                raise ValueError(f"Expected open Issue awaiting release: {n}")
            if n not in snapshot.get("fixed", []):
                inbox.queue_mail_review(db, int(n), "fixed")
        # A progress notification on a continuing Issue is not a release commitment.
        import issue_pr
        partial = {}
        for issue in snapshot.get("replyPlan", {}):
            link = inbox.kv_get(db, issue_pr.key(issue, number)) or {}
            if (link.get("coverage") == "partial" and link.get("event") in ("merged", "unchanged")
                    and link.get("signature") == issue_pr.signature(pr, True)):
                partial[issue] = link.get("receipt")
        receipts = verify_replies(snapshot, fixed, partial=partial)
        snapshot.update(fixed=fixed, replyReceipts=receipts, verifiedAt=inbox.now_iso())
    inbox.kv_put(db, key, snapshot)
    return snapshot

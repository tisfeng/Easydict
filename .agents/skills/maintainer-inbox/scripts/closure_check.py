"""Early PR feedback. No GitHub writes: reminders use the normal inbox preview/apply path."""
from pathlib import Path
import re
import sys
from uuid import uuid4

import inbox

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "review-pr/scripts"))
import pr_review_api as review
sys.path.pop(0)


# Ignore bounded examples only in Markdown descriptions. Titles and Git messages
# can become plain commit text. GitHub's explicit closing links always win.
EXAMPLES = re.compile(
    r"^ {0,3}(?P<fence>`{3,}|~{3,})(?![`~])[^\n]*\n.*?^ {0,3}(?P=fence)[ \t]*\r?$"
    r"|^ {0,3}>[^\n]*|(?<![\\`])(?P<ticks>`+)(?!`)[^\n]+?(?<!`)(?P=ticks)(?!`)",
    re.MULTILINE | re.DOTALL,
)


def description(text):
    return EXAMPLES.sub(lambda m: re.sub(r"[^\n]", "|", m[0]), text) if text else text


def signal(item):
    return inbox.digest(["markdown-v2"] + [item[k] for k in ("title", "body", "headRefOid", "baseRefOid")]
                        + [item.get("commits", {}).get("totalCount"),
                           sorted(node["url"] for node in item.get("closingIssuesReferences", []))])


def collect(item):
    """Request only closure evidence, sharing review-pr pagination and coverage checks."""
    number = item["number"]
    links = "id url number repository{nameWithOwner}"
    pr = inbox.query(f"""pullRequest(number:{number}) {{
        state title body headRefOid baseRefOid
        commits(first:100){{totalCount nodes{{{review.COMMIT_FIELDS}}} {inbox.PAGE}}}
        closingIssuesReferences(first:50){{totalCount nodes{{{links}}} {inbox.PAGE}}}
    }}""")["pullRequest"]
    args = (*inbox.REPO.split("/"), number, item["headRefOid"])
    commits = review.paginate_pr_connection(*args, "commits", review.COMMIT_FIELDS, pr["commits"])
    closing = review.paginate_pr_connection(*args, "closingIssuesReferences", links,
                                            pr["closingIssuesReferences"], page_size=50)
    if pr["state"] != "OPEN" or signal(dict(pr, closingIssuesReferences=closing)) != signal(item):
        raise ValueError("PR changed, sync and check again")
    return review.closure_evidence(inbox.REPO, dict(pr, body=description(pr["body"])), [c["commit"] for c in commits], closing)


def pending(db, item):
    record = inbox.kv_get(db, f"closureCheck:{item['number']}", {})
    if not record or record.get("signal") != signal(item):
        return "check"
    if record["coverage"] != "complete":
        return "incomplete"
    if not record["markers"]:
        return None
    return "notice" if outstanding(item, record) else "notified"


def outstanding(item, record):
    # Only the project Bot can acknowledge a reminder, not arbitrary PR text.
    replies = [c["body"] for c in item["comments"] if inbox._sender(c) == inbox.comment_bot.SLUG]
    return {key: marker for key, marker in record["markers"].items()
            if not any(marker in body for body in replies)}


def targets(evidence):
    # Keep an ongoing problem stable across force pushes and changes in line numbers.
    result = {}
    for hit in evidence["matches"]:
        result.setdefault((hit["repo"].lower(), hit["number"]), []).append(hit)
    for link in evidence["closingIssuesReferences"]:
        result.setdefault((link["repo"].lower(), link["number"]), [])
    return {f"{repo}#{number}": hits for (repo, number), hits in result.items()}


def run(db, item, request):
    if (not item or item["kind"] != "pullRequest" or item["state"] != "OPEN"
            or inbox.protected(db, item) or request.get("version") != inbox.fingerprint(item, True)):
        raise ValueError("Expected current, open, unprotected PR")
    number = item["number"]
    key = f"closureCheck:{number}"
    prior = inbox.kv_get(db, key, {})
    if request["op"] == "closure-check":
        evidence = collect(item)
        markers = prior.get("markers", {})
        if evidence["coverage"] == "complete":
            markers = {target: markers.get(target) or f"<!-- closure-check:{uuid4().hex} -->"
                       for target in targets(evidence)}
        record = dict(evidence, signal=signal(item), markers=markers)
        inbox.kv_put(db, key, record)
        action = pending(db, item) or "clear"
        return dict(evidence, action=action, unnotified=list(outstanding(item, record)) if action == "notice" else [])

    if (pending(db, item) != "notice" or inbox.pause_reason(db, item) or number in inbox.active_tasks(db)
            or inbox.summary(db, number)["inflight"]):
        raise ValueError("No actionable closure reminder")
    unseen = outstanding(item, prior)
    selected = request.get("targets")
    if (not isinstance(selected, list) or not selected or not all(isinstance(k, str) and k in unseen for k in selected)):
        raise ValueError("Select verified, unnotified closure targets")
    places = []
    locations = {"title": "PR 标题", "body": "PR 正文"}
    for target, hits in targets(prior).items():
        if target not in selected:
            continue
        repo, issue = target.split("#")
        where = [locations.get(h["source"], "提交 " + h.get("sha", "")[:9]) for h in hits]
        source = "、".join(dict.fromkeys(where)) or "Development 侧栏"
        label = f"#{issue}" if repo == inbox.REPO.lower() else target
        places.append(f"{source}关联的 [{label}](https://github.com/{repo}/issues/{issue})")
    body = ("合并时可能自动关闭" + "、".join(places) + "。请改用 `Refs` 等普通引用，或移除侧栏的自动关闭关联。")
    if any(k.startswith(inbox.REPO.lower() + "#") for k in selected):
        body += "本仓确认已解决的 Issue 会在包含修复的正式版发布后统一关闭。"
    body += "\n\n" + "\n".join(marker for k, marker in unseen.items() if k in selected)
    return inbox.preview(db, [dict(number=number, version=request["version"], op="comment",
                                   purpose="request", value=body)])

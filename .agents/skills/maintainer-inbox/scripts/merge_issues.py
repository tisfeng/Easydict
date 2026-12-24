"""Read-only GitHub checks around a merge. Keep the before image in the local inbox."""
from pathlib import Path
import re
import subprocess

import inbox
from issue_refs import extract_text_references

ROOT = Path(__file__).resolve().parents[4]
SHA = re.compile(r"[0-9a-f]{40}")
# Be conservative even for quoted examples, foreign repositories and Markdown links.
CLOSING = re.compile(
    r"\b(?:close[sd]?|fix(?:es|ed)?|resolve[sd]?)\b[\s:：]*[<\[(]*"
    r"(?:(?:[\w.-]+/[\w.-]+)?#\d+|GH-\d+|https?://github\.com/[\w.-]+/[\w.-]+/issues/\d+)",
    re.I,
)


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", "-C", ROOT, *args],
                                   timeout=60, text=True)


def messages(base, tip):
    if not all(SHA.fullmatch(sha) for sha in (base, tip)):
        raise ValueError("Expected full commit IDs")
    if git("rev-parse", "--is-shallow-repository").strip() != "false":
        raise ValueError("Full commit history required")
    fields = git("log", "--format=%H%x00%B", "-z", base + ".." + tip).split("\0")
    if fields.pop() or len(fields) % 2:
        raise ValueError("Incomplete commit log")
    return dict(zip(fields[::2], fields[1::2], strict=True))


def inspect(sources):
    issues, blocked = set(), []
    for source, text in sources.items():
        for match in CLOSING.finditer(text):
            line = text.count("\n", 0, match.start()) + 1
            blocked.append(f"{source} line {line}: {match[0]}")
        issues.update(r["issue_number"] for r in extract_text_references(text, inbox.REPO, source))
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
                raise ValueError(f"Unverified reference {n}")
            if node["__typename"] == "Issue":
                result[node["url"]] = node["state"]
    return result


def current(number):
    data = inbox.query(f"""
        defaultBranchRef {{name target {{oid}}}}
        pullRequest(number:{number}) {{
            state title body headRefOid baseRefName baseRefOid commits {{totalCount}}
            closingIssuesReferences(first:1) {{totalCount nodes {{url}}}}
            mergeCommit {{oid}}
        }}""")
    pr, branch = data["pullRequest"], data["defaultBranchRef"]
    if branch["name"] != "dev" or pr["baseRefName"] != branch["name"]:
        raise ValueError("Expected PR targeting default branch dev")
    return pr, branch["target"]["oid"]


def before(db, number, base, head, *, local=None, message=None):
    pr, tip = current(number)
    if (pr["state"], pr["baseRefOid"], pr["headRefOid"], tip) != ("OPEN", base, head, base):
        raise ValueError("PR or target changed")
    commits = messages(base, head)
    if not commits or len(commits) != pr["commits"]["totalCount"]:
        raise ValueError("Incomplete PR history")
    if local is not None:
        if not SHA.fullmatch(local) or git("show", "-s", "--format=%P", local).split() != [base, head]:
            raise ValueError("Local merge must have the reviewed base and head as parents")
        commits[local] = git("show", "-s", "--format=%B", local)
    elif not isinstance(message, str) or not message.strip():
        raise ValueError("Include the final merge message")
    refs = inspect(dict(commits, pr_body=pr["body"], title=pr["title"], candidate=message or ""))
    closing = pr["closingIssuesReferences"]
    if closing["totalCount"]:
        raise ValueError(f"GitHub reports closing links: {closing['nodes']}")
    snapshot = dict(number=number, base=base, head=head, local=local, issues=states(refs),
                    description=inbox.digest([pr["title"], pr["body"]]),
                    count=len(commits), checkedAt=inbox.now_iso())
    # Repeat the live check after reading the graph and linked issues.
    if current(number) != (pr, tip):
        raise ValueError("PR changed during issue check")
    inbox.kv_put(db, f"mergeIssues:{number}", snapshot)
    return snapshot


def after(db, number, fixed=None):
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
    original = snapshot["issues"]
    numbers = {int(url.rsplit("/", 1)[1]) for url in original}
    latest = states(numbers)
    if original.keys() != latest.keys():
        raise ValueError("Linked issues changed identity")
    closed = [url for url, state in original.items() if state == "OPEN" and latest[url] != "OPEN"]
    if closed:
        raise ValueError("Unexpected closure, check events before recovery: " + ", ".join(closed))
    # A PR edit does not move head. GitHub can also generate its own squash message.
    actual = messages(snapshot["base"], merged)
    refs = inspect(dict(actual, pr_body=pr["body"], title=pr["title"]))
    if (snapshot["description"] != inbox.digest([pr["title"], pr["body"]])
            or pr["closingIssuesReferences"]["totalCount"] or states(refs - numbers)):
        raise ValueError("Merge text or references changed: check issue events")
    snapshot.update(merged=merged, current=latest)
    # Check immediately, then finalize only after semantic assessment and label readback.
    if fixed is not None:
        if not isinstance(fixed, list):
            raise ValueError("Expected a list of fully fixed Issue numbers")
        for n in fixed:
            issue = inbox.api(f"repos/{inbox.REPO}/issues/{inbox._parse_positive_number(n)}")
            if (original.get(issue["html_url"]) != "OPEN" or issue["state"] != "open"
                    or {label["name"] for label in issue["labels"]} & inbox.ISSUE != {"fixed in next release"}):
                raise ValueError(f"Expected open Issue awaiting release: {n}")
        snapshot.update(fixed=fixed, verifiedAt=inbox.now_iso())
    inbox.kv_put(db, key, snapshot)
    return snapshot

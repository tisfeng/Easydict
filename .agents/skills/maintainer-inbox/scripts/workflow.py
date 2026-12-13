"""Persistent maintenance operations. Called under the inbox file lock."""
from datetime import datetime, timezone
import json
import re
import time
import subprocess

import inbox as core
import branch_update
from inbox import kv_get, kv_put, now_iso, fingerprint

PRIORITY = {"P0", "P1", "P2"}



def entries(db, prefix):
    for key, value in db.execute("SELECT key,value FROM kv WHERE key GLOB ?", (prefix + "*",)):
        yield key[len(prefix):], json.loads(value)


def scan(db):
    # Do not advance the cursor before all pages and snapshots are committed.
    end = int(time.time())
    start = kv_get(db, "gitThrough", end - 86400)
    since = datetime.fromtimestamp(start - 300, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    numbers = set()
    for route, field in (("issues", None), ("issues/comments", "issue_url"),
                         ("pulls/comments", "pull_request_url")):
        page = 1
        extra = "&state=all" if field is None else ""
        while True:
            rows = core.api(f"repos/{core.REPO}/{route}?since={since}&per_page=100&page={page}{extra}")
            numbers.update(int(row[field].split("/")[-1]) if field else row["number"] for row in rows)
            if len(rows) < 100:
                break
            page += 1
    # Include review/CI changes on existing PRs even without a notification.
    branches = []
    open_prs, changed = core._collect_changed_open_numbers(db, "pullRequest", False, branches)
    numbers.update(changed)
    numbers.update(n for n, raw in db.execute("SELECT number,labels_json FROM items WHERE kind='pullRequest' AND state='OPEN'")
                   if {"needs review", "needs author", "in progress"}.intersection(json.loads(raw)) or n not in open_prs)
    numbers.update(int(n) for n, v in entries(db, "notice:") if v)
    result = core.sync_numbers(db, sorted(numbers))
    result["branches"] = branch_update.plan(db, branches)
    kv_put(db, "gitThrough", end)
    return result


def transition(item, request):
    states = core.ISSUE if item["kind"] == "issue" else core.PR
    old = {label["name"] for label in item["labels"]}
    steps = []
    for key, allowed in (("state", states), ("priority", PRIORITY)):
        if key not in request:
            continue
        target = request[key]
        if target is not None and target not in allowed:
            raise ValueError("Invalid workflow label")
        if target and target not in old:
            steps.append(("label", target))
        steps.extend(("unlabel", name) for name in sorted((old & allowed) - {target}))
    return steps


def notice_status(item, notice):
    if (item["state"] != "OPEN" or "pending closure" not in {l["name"] for l in item["labels"]}
            or fingerprint(item) != notice["snapshot"]
            or core._observed_comment(item, notice["token"]) != notice["receipt"]):
        return "reassess"
    return "due" if time.time() >= notice["deadline"] else "waiting"


def schedule(db, item, token):
    row = db.execute("SELECT record_json FROM actions WHERE token=?", (token,)).fetchone()
    rec = json.loads(row[0]) if row else {}
    action = rec.get("action", {})
    receipt = core._observed_comment(item, token)
    if (item["kind"] != "issue" or not receipt or rec.get("receipt") != receipt
            or action.get("op") != "comment" or action["number"] != item["number"]
            or rec["status"] not in ("done", "already_satisfied")):
        raise ValueError("Missing successful explanation")
    before = dict(item, comments=[c for c in item["comments"] if c.get("url") != receipt])
    if not any(c.get("url") == receipt and c["body"].strip() ==
               f"{action['value']}\n\n<!-- maintainer-inbox:{token} -->".strip() for c in item["comments"]):
        raise ValueError("Explanation has been edited")
    if rec.get("before") != fingerprint(before):
        raise ValueError("Activity changed during notice")
    key = "notice:" + str(item["number"])
    notice = kv_get(db, key) or dict(snapshot=fingerprint(item), token=token,
                                    receipt=receipt, deadline=int(time.time()) + 86401)
    if notice["token"] != token or notice_status(item, notice) == "reassess":
        raise ValueError("Check pending closure label, explanation and activity")
    kv_put(db, key, notice)
    return notice


def status(db):
    mail = {}
    for mid, rec in entries(db, "gmail:"):
        if rec["status"] != "read":
            mail.setdefault(rec["status"], {}).setdefault(rec["number"], []).append(mid)
    notices = {n: dict(v, state=notice_status(core.get_item(db, int(n)), v))
               for n, v in entries(db, "notice:") if v}
    branches = {n: v for n, v in entries(db, "branch:")
                if v["status"] == "pending" or v["at"][:10] == core.today()}
    return dict(mail=mail, notices=notices, branches=branches, active=kv_get(db, "heavy"),
                tasks=dict(entries(db, "task:")), lastStart=kv_get(db, "lastStart"),
                gitThrough=kv_get(db, "gitThrough"), report=kv_get(db, "report"))


def mail_update(db, req):
    for mid in req["ids"]:
        key = "gmail:" + mid
        rec = kv_get(db, key)
        if not rec or rec["number"] != req["number"]:
            raise ValueError("Wrong delivery")
        target = req["status"]
        if target == rec["status"]:
            continue
        if target == "read":
            if rec["status"] != "processed":
                raise ValueError("Not processed")
        elif (target not in ("manual", "processed") or rec["status"] not in ("new", "manual")
              or not req.get("reason") or not kv_get(db, "mailSeen" + core.digest(mid))):
            raise ValueError("Missing sync, decision or invalid transition")
        else:
            rec["reason"] = req["reason"]
        rec.update(status=target, at=now_iso())
        kv_put(db, key, rec)
    return req["ids"]


def task(db, req, number):
    key = f"task:{number}"
    old = kv_get(db, key, {})
    active = kv_get(db, "heavy")
    now = int(time.time())
    if req["op"] == "reserve":
        if active or now - kv_get(db, "lastStart", 0) < 3600:
            raise ValueError("Heavy task active or 60-minute minimum start interval not met")
        kv_put(db, "heavy", number)
        kv_put(db, "lastStart", now)
    elif active != number:
        raise ValueError("Not the active task")
    elif req["op"] == "finish":
        if not req.get("result"):
            raise ValueError("Missing outcome")
        kv_put(db, "heavy", None)
    else:
        if not req.get("thread") or (old.get("thread") and old["thread"] != req["thread"]):
            raise ValueError("Missing or conflicting thread")
        old.update({k: req[k] for k in ("thread", "worktree", "branch", "pr") if k in req})
    old.update(at=now_iso(), step=req["op"], result=req.get("result"))
    kv_put(db, key, old)
    return old


def merge_gate(db, item):
    """Mechanical checks in addition to the maintainer's semantic review."""
    n = item["number"]
    evidence = db.execute("SELECT evidence_json,pending_manual,inflight_token FROM items WHERE number=?", (n,)).fetchone()
    if evidence[1] or evidence[2]:
        raise ValueError("Unresolved manual or inflight action")
    ev = json.loads(evidence[0] or "{}")
    if (item["kind"] != "pullRequest" or item["state"] != "OPEN" or item["isDraft"]
            or item["baseRefName"] != "dev" or item.get("reviewDecision") == "CHANGES_REQUESTED"
            or any(not t["isResolved"] for t in item["reviewThreads"])
            or any(l["name"] in {"needs decision", "needs redesign", "needs author"} for l in item["labels"])
            or not item["files"]):
        raise ValueError("PR requires manual review")
    if (ev.get("head") != item["headRefOid"] or ev.get("base") != item["baseRefOid"]
            or ev.get("version") != fingerprint(item, True) or not isinstance(ev.get("independent_review"), str) or not ev["independent_review"].strip()
            or ev.get("risk") not in ("docs", "localization", "cleanup", "isolated-fix")
            or not ev.get("scenarios") or any(s.get("status") != "pass" or not all(
                isinstance(s.get(k), str) and s[k].strip() for k in ("input", "expected", "actual")
            ) for s in ev["scenarios"])):
        raise ValueError("Missing current independent acceptance evidence")
    if not core.members_current(db, ev, live=True):
        raise ValueError("Associated evidence changed or is unavailable")
    core.require_explanation(item, ev.get("explanation"))
    if core.api("user")["login"] != "tisfeng":
        raise ValueError("Unexpected maintainer account")
    if not safe_files(item, ev):
        raise ValueError("PR files require manual review")
    info = core.api(f"repos/{core.REPO}/pulls/{n}")
    if (info["mergeable_state"] != "clean" or info["head"]["sha"] != ev["head"]
            or info["base"]["sha"] != ev["base"] or info["commits"] >= 15):
        raise ValueError("Complex, blocked or stale PR")
    checks = json.loads(subprocess.check_output([
        "gh", "pr", "checks", str(n), "-R", core.REPO, "--required", "--json", "name,state"
    ]))
    if (not {"GitGuardian Security Checks", "Build (macOS)"} <= {c["name"] for c in checks}
            or any(c["state"] != "SUCCESS" for c in checks)
            or fingerprint(next(core.fetch("pullRequest", n)), True) != ev["version"]
            or core.api(f"repos/{core.REPO}/branches/dev")["commit"]["sha"] != ev["base"]):
        raise ValueError("Checks incomplete or activity changed")
    return dict(head=ev["head"], base=ev["base"], number=n)


def safe_path(path):
    if re.search(r"(?i)(security|privacy|credential|keychain|permission|signing|migration|/auth|/update|AGENTS\.md)", path):
        return False
    return (path in ("README.md", "README_ZH.md") or
            (path.startswith("docs/user-docs/") and path.endswith(".md")) or
            (path.startswith(("Easydict/", "EasydictTests/")) and
             path.endswith((".swift", ".m", ".h", ".strings", ".xcstrings"))))


def safe_files(item, evidence):
    paths = {f["path"] for f in item["files"]}
    if all(map(safe_path, paths)):
        return True
    # Extra paths are allowed only alongside independently verified factual guidance.
    if evidence.get("risk") != "docs" or evidence.get("docs_scope") != "guidance":
        return False
    if not any(p == "CONTRIBUTING.md" or (safe_path(p) and p.endswith(".md")) for p in paths):
        return False
    files = core.api(f"repos/{core.REPO}/pulls/{item['number']}/files?per_page=100")
    if {f["filename"] for f in files} != paths:
        return False
    for f in files:
        path, status = f["filename"], f["status"]
        if path == "CONTRIBUTING.md":
            if status != "modified":
                return False
        elif re.fullmatch(r"docs/histories/\d{4}-\d{2}/\d{4}-\d{2}-\d{2}-[\w-]+\.md", path):
            if status != "added":
                return False
        elif not (safe_path(path) and path.endswith(".md") and status in {"added", "modified"}):
            return False
    return True


def run(db, req):
    op = req["op"]
    if op == "scan":
        return scan(db)
    if op == "status":
        return status(db)
    if op == "reported":
        kv_put(db, "report", core.today())
        return core.today()
    n = core._parse_positive_number(req["number"])
    if op in ("update-branch", "check-branch"):
        return branch_update.run(db, n, req)
    if op == "mail":
        return mail_update(db, req)
    item = core.get_item(db, n)
    if not item:
        raise ValueError("Unknown number")
    if op in ("reserve", "bind", "finish"):
        return task(db, req, n)
    key = f"notice:{n}"
    if op == "cancel":
        kv_put(db, key, None)
        return n
    if item["state"] != "OPEN" or req.get("version") != fingerprint(item, True):
        raise ValueError("Stale or closed item")
    if op == "labels":
        steps = transition(item, req)
        if not steps:
            return []
        action, label = steps[0]
        return core.preview(db, [dict(number=n, version=req["version"], op=action, value=label,
                                      explanation=req.get("explanation"))])
    if op == "notice":
        return schedule(db, item, req["token"])
    if op == "expire":
        notice = kv_get(db, key)
        if not notice or notice_status(item, notice) != "due":
            raise ValueError("Not due or activity changed")
        return core.preview(db, [dict(number=n, version=req["version"], op="close",
                                     state_reason="not_planned", comment_token=notice["token"])])
    if op == "gate":
        return merge_gate(db, item)
    raise ValueError("Unknown workflow operation")

"""Human/agent verified Issue coverage, independent of PR admission and release."""
import json
import os
import re
import subprocess

import inbox as core
import outreach
import pr_admission as admission
from inbox import kv_get, kv_put
from maintenance_time import manual_trigger, trigger


def references(pr):
    return {r["issue_number"] for r in admission.extract_text_references(
        pr.get("body") or "", core.REPO, "pr_body", visible_only=True)}


def key(n, p):
    return f"issuePR:{n}:{p}"


def records(db, n):
    return [json.loads(v) for v, in db.execute("SELECT value FROM kv WHERE key GLOB ?", (f"issuePR:{n}:*",))]


def signature(pr, linked):
    return core.digest([pr["state"], pr.get("headRefOid"), pr["body"], pr["title"], linked])


def allowed(db, pr, config):
    p = pr["number"]
    return bool(config.get("mode") == "open" or p < config.get("from", 0)
                or kv_get(db, f"prAdmitted:{p}") or any(l["name"] == core.ADMITTED for l in pr["labels"]))


def queued(db, pr):
    task = kv_get(db, f"uiPending:{pr['number']}") or {}
    return core.ui_labeled(pr) and bool(task.get("head")) and task["head"] == pr.get("headRefOid")


def transfer_due(db, item, pr, previous):
    return (previous.get("active") and previous["coverage"] == "direct"
            and core.ui_labeled(item) and queued(db, pr)
            and core.digest(kv_get(db, f"uiPending:{item['number']}")) != previous.get("uiChecked"))


def pending(db):
    """Include previous links on removal or close. Never replay old closed discussions."""
    config = kv_get(db, "prDiscovery", {})
    pairs = {}
    for raw, in db.execute("SELECT value FROM kv WHERE key GLOB 'issuePR:*'"):
        row = json.loads(raw)
        pairs.setdefault(row["pr"], set()).add(row["issue"])
    for p, raw in db.execute("""SELECT number,item_json FROM items WHERE kind='pullRequest'
            AND (state='OPEN' OR EXISTS(SELECT 1 FROM kv WHERE key='linkTransition:' || items.number))"""):
        pr = json.loads(raw)
        pairs.setdefault(p, set()).update(references(pr))
    for p, numbers in sorted(pairs.items()):
        pr = core.get_item(db, p)
        if (not numbers or not pr or pr["state"] == "GONE" or not allowed(db, pr, config)
                or not admission.ready(db, pr)):
            continue
        refs = references(pr)
        for n in sorted(numbers):
            item = core.get_item(db, n)
            if not item or item["kind"] != "issue" or item["state"] != "OPEN" or not admission.ready(db, item):
                continue
            old = kv_get(db, key(n, p), {})
            if old.get("signature") != signature(pr, n in refs) or transfer_due(db, item, pr, old):
                yield dict(issue=n, pr=p, head=pr.get("headRefOid"), state=pr["state"], linked=n in refs)


def transition(pr, old, coverage):
    if coverage == "reference":
        return "removed" if old.get("active") else "reference"
    if pr["state"] != "OPEN":
        if old.get("event") == pr["state"].lower():
            return "unchanged"
        return pr["state"].lower()
    if old.get("active"):
        return "unchanged"
    return "reopened" if old.get("event") in ("closed", "removed") else "opened"


PENDING = "pending_assignment"


def last_assignment(path, login):
    last = None
    page = 1
    while True:
        batch = core.api(f"{path}/events?per_page=100&page={page}")
        for event in batch:
            if (event["event"] in ("assigned", "unassigned")
                    and (event.get("assignee") or {}).get("login") == login):
                last = event
        if len(batch) < 100:
            return last
        page += 1


def assignment(path, login, active, owned):
    users = {u["login"] for u in core.api(path)["assignees"]}
    if active and login not in users:
        if owned:  # Someone removed the assignment.
            return "manual"
        try:
            core.api(path + "/assignees/" + login)
        except core.ApiError as exc:
            if exc.status == 404 and "cannot be assigned to this issue" in str(exc).lower():
                return PENDING
            raise
        last = last_assignment(path, login)
        if last and last["event"] == "unassigned" and (last.get("actor") or {}).get("login") != "easydict-bot[bot]":
            return "manual"
        return "add"
    if not active and owned and login in users:
        # Only remove an assignment whose latest event still belongs to our App.
        last = last_assignment(path, login)
        if last and last["event"] == "assigned" and (last.get("actor") or {}).get("login") == "easydict-bot[bot]":
            return "remove"
    return "keep"


def write_assignment(db, n, login, action):
    path = f"{admission.ROOT}/issues/{n}"
    bot = core.comment_bot.installation_token(core.api, core.ROOT, "issue")
    core.api(path + "/assignees", {"assignees": [login]}, "POST" if action == "add" else "DELETE", bearer=bot)
    if (login in {u["login"] for u in core.api(path)["assignees"]}) != (action == "add"):
        raise ValueError("Recheck assignees")
    kv_put(db, f"issueAssigned:{n}:{login}", action == "add")


def author_comment(item, login):
    return next((m["id"] for m in reversed(item["comments"])
                 if (m.get("author") or {}).get("__typename") == "User"
                 and m["author"]["login"] == login), None)


def checkpoint(row, item, action):
    row["assignment"] = action
    row["assignmentChecked"] = core.today()
    if action == PENDING:
        row["assignmentReason"] = "GitHub 404: User cannot be assigned to this issue."
        row["assignmentComment"] = author_comment(item, row["login"])
    else:
        row.pop("assignmentReason", None)
        row.pop("assignmentComment", None)


def legacy_wait(db, row):
    if row.get("assignment") == "ineligible":
        return True
    # Older silent PR refreshes replaced the eligibility result with "keep".
    if row.get("assignment") != "keep" or row.get("assignmentChecked"):
        return False
    history = kv_get(db, f"issuePRHistory:{row['issue']}:{row['pr']}:{row.get('generation')}", {})
    return history.get("assignment") == "ineligible" and history.get("login") == row["login"]


def waiting(db, *, legacy=False):
    for raw, in db.execute("SELECT value FROM kv WHERE key GLOB 'issuePR:*'"):
        row = json.loads(raw)
        if not row.get("active"):
            continue
        if not (legacy_wait(db, row) if legacy else row.get("assignment") == PENDING):
            continue
        item, pr = (core.get_item(db, row[k]) for k in ("issue", "pr"))
        if (item and pr and item["state"] == pr["state"] == "OPEN" and row["issue"] in references(pr)
                and row.get("coverage") in ("direct", "partial")):
            yield row


def due(row, item, full):
    comment = author_comment(item, row["login"])
    return ((full and row.get("assignmentChecked") != core.today())
            or bool(comment and comment != row.get("assignmentComment")))


def assignment_queue(db):
    return [dict(issue=r["issue"], pr=r["pr"], login=r["login"], checked=r.get("assignmentChecked"))
            for r in waiting(db)]


def retry_assignments(db, *, full=False, enroll=None):
    """Only previously verified links. Never rerun notices, classification or UI transfer."""
    results = []
    for row in list(waiting(db, legacy=enroll is not None)):
        n, p, login = row["issue"], row["pr"], row["login"]
        if enroll is not None:
            if [n, p] not in enroll:
                continue
        elif not due(row, core.get_item(db, n), full):
            continue
        result = dict(issue=n, pr=p, login=login)
        try:
            found, _ = core.fetch_many([n, p])
            item, pr = found.get(n), found.get(p)
            if (not item or not pr or item["state"] != "OPEN" or pr["state"] != "OPEN"
                    or not all(admission.ready(db, x) for x in (item, pr))
                    or (pr.get("author") or {}).get("login") != login
                    or not re.fullmatch(r"[a-zA-Z0-9-]{1,39}", login) or pr["author"].get("__typename") != "User"
                    or not allowed(db, pr, kv_get(db, "prDiscovery", {}))
                    or n not in references(pr) or signature(pr, True) != row["signature"]):
                results.append(dict(result, status="deferred"))
                continue
            action = assignment(f"{admission.ROOT}/issues/{n}", login, True,
                                kv_get(db, f"issueAssigned:{n}:{login}"))
            if action == "add":
                if core.api("user")["login"] != "tisfeng":
                    raise ValueError("Verify maintainer identity")
                write_assignment(db, n, login, action)
            checkpoint(row, item, action)
            kv_put(db, key(n, p), row)
            db.commit()
            results.append(dict(result, status=action))
        except (core.ApiError, OSError, ValueError, subprocess.SubprocessError) as exc:
            results.append(dict(result, status="retry", error=type(exc).__name__))
    return results


def run(db, req):
    if trigger() == "daily":
        raise ValueError("Read-only digest")
    if not manual_trigger():
        patrol = kv_get(db, "patrol") or {}
        if not patrol.get("id") or patrol["id"] != req.get("id") or os.getenv("EASYDICT_MAINTENANCE") != "1":
            raise ValueError("Active patrol required")
    if "enrollAssignments" in req:
        if not manual_trigger() or not isinstance(req["enrollAssignments"], list) or core.api("user")["login"] != "tisfeng":
            raise ValueError("Manual enrollment only")
        return dict(assignments=retry_assignments(db, enroll=req["enrollAssignments"]))
    if "pr" not in req:
        return dict(pending=list(pending(db)))
    n, p = (core._parse_positive_number(req[k]) for k in ("issue", "pr"))
    rows = records(db, n)
    core.sync_numbers(db, sorted({n, p, *(r["pr"] for r in rows if r["active"])}))
    item, pr = core.get_item(db, n), core.get_item(db, p)
    if (not item or not pr or item["kind"] != "issue" or item["state"] != "OPEN"
            or pr["kind"] != "pullRequest" or pr["state"] not in ("OPEN", "CLOSED", "MERGED")
            or not all(admission.ready(db, x) for x in (item, pr))
            or not allowed(db, pr, admission.policy()) or pr["headRefOid"] != req["head"]):
        raise ValueError("Verify admission, protection and current head")
    old = kv_get(db, key(n, p), {})
    linked = n in references(pr)
    sig = signature(pr, linked)
    if old.get("signature") == sig and not transfer_due(db, item, pr, old) and not (manual_trigger() and req.get("reassess")):
        return dict(skipped=p, receipt=old.get("receipt"))
    coverage = req["coverage"]
    if (coverage not in ("direct", "partial", "reference") or not req["evidence"].strip()
            or not linked and (not old or coverage != "reference")):
        raise ValueError("Verify the Issue, link and actual diff")
    event = transition(pr, old, coverage)
    active = pr["state"] == "OPEN" and coverage != "reference"
    login = (pr.get("author") or {}).get("login", "")
    if not re.fullmatch(r"[a-zA-Z0-9-]{1,39}", login) or pr["author"].get("__typename") != "User":
        raise ValueError("Verify PR author")
    others = [r for r in rows if r["pr"] != p and r["active"]]
    if any(not core.get_item(db, r["pr"]) for r in others):
        raise ValueError("Check other PRs first")
    states = core.classification(item)[0]
    target = None
    managed = f"issuePRLabel:{n}"
    if not (states & {"needs decision", "need more info", "pending closure", "fixed in next release"}
            or core.summary(db, n)["awaiting_release"] or n in core.active_tasks(db)
            or core.development_active(core.current_task(db, n))):
        if active:
            target = "in progress"
        elif (old.get("active") and not others and states == {"in progress"} and event != "merged"
              and not kv_get(db, f"prHandoff:{n}") and kv_get(db, managed)):
            if (core.latest_label_event(n, "in progress") or {}).get("id") == kv_get(db, managed):
                target = "needs triage"
    delta = core.label_plan(item, dict(state=target) if target else {})
    transfer = target == "in progress" and coverage == "direct" and queued(db, pr)
    if transfer and core.ui_labeled(item):
        delta["remove"].append(core.UI_LABEL)
        delta["final"].remove(core.UI_LABEL)
    if delta["add"] or delta["remove"]:
        core.guard(db, item, dict(delta, op="labels"))
    path = f"{admission.ROOT}/issues/{n}"
    owner = f"issueAssigned:{n}:{login}"
    owned = kv_get(db, owner)
    action = "keep"
    if (active and not old.get("active")) or (old.get("active") and not active and event != "merged"
                                             and not any(r["login"] == login for r in others)):
        action = assignment(path, login, active, owned)
    generation = old.get("generation", 0) + int(event != "unchanged")
    marker = (f"<!-- easydict-linked-pr:{p}:issue:{n} -->" if event == "opened" and not old
              else f"<!-- issue-pr:{n}:{p}:{generation}:{event} -->")
    receipt = req.get("reuse")
    body = req.get("body", "").strip()
    if event in ("reference", "unchanged"):
        body, receipt = "", old.get("receipt")
    else:
        for note in item["comments"]:
            if core._sender(note) and note["body"].rstrip().endswith(marker):
                receipt = note["url"]
                break
        if receipt:
            if not any(m["url"] == receipt and (core._sender(m) or (m.get("author") or {}).get("login") == login
                       or m.get("authorAssociation") in ("MEMBER", "COLLABORATOR", "OWNER", "CONTRIBUTOR")
                       or any(r["login"] == (m.get("author") or {}).get("login") for r in others))
                       and re.search(rf"(?:#|/pull/){p}\b", m["body"]) for m in item["comments"]):
                raise ValueError("Confirm equivalent Issue comment")
            body = ""
        elif pr["url"] not in body or "<!--" in body or core.OWNER_MENTION.search(body):
            raise ValueError("Provide a concise factual PR update with direct link")
    plan = dict(issue=n, pr=p, login=login, event=event, active=active, signature=sig, generation=generation,
                coverage=coverage, evidence=req["evidence"], receipt=receipt)
    preview = dict(plan=plan, assignment=action, labels=delta, body=body)
    token = core.digest([preview, core.fingerprint(item, True), core.fingerprint(pr, True), rows])
    if not req.get("approved"):
        return dict(preview, token=token)
    if req["approved"] != token or core.api("user")["login"] != "tisfeng":
        raise ValueError("Stale or unauthorized link plan")
    if body:
        plan["receipt"] = outreach.send(db, item, body + "\n\n" + marker, marker)["url"]
    elif receipt and any(core._sender(m) == "easydict-bot" and m["url"] == receipt
                         and m["body"].rstrip().endswith(marker) for m in item["comments"]):
        outreach.reconcile(db, marker, n, receipt)
    if action in ("add", "remove"):
        write_assignment(db, n, login, action)
        db.commit()
    if delta["add"] or delta["remove"]:
        item = core.apply_plan(db, item, dict(action=delta), path)
        core._upsert_item(db, item, fetched=True)
        if not core.observed(item, delta | {"op": "labels"})["matched"]:
            raise ValueError("Recheck Issue labels")
        if "in progress" in delta["add"]:
            kv_put(db, managed, (core.latest_label_event(n, "in progress") or {}).get("id"))
    if transfer:
        plan["previousUI"] = kv_get(db, f"uiPending:{n}")
        db.execute("DELETE FROM kv WHERE key=?", (f"uiPending:{n}",))
    if queued(db, pr):
        plan["uiChecked"] = core.digest(kv_get(db, f"uiPending:{n}"))
    if event == "unchanged":
        plan["event"] = old["event"]
    plan.update(date=core.today(), assignment=action)
    if active and old.get("active"):
        plan.update({k: v for k, v in old.items() if k.startswith("assignment")})
    elif action == PENDING:
        checkpoint(plan, item, action)
    kv_put(db, key(n, p), plan)
    if event not in ("reference", "unchanged"):
        kv_put(db, f"issuePRHistory:{n}:{p}:{generation}", plan)
    return plan

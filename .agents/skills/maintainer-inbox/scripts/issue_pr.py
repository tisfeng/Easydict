"""Human/agent verified Issue coverage, independent of PR admission and release."""
import json
import os
import re
import subprocess
import time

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


allowed = core.admitted


def queued(db, pr):
    task = kv_get(db, f"uiPending:{pr['number']}") or {}
    return core.ui_labeled(pr) and bool(task.get("head")) and task["head"] == pr.get("headRefOid")


def transfer_due(db, item, pr, previous):
    return (previous.get("active") and previous["coverage"] == "direct"
            and core.ui_labeled(item) and queued(db, pr)
            and core.digest(kv_get(db, f"uiPending:{item['number']}")) != previous.get("uiChecked"))


def pending(db, scope=None):
    """Keep removed links, and find incoming PRs even for an Issue-only event."""
    config = kv_get(db, "prDiscovery", {})
    pairs, links = {}, {}
    for key_name, in db.execute("SELECT key FROM kv WHERE key GLOB 'issuePR:*'"):
        _, n, p = key_name.split(":")
        n, p = int(n), int(p)
        if scope is None or n in scope or p in scope:
            pairs.setdefault(p, set()).add(n)
    # Only Issue events need reverse lookup. Read bodies without reviews or files.
    query = """SELECT number,json_extract(item_json,'$.body') FROM items WHERE kind='pullRequest'
               AND (state='OPEN' OR EXISTS(SELECT 1 FROM kv WHERE key='linkTransition:' || items.number))"""
    params = ()
    if scope is not None:
        scope = set(scope)
        if not any((core.get_item(db, n) or {}).get("kind") == "issue" for n in scope):
            query += " AND number IN (SELECT value FROM json_each(?))"
            params = (core.encode(sorted(scope)),)
    for p, body in db.execute(query, params):
        refs = links[p] = references(dict(body=body))
        selected = refs if scope is None or p in scope else refs.intersection(scope)
        if selected:
            pairs.setdefault(p, set()).update(selected)
    for p, numbers in sorted(pairs.items()):
        pr = core.get_item(db, p)
        if (not numbers or not pr or pr["state"] == "GONE" or not allowed(db, pr, config)
                or not admission.ready(db, pr)):
            continue
        refs = links[p] if p in links else references(pr)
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


def snapshot(users, events, login):
    manual = 0
    last = {}
    for e in events:
        if e["event"] not in ("assigned", "unassigned"):
            continue
        # REST actor can be the assignee even for assignments performed by our App.
        bot = (e.get("assigner") or {}).get("login") == "easydict-bot[bot]"
        if not bot:
            manual = e["id"]
        last[(e.get("assignee") or {}).get("login")] = dict(
            id=e["id"], bot=bot, present=e["event"] == "assigned")
    # Other verified PR authors may join or leave independently.
    users = sorted(u for u in users if u == login or not (last.get(u, {}).get("bot") and last[u]["present"]))
    return dict(users=users, manual=manual, last=last.get(login))


def observe(path, login):
    events = []
    page = 1
    while True:
        batch = core.api(f"{path}/events?per_page=100&page={page}")
        events.extend(batch)
        if len(batch) < 100:
            break
        page += 1
    return snapshot([u["login"] for u in core.api(path)["assignees"]], events, login)


def owner_key(n, login):
    return f"issueAssigned:{n}:{login}"


def ownership(owner, state, login):
    """A lost response is never permission to send the mutation again."""
    last = state["last"]
    present = login in state["users"]
    if isinstance(owner, dict) and "intent" in owner:
        before = owner["before"]
        if state["manual"] != before["manual"] or (last and not last["bot"] and last != before["last"]):
            return "manual"
        if not last or last == before["last"] or not last["bot"] or last["present"] != present:
            return "uncertain"
        if present != (owner["intent"] == "add"):
            return "manual"
        return "owned" if present else "removed"
    if owner:
        if not present or not last or not last["bot"] or not last["present"]:
            return "manual"
        if owner is True:  # Legacy receipt. Never undo a later manual change.
            return "manual" if state["manual"] else "owned"
        return "owned" if owner == state else "manual"
    return "free"


def decision(owner, state, login, active, baseline):
    status = ownership(owner, state, login)
    if status in ("manual", "uncertain"):
        return status
    if status == "free" and baseline is not None and baseline != state:
        return "manual"
    if not active:
        return "remove" if status == "owned" else "keep"
    if login in state["users"]:
        return "keep"
    last = state["last"]
    if (baseline is not None and baseline != state) or (last and not last["bot"]):
        return "manual"
    return "add"


def assignment(db, n, login, active, baseline=None):
    path = f"{admission.ROOT}/issues/{n}"
    state = observe(path, login)
    owner = kv_get(db, owner_key(n, login))
    action = decision(owner, state, login, active, baseline)
    if action == "add":
        try:
            core.api(path + "/assignees/" + login)
        except core.ApiError as exc:
            if exc.status != 404 or "cannot be assigned to this issue" not in str(exc).lower():
                raise
            action = PENDING
    return action, state, owner


def stage_link(db, plan):
    # Persist the verified source and notice with the intent. An unfinished link
    # must remain discoverable even when the PR closes or drops its reference.
    n, p = plan["issue"], plan["pr"]
    row = dict(plan, assignment="unconfirmed", signature=None, date=core.today())
    kv_put(db, key(n, p), row)
    kv_put(db, f"issuePRHistory:{n}:{p}:{plan['generation']}", row)


def apply_assignment(db, n, login, action, state, owner, plan=None):
    key = owner_key(n, login)
    if action == "uncertain":
        raise ValueError("Unconfirmed assignment mutation")
    if action not in ("add", "remove"):
        if isinstance(owner, dict) and "intent" in owner:
            kv_put(db, key, state if ownership(owner, state, login) == "owned" else False)
        return action
    path = f"{admission.ROOT}/issues/{n}"
    bot = core.comment_bot.installation_token(core.api, core.ROOT, "issue")
    intent = dict(intent=action, before=state)
    # Serialize manual and webhook writers even if both previewed the same version.
    db.execute("INSERT OR IGNORE INTO kv VALUES (?,?)", (key, "null"))
    if kv_get(db, key) != owner:
        raise ValueError("Assignment receipt changed")
    if observe(path, login) != state:
        return "manual"
    if action == "add" and plan is not None:
        stage_link(db, plan)
    kv_put(db, key, intent)
    db.commit()
    core.api(path + "/assignees", {"assignees": [login]}, "POST" if action == "add" else "DELETE", bearer=bot)
    after = observe(path, login)
    status = ownership(intent, after, login)
    if status == "uncertain":
        raise ValueError("Recheck assignees and assignment event")
    db.execute("UPDATE kv SET value=? WHERE key=? AND value=?",
               (core.encode(after if status == "owned" else False), key, core.encode(intent)))
    db.commit()
    return "manual" if status == "manual" else action


def watermark(item, row):
    previous = row.get("assignmentWatermark", {})
    stamp = previous.get("at", "")
    ids = set(previous.get("ids", []))
    for m in item["comments"]:
        author = m.get("author") or {}
        if author.get("__typename") != "User" or author["login"] != row["login"]:
            continue
        at = m.get("createdAt", "")
        if at > stamp:
            stamp, ids = at, set()
        if at == stamp:
            ids.add(m["id"])
    return dict(at=stamp, ids=sorted(ids))


def checkpoint(row, item, action, state=None):
    mark = watermark(item, row)
    for k in list(row):
        if k.startswith("assignment"):
            del row[k]
    row.update(assignment=action, assignmentChecked=core.today())
    if action == PENDING:
        row.update(assignmentReason="GitHub 404: User cannot be assigned to this issue.",
                   assignmentWatermark=mark, assignmentBaseline=state)


def defer(row, reason):
    attempt = min(row.get("assignmentFailures", 0) + 1, 4)
    row.update(assignmentFailures=attempt, assignmentError=reason, assignmentChecked=core.today(),
               assignmentRetry=int(time.time()) + (300, 900, 3600, 3600)[attempt - 1])


def legacy_wait(db, row):
    if row.get("assignment") == "ineligible":
        return True
    # Older silent PR refreshes replaced the eligibility result with "keep".
    if row.get("assignment") != "keep" or row.get("assignmentChecked"):
        return False
    history = kv_get(db, f"issuePRHistory:{row['issue']}:{row['pr']}:{row.get('generation')}", {})
    return history.get("assignment") == "ineligible" and history.get("login") == row["login"]


def waiting(db, *, legacy=False, scope=None):
    rows = ((json.loads(raw) for raw, in db.execute("SELECT value FROM kv WHERE key GLOB 'issuePR:*'"))
            if scope is None else (row for n in set(scope) for row in records(db, n)))
    for row in rows:
        if not row.get("active") or (scope is not None and row["issue"] not in scope):
            continue
        if not (legacy_wait(db, row) if legacy else row.get("assignment") == PENDING):
            continue
        item, pr = (core.get_item(db, row[k]) for k in ("issue", "pr"))
        if (item and pr and item["state"] == pr["state"] == "OPEN" and row["issue"] in references(pr)
                and row.get("coverage") in ("direct", "partial")):
            yield row


def due(row, item, full):
    daily = full and row.get("assignmentChecked") != core.today()
    if row.get("assignmentRetry"):
        return time.time() >= row["assignmentRetry"] and (row["assignmentFailures"] < 4 or daily)
    mark = watermark(item, row)
    return daily or bool(mark["ids"] and mark != row.get("assignmentWatermark")
                         and mark["ids"] != [row.get("assignmentComment")])


def assignment_queue(db):
    return [dict(issue=r["issue"], pr=r["pr"], login=r["login"], checked=r.get("assignmentChecked"),
                 error=r.get("assignmentError"), retry=r.get("assignmentRetry"))
            for r in waiting(db)]


def retry_assignments(db, *, full=False, enroll=None, scope=None):
    """Only previously verified links. Never rerun notices, classification or UI transfer."""
    results = []
    for row in list(waiting(db, legacy=enroll is not None, scope=scope)):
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
                defer(row, "deferred")
                result.update(status="deferred")
            else:
                baseline = row.get("assignmentBaseline")
                action, state, owner = assignment(db, n, login, True, baseline)
                if not baseline and state["manual"] and action in ("add", PENDING):
                    action = "manual"
                if action == "add" and core.api("user")["login"] != "tisfeng":
                    raise ValueError("Verify maintainer identity")
                action = apply_assignment(db, n, login, action, state, owner)
                checkpoint(row, item, action, state)
                result.update(status=action)
        except (core.ApiError, OSError, ValueError, subprocess.SubprocessError) as exc:
            defer(row, type(exc).__name__)
            result.update(status="retry", error=type(exc).__name__)
        kv_put(db, key(n, p), row)
        db.commit()
        results.append(result)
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
    scope = patrol["numbers"] if not manual_trigger() and patrol.get("realtime") else None
    if "pr" not in req:
        return dict(pending=list(pending(db, scope)))
    if scope is not None and req["pr"] not in scope and req["issue"] not in scope:
        raise ValueError("Outside realtime batch")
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
    action, state, owner = "keep", None, None
    recovering = old.get("assignment") == "unconfirmed"
    if (active and (not old.get("active") or recovering)) or (old.get("active") and not active and event != "merged"
                                             and not any(r["login"] == login for r in others)):
        action, state, owner = assignment(db, n, login, active, old.get("assignmentBaseline"))
        if active and old.get("assignment") == "manual":
            action = "manual"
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
    token = core.digest([preview, core.fingerprint(item, True), core.fingerprint(pr, True), rows, state, owner])
    if not req.get("approved"):
        return dict(preview, token=token)
    if req["approved"] != token or core.api("user")["login"] != "tisfeng":
        raise ValueError("Stale or unauthorized link plan")
    if body:
        plan["receipt"] = outreach.send(db, item, body + "\n\n" + marker, marker)["url"]
    elif receipt and any(core._sender(m) == "easydict-bot" and m["url"] == receipt
                         and m["body"].rstrip().endswith(marker) for m in item["comments"]):
        outreach.reconcile(db, marker, n, receipt)
    if state is not None:
        action = apply_assignment(db, n, login, action, state, owner, plan)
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
    if active and old.get("active") and not recovering:
        plan.update({k: v for k, v in old.items() if k.startswith("assignment")})
    elif not active:
        if old.get("assignment") == "manual":
            plan["assignment"] = "manual"
        if old.get("assignmentBaseline"):
            plan["assignmentBaseline"] = old["assignmentBaseline"]
    elif action == PENDING:
        checkpoint(plan, item, action, state)
    kv_put(db, key(n, p), plan)
    if event not in ("reference", "unchanged") or (recovering and active):
        kv_put(db, f"issuePRHistory:{n}:{p}:{generation}", plan)
    return plan

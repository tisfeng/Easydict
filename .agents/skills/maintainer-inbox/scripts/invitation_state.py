"""Project confirmed PR invitations onto Issue work, without granting PR access."""
from datetime import datetime, timedelta, timezone
import json

import inbox as core
import pr_admission as admission
from inbox import kv_get, kv_put


def grants(db, n):
    for raw, in db.execute("SELECT value FROM kv WHERE key GLOB ?", (f"prGrant:{n}:*",)):
        row = json.loads(raw)
        receipt = kv_get(db, "prCommand:" + row["command"])
        if row["op"] == "invite" and isinstance(receipt, str) and receipt.startswith("https://"):
            yield row, receipt


def related(db, n):
    numbers = set(kv_get(db, f"prHandoff:{n}", {}).get("prs", []))
    since = "9999"
    for row, _ in grants(db, n):
        since = min(since, row["at"])
        if pr := kv_get(db, "prUsed:" + row["command"]):
            numbers.add(pr)
    for number, body in db.execute("""
            SELECT number, json_extract(item_json,'$.body') FROM items WHERE kind='pullRequest' AND
            (state='OPEN' OR (state='MERGED' AND json_extract(item_json,'$.mergedAt') >= ?
            AND EXISTS(SELECT 1 FROM kv WHERE key='prAdmitted:' || items.number)))""", (since,)):
        if str(n) in (body or ""):
            try:
                if n in admission.linked(dict(body=body)):
                    numbers.add(number)
            except ValueError:
                continue
    return sorted(numbers)


def projection(db, item, now, *, decline=None):
    """Only manage a wait we own. An unrelated PR or a human reassignment wins."""
    n = item["number"]
    prior = kv_get(db, f"prHandoff:{n}", {})
    states, _ = core.classification(item)
    if (item["kind"] != "issue" or item["state"] != "OPEN" or not admission.ready(db, item)
            or n in core.active_tasks(db) or core.development_active(core.current_task(db, n))
            or kv_get(db, f"prPending:{n}") or core.summary(db, n)["awaiting_release"]
            or states & {"pending closure", "needs decision", "need more info"}):
        return
    waiting, used = [], set()
    rows = list(grants(db, n))
    if not rows and not prior:
        return
    for row, receipt in rows:
        command = row["command"]
        if pr := kv_get(db, "prUsed:" + command):
            used.add(pr)
            continue
        if row.get("withdrawn") or row.get("invalidated") or command == decline:
            continue
        if not admission.current_command(row["at"], now, item.get("closedAt")):
            continue
        if command.startswith("label:"):
            if not admission.has_invitation_label(item):
                continue
        elif not any(c["id"] == command and verb == "invite" for c, verb, _ in admission.commands(item, row["at"])):
            continue
        # Older receipts predate role tracking or arrived before the direction was recorded.
        if admission.collaboration_source(db, item, row):
            continue
        expiry = datetime.fromisoformat(row["at"]) + timedelta(days=30)
        waiting.append(dict(login=row["login"], uid=row["uid"], command=command,
                            expires=expiry.isoformat(), receipt=receipt))
    if not waiting and not prior and not used and not decline:
        return
    # A claim can survive replacement of its grant by a later command.
    used.update(prior.get("prs", []))
    prs, merged = [], []
    for number in related(db, n):
        pr = core.get_item(db, number)
        if not pr or pr["state"] == "GONE":
            return
        link = kv_get(db, f"issuePR:{n}:{number}")
        if pr["state"] in ("OPEN", "MERGED"):
            if not link:
                return  # Admission alone does not establish coverage.
            if link["coverage"] == "reference":
                continue
        if number not in used and not link and not kv_get(db, f"prAdmitted:{number}"):
            return
        if pr["state"] == "MERGED":
            if not prior and not waiting and core.AWAITING_PR not in states:
                return
            merged.append(number)
        if pr["state"] in ("OPEN", "MERGED"):
            prs.append(number)
    if "in progress" in states and not prior and not prs:
        return
    if prior and states and not states.intersection({prior["target"], core.AWAITING_PR, "in progress" if prs else "needs triage"}):
        return
    if not prs and not waiting and not prior and not decline and core.AWAITING_PR not in states:
        return
    target = "in progress" if prs else core.AWAITING_PR if waiting else "needs triage"
    return dict(number=n, target=target, invitations=[] if prs else sorted(waiting, key=lambda x: x["uid"]),
                prs=prs, merged=merged)


def changed(db, item, plan):
    n = item["number"]
    return (plan != kv_get(db, f"prHandoff:{n}") or core.classification(item)[0] != {plan["target"]}
            or (not plan["prs"] and (core.ui_labeled(item) or kv_get(db, f"uiPending:{n}"))))


def tracked(db):
    return {int(key.split(":")[1]) for key, in db.execute(
        "SELECT key FROM kv WHERE key GLOB 'prGrant:*' OR key GLOB 'prHandoff:*'")}


def candidates(db, scope=None):
    numbers = tracked(db)
    for n in sorted(numbers if scope is None else numbers.intersection(scope)):
        item = core.get_item(db, n)
        if not item:
            continue
        plan = projection(db, item, datetime.now(timezone.utc))
        if plan and changed(db, item, plan):
            yield n


def record(db, item, plan):
    n = item["number"]
    target = plan["target"]
    if core.classification(item)[0] != {target} or (not plan["prs"] and core.ui_labeled(item)):
        raise ValueError("Invitation status not confirmed")
    # The owner goal is transient. Keep the confirmed role on the original grant.
    for row, _ in list(grants(db, n)):
        if not row.get("collaboration") and (source := admission.collaboration_source(db, item, row)):
            kv_put(db, f"prGrant:{n}:{row['uid']}", dict(row, collaboration=source))
    # Preserve the evidence but never replay stale UI requests when a grant expires.
    previous = kv_get(db, f"uiPending:{n}")
    entry = dict(number=n, version=core.discussion_version(item), date=core.today(),
                 expectedState=target, state="author" if target == core.AWAITING_PR else "shown",
                 reason="Invitation handoff: " + target, handoff=plan, progress="unchanged")
    entry["previousInvitations"] = kv_get(db, f"prHandoff:{n}", {}).get("invitations", [])
    if previous:
        entry["previousUI"] = previous
    db.execute("INSERT INTO decisions(number,entry_json) VALUES (?,?)", (n, core.encode(entry)))
    if not plan["prs"]:
        db.execute("DELETE FROM kv WHERE key=?", (f"uiPending:{n}",))
    db.execute("UPDATE items SET decision_state=?,decision_until=NULL,pending_manual=0,wake=? WHERE number=?",
               (entry["state"], int(target == "needs triage" or bool(plan["merged"])), n))
    if target == "needs triage":
        db.execute("DELETE FROM kv WHERE key=?", (f"prHandoff:{n}",))
    else:
        kv_put(db, f"prHandoff:{n}", plan)


def run(db, req):
    """Preview/approve only the status delta. A failed readback never resends an invite."""
    n = core._parse_positive_number(req["number"])
    item = admission.fresh(db, n)
    numbers = related(db, n)
    if numbers:
        core.sync_numbers(db, numbers)
    versions = [core.fingerprint(core.get_item(db, number), True) for number in numbers]
    withdrawal = req.get("decline")
    command = None
    if withdrawal:
        comment = next((c for c in item["comments"] if c.get("url") == withdrawal), None)
        author = (comment or {}).get("author") or {}
        declined = next((t for t, _ in grants(db, n) if author.get("__typename") == "User"
                       and t["login"] == author["login"] and comment["createdAt"] >= t["at"]
                       and not kv_get(db, "prUsed:" + t["command"])), None)
        if not declined or not req.get("reason", "").strip():
            raise ValueError("Confirm the invitee's explicit withdrawal with evidence")
        command = declined["command"]
    now = datetime.now(timezone.utc)
    plan = projection(db, item, now, decline=command)
    if not plan or (not withdrawal and not changed(db, item, plan)):
        return dict(skipped=n)
    if admission.needs_invitation(db, item, kv_get(db, "prDiscovery", {"mode": "invite-only", "since": ""})):
        raise ValueError("Process outstanding commands first")
    for ticket in plan["invitations"]:
        if not admission.grant(db, item, ticket["uid"], now):
            # A superseded label or a close/reopen invalidates the old handoff.
            key = f"prGrant:{n}:{ticket['uid']}"
            kv_put(db, key, dict(kv_get(db, key), invalidated=True))
            return dict(skipped=n, prInvitations=admission.refresh_invitations(db))
    delta = core.label_plan(item, dict(state=plan["target"]))
    if not plan["prs"] and core.ui_labeled(item):
        delta["remove"].append(core.UI_LABEL)
        delta["final"].remove(core.UI_LABEL)
    if plan["prs"]:
        core.guard(db, item, dict(delta, op="labels"))
    token = core.digest([plan, versions, delta, withdrawal, req.get("reason"), core.fingerprint(item, True)])
    if not req.get("approved"):
        return dict(plan=plan, labels=delta, token=token)
    if req["approved"] != token or core.api("user")["login"] != "tisfeng":
        raise ValueError("Stale or unauthorized invitation handoff")
    if withdrawal:
        kv_put(db, f"prGrant:{n}:{declined['uid']}", dict(declined, withdrawn=withdrawal, reason=req["reason"]))
        db.commit()  # Keep confirmed withdrawal even if label readback fails.
    if delta["add"] or delta["remove"]:
        core.verify_review_transition(item, dict(delta, op="labels"))
        live = core.apply_plan(db, item, dict(action=delta), f"{admission.ROOT}/issues/{n}")
        core._upsert_item(db, live, fetched=True)
        item = live
        if not admission.ready(db, item):
            raise ValueError("Issue changed during invitation handoff")
    record(db, item, plan)
    admission.refresh_invitations(db)
    return plan


def daily(db, day):
    """Read-only Shanghai digest. Report transitions and the last three days only."""
    from maintenance_time import shanghai_day
    changes = {}
    for n, raw in db.execute("SELECT number,entry_json FROM decisions WHERE "
                             "json_extract(entry_json,'$.date')=? AND json_extract(entry_json,'$.handoff') IS NOT NULL "
                             "ORDER BY id", (day,)):
        entry = json.loads(raw)
        plan = entry["handoff"]
        history = changes.get(n, {}).get("changes", [])
        history.append(dict(previous=entry["previousInvitations"], current=plan["invitations"], target=plan["target"]))
        changes[n] = dict(plan, changes=history)
    for raw, in db.execute("SELECT value FROM kv WHERE key GLOB 'prHandoff:*'"):
        row = json.loads(raw)
        n = row["number"]
        if any(shanghai_day(datetime.fromisoformat(t["expires"]) - timedelta(days=3)) <= day
               for t in row["invitations"]):
            changes.setdefault(n, row)
    return {n: row for n, row in changes.items()
            if (item := core.get_item(db, n)) and item["state"] == "OPEN" and not core.hard_hold(db, item)}

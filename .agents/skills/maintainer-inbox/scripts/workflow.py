"""Persistent maintenance operations. Called under the inbox file lock."""
from datetime import date, datetime, timedelta, timezone
import json
import os
import re
import time
import subprocess
import runpy
from pathlib import Path
from uuid import uuid4
from zoneinfo import ZoneInfo

import inbox as core
import issue_quality as quality
import coordination as coord
from maintenance_time import manual_trigger, patrol_slot, task_mode as mode
import contribution
import policy
import branch_update
import reviewer_invites
import merge_issues
import closure_check
from inbox import active_tasks, kv_get, kv_put, now_iso, fingerprint

is_task_name = runpy.run_path(str(Path(__file__).resolve().parents[2] / "git-commit/scripts/branch_name.py"))["is_task_name"]

PRIORITY = core.PRIORITY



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
    opened, dirty = core._collect_changed_open_numbers(db, "issue", False)
    numbers.update(dirty)
    numbers.update(n for n, in db.execute("SELECT number FROM items WHERE kind='issue' AND state='OPEN'") if n not in opened)
    numbers.update(n for n, raw in db.execute("SELECT number,labels_json FROM items WHERE kind='pullRequest' AND state='OPEN'")
                   if {"needs triage", "needs review", "needs maintainer", "needs author", "in progress"}.intersection(json.loads(raw)) or n not in open_prs)
    numbers.update(int(n) for n, v in entries(db, "notice:") if v)
    result = core.sync_numbers(db, sorted(numbers))
    result["issueProgress"] = issue_progress(db)
    result.update(branch_report(db, branches))
    result.update(audit(db))
    total = db.execute("SELECT COUNT(*) FROM items WHERE state='OPEN'").fetchone()[0]
    rows = kv_get(db, "branchSnapshot")["rows"]
    current = dict(at=now_iso(), total=total,
                   clean=[n for n, row in rows.items() if row["mergeable"] == "MERGEABLE"],
                   conflicts=[n for n, row in rows.items() if row["mergeable"] == "CONFLICTING"])
    last = kv_get(db, "lastInventory")
    if not last or last["at"][:10] != current["at"][:10]:
        kv_put(db, "inventoryBaseline", last or current)
    kv_put(db, "lastInventory", current)
    result["manualReviews"] = manual_queue(db)
    result["reviewReady"] = []
    result["openReviewThreads"] = {}
    for n in sorted(open_prs):
        pr = core.get_item(db, n)
        if not pr or core.protected(db, pr):
            continue
        if rows.get(str(n), {}).get("mergeable") == "MERGEABLE" and reviewer_invites.gate(db, pr):
            result["reviewReady"].append(n)
        pending = [t for t in pr["reviewThreads"] if not t["isResolved"]]
        if pending:
            author = pr["author"]["login"] if pr.get("author") else None
            replied = sum(any(author and (c.get("author") or {}).get("login") == author
                              for c in t["comments"][1:]) for t in pending)
            result["openReviewThreads"][str(n)] = dict(open=len(pending), authorReplied=replied)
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
        if target not in allowed:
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


def patrol_status(db):
    current = kv_get(db, "patrol")
    pending = kv_get(db, "pendingSlot", 0)
    now = time.time()
    return dict(pending=pending, covered=kv_get(db, "coveredSlot", 0),
                overdue=bool(pending and now - pending >= 3600),
                checkOwner=current["id"] if current and now - current["started"] >= 3600 else None,
                lastFailure=kv_get(db, "slotFailure"))


def patrol(db, req):
    """Serialize whole patrols across CLI calls, never steal an unfinished run."""
    current = kv_get(db, "patrol")
    if req["op"] == "begin":
        interval = core._parse_positive_number(req["fullAfter"])
        now = time.time()
        if req.get("scheduled") is True:
            if "wake" in req or "retrySlot" in req:
                raise ValueError("Scheduled patrol cannot claim an event")
            if not core.request_full(db, patrol_slot(now)):
                return dict(skipped="covered", schedule=patrol_status(db))
        pending = kv_get(db, "pendingSlot", 0)
        if "retrySlot" in req and (not pending or req["retrySlot"] != pending or "wake" in req):
            return dict(skipped="stale")
        if current:
            return dict(busy=current, schedule=patrol_status(db))
        cooling = pending and now < kv_get(db, "slotCooldown", 0)
        if cooling and (req.get("scheduled") is True or "retrySlot" in req):
            return dict(skipped="cooldown", schedule=patrol_status(db))
        full = req.get("full") is True or (not cooling and (
            bool(pending) or now - kv_get(db, "lastFullStart", 0) >= interval))
        current = dict(mode=mode(), id=uuid4().hex, at=now_iso(), started=int(time.time()), full=full)
        event = kv_get(db, "webhook")
        if "wake" in req:
            if not event or event.get("completed") or not req["wake"] or req["wake"] != event.get("wake"):
                raise ValueError("Unknown or stale webhook wake")
            needs_scan = event["scan"] and event.get("received", now) >= kv_get(db, "lastFullStart", 0)
            current.update(deliveries=event["ids"], numbers=event["numbers"], full=full or needs_scan)
        current["qualityDue"] = [int(n) for n, warning in entries(db, "qualityWarning:")
                                 if warning["deadline"] <= current["started"]
                                 and (item := core.get_item(db, int(n))) and item["state"] == "OPEN"
                                 and not core.protected(db, item)]
        current["codexDue"] = [int(n) for n, clock in entries(db, "codex:")
                               if clock.get("waiting") and clock.get("nextCheck", clock["deadline"]) <= current["started"]]
        if not current["full"] and core.branch_check_due(db, current["started"]):
            rows = []
            _, changed = core._collect_changed_open_numbers(db, "pullRequest", False, rows)
            current.update(core.sync_numbers(db, changed))
            current.update(branch_report(db, rows))
        if not kv_get(db, "qualitySince"):
            kv_put(db, "qualitySince", current["at"])
        # Persist the fallback once, even for legacy entries with no label history.
        for n in core.verification_candidates(db, include_blocked=True):
            pending = kv_get(db, f"uiPending:{n}")
            if not pending.get("since"):
                kv_put(db, f"uiPending:{n}", dict(pending, since=ui_since(db, n, pending)))
        kv_put(db, "patrol", current)
        return current
    if not current or current["id"] != req.get("id"):
        raise ValueError("Patrol ownership changed")
    if req.get("completed") is True and any(
            n in active_tasks(db) and core.current_task(db, n).get("step") == "reserve"
            for n in current.get("uiReserved", [])):
        raise ValueError("Dispatch UI verification: bind or cancel the outstanding reservation")
    if (req.get("completed") is True and current["mode"] == mode() == "normal"
            and not current.get("uiDispatched") and len(active_tasks(db)) < 3):
        ready = audit(db)["verifyFirst"]
        if ready:
            raise ValueError(f"Dispatch UI verification or record ui-blocked for {ready[0]} before completion")
    pending = kv_get(db, "pendingSlot", 0)
    if current.get("scanned") and req.get("completed") is True:
        kv_put(db, "lastFullStart", current["started"])
        # Cover a simultaneous heartbeat even if its begin arrives just after end.
        kv_put(db, "coveredSlot", max(pending, patrol_slot(current["started"]), kv_get(db, "coveredSlot", 0)))
        kv_put(db, "pendingSlot", 0)
    elif pending and current["full"]:
        kv_put(db, "slotRetry", 0)
        kv_put(db, "slotCooldown", time.time() + 600)
        kv_put(db, "slotFailure", dict(slot=pending, id=current["id"], at=now_iso()))
    if current.get("deliveries"):
        event = kv_get(db, "webhook")
        if event and current["deliveries"] == event["ids"]:
            if (req.get("completed") is True and req.get("handled") == event["numbers"]
                    and (not current["full"] or current.get("scanned"))):
                kv_put(db, "webhook", dict(event, completed=True))
            else:
                kv_put(db, "webhook", dict(event, after=time.time() + 600))
    kv_put(db, "wakeAfter", time.time() + 600)
    kv_put(db, "patrol", None)
    return dict(ended=current["id"], schedule=patrol_status(db), **audit(db))


def issue_progress(db):
    result = {}
    active = set(active_tasks(db))
    for n, raw, wake, manual, inflight, state, until in db.execute(
            "SELECT number,item_json,wake,pending_manual,inflight_token,decision_state,decision_until "
            "FROM items WHERE kind='issue' AND state='OPEN'"):
        item = json.loads(raw)
        if core.protected(db, item):
            continue
        labels = {label["name"] for label in item["labels"]}
        states = sorted(labels & core.ISSUE)
        priority = sorted(labels & PRIORITY)
        decision = bool(manual and states == ["needs decision"] and core.decision_current(db, n))
        pending = kv_get(db, f"uiPending:{n}")
        if inflight:
            action = "reconcile"
        elif reason := core.pause_reason(db, item):
            action = reason
        elif len(states) != 1 or len(priority) != 1 or core.placeholder(item["title"]):
            action = "classify"
        elif n in active:
            action = "inflight"
        elif state == "deferred" and (not until or until > core.today()) and not wake:
            action = "deferred"
        elif pending and state == "author" and not wake:
            action = "await_author"
        elif pending:
            action = "verify" if mode() == "normal" else "defer-ui"
        elif core.ui_labeled(item):
            action = "reconcile"
        elif core.attention(db, item) == "accepted" and states[0] in ("needs decision", "needs triage"):
            action = "advance"
        elif decision:
            action = "decision"
        elif wake or manual or states[0] in ("needs decision", "needs triage"):
            action = "reassess"
        else:
            action = states[0]
        result[n] = dict(action=action, states=states, priority=priority)
        if core.needs_quality_check(db, item):
            result[n]["quality"] = quality.evidence(item)
    return result


def outcomes(db, day):
    baseline = kv_get(db, "inventoryBaseline")
    last = kv_get(db, "lastInventory")
    inventory = None
    yesterday = (date.fromisoformat(day) - timedelta(days=1)).isoformat()
    if last and baseline and last["at"][:10] == day and baseline["at"][:10] in (yesterday, day):
        inventory = dict(start=baseline["at"], end=last["at"], net=last["total"] - baseline["total"],
                         clearedConflicts=sorted(int(n) for n in baseline["conflicts"] if n in last["clean"]))
    triaged = {n for n, raw in db.execute(
        "SELECT d.number,entry_json FROM decisions d JOIN items i ON i.number=d.number WHERE i.kind='issue'")
        if (entry := json.loads(raw)).get("date") == day and entry.get("triageEvidence") and entry.get("progress") != "pending"}
    verified = {int(n) for n, v in entries(db, "uiResult:") if v["at"][:10] == day and v["outcome"] == "verified"}
    merged = [n for n, stamp in db.execute(
        "SELECT number,json_extract(item_json,'$.mergedAt') FROM items WHERE state='MERGED'")
        if stamp and datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone(ZoneInfo("Asia/Shanghai")).date().isoformat() == day]
    return dict(inventory=inventory, triaged=sorted(triaged), uiVerified=sorted(verified), merged=sorted(merged))


def digest(db):
    import pr_admission
    day = core.today()
    actions = [json.loads(row[0]) for row in db.execute(
        "SELECT record_json FROM actions WHERE status='done' AND substr(json_extract(record_json,'$.verifiedAt'),1,10)=?", (day,))]
    return dict(date=day, autoClosedPRs=pr_admission.pending_report(db), outcomes=outcomes(db, day), **audit(db), outreach=[v for _, v in entries(db, "outreach:") if v["at"][:10] == day],
                codexReviews=coordination_status(db)["codexReviews"], mode=mode(), issueProgress=issue_progress(db), progress=progress(db), reported=kv_get(db, "report"), actions=[r for r in actions if r.get("resolution") == "executed"],
                schedule=patrol_status(db), conflictBacklog=conflict_backlog(db),
                recovered=[r for r in actions if r.get("resolution") != "executed"],
                branches=[v for _, v in entries(db, "verifiedBranch:") if v["verifiedAt"][:10] == day],
                read=sum(v["status"] == "read" and v["at"][:10] == day for _, v in entries(db, "gmail:")),
                tasks=[v for _, v in entries(db, "delivery:") if v["at"][:10] == day])


def pending_mail(db):
    mail = {}
    for mid, rec in entries(db, "gmail:"):
        if rec["status"] != "read":
            mail.setdefault(rec["status"], {}).setdefault(rec["number"], []).append(mid)
    return mail


def next_action(db, pr, branch=None, *, unknown=False):
    """Route work only. No transition here grants permission to write or merge."""
    n = pr["number"]
    state, until, locked, wake = db.execute(
        "SELECT decision_state,decision_until,inflight_token,wake FROM items WHERE number=?", (n,)).fetchone()
    task = kv_get(db, f"task:{n}", {})
    short = kv_get(db, f"follow:{n}", {})
    wait = kv_get(db, f"waiting:{n}", {})
    invite = kv_get(db, f"invitation:{n}", {})
    backup = kv_get(db, f"backup:{n}", {})
    if (locked or wait.get("progress") == "pending"
            or kv_get(db, f"branch:{n}", {}).get("status") == "pending"
            or any(v.get("status") in ("pending", "failed") or ("reminder" in v and not v["reminder"].get("receipt"))
                   for v in (invite, backup))):
        return "reconcile", "bot"
    if (branch and branch.get("mergeable") == "CONFLICTING" and core.mechanical_only(db, pr)
            and branch_update.eligibility(db, branch) == "conflict"):
        return ("inflight" if n in active_tasks(db) else "conflict"), "bot"
    if reason := core.pause_reason(db, pr):
        return reason, "bot"
    if n in active_tasks(db) or short.get("stage") == "fix":
        return "inflight", "bot"
    if pr["baseRefName"] != "dev" or pr.get("isDraft"):
        return "out_of_scope", "author"
    if state == "deferred" and (not until or until > core.today()):
        return "deferred", "maintainer"
    if unknown:
        return "refresh", "bot"
    if branch:
        if branch.get("autoMergeRequest") or branch.get("mergeQueueEntry"):
            return "queued", "github"
        if (branch["headRefOid"] != pr["headRefOid"] or not branch_update.base_tip(branch)
                or branch.get("mergeable") not in ("MERGEABLE", "CONFLICTING")):
            return "refresh", "bot"
        if branch["mergeable"] == "CONFLICTING":
            return "conflict", "bot"
        if branch["mergeStateStatus"] == "BEHIND":
            return "update", "bot"
        if branch_update.base_tip(branch) != pr["baseRefOid"]:
            return "refresh", "bot"
    if wait and wait["signal"] != core.pr_signal(pr):
        return "recheck", "bot"
    if kv_get(db, f"uiPending:{n}"):
        if core.author_blocked(db, pr):
            return "await_author", "author"
        return ("verify" if mode() == "normal" else "defer-ui"), "bot"
    if core.ui_labeled(pr):
        return "reconcile", "bot"
    if not wait and task.get("head") and (task["head"], task.get("base")) != (pr["headRefOid"], pr["baseRefOid"]):
        return "recheck", "bot"
    if not wait and wake and state in ("author", "shown", "test"):
        return "recheck", "bot"
    if short.get("stage") == "review":
        return "review", "bot"
    if not short and (state == "author" or any(l["name"] == "needs author" for l in pr["labels"])):
        if not core.author_blocked(db, pr):
            return "assess_repair", "bot"
        return "await_author", "author"
    if pr.get("reviewDecision") == "CHANGES_REQUESTED" or any(not t["isResolved"] for t in pr["reviewThreads"]):
        return "verify_threads", "bot"
    commits = pr.get("commits", {}).get("nodes", [])
    ci = (commits[-1]["commit"].get("statusCheckRollup") or {}).get("state") if commits else None
    if ci != "SUCCESS":
        return ("await_ci", "github") if ci in ("PENDING", "EXPECTED") else ("check_ci", "bot")
    if short:
        return ("review" if short["stage"] == "ci" else short["stage"]), "bot"
    if state == "test" or task.get("result") == "static_pass":
        return "validate", "bot"
    if pr.get("reviewDecision") == "APPROVED":
        return "verify_approval", "bot"
    if invite.get("status") == "done":
        if invite.get("purpose", "review") != "review":
            return "reconcile", "bot"
        if not reviewer_invites.gate(db, pr):
            return "recheck", "bot"
        age = time.time() - invite["at"]
        backup = kv_get(db, f"backup:{n}")
        if backup:
            return ("await_reviewer", "reviewer") if backup["status"] == "done" else ("reconcile", "bot")
        if "reminder" in invite and not invite["reminder"].get("receipt"):
            return "reconcile", "bot"
        if age >= 72 * 3600:
            return "assess_backup", "bot"
        if age >= 48 * 3600 and not invite.get("reminder"):
            return "assess_reminder", "bot"
        return "await_reviewer", "reviewer"
    if reviewer_invites.gate(db, pr):
        return "assess_invite", "bot"
    if state == "shown":
        return "check_handoff", "bot"
    return "review", "bot"


def ui_since(db, n, pending):
    if pending.get("since"):
        return pending["since"]
    # Legacy entries lack a timestamp. Recover the current uninterrupted label interval.
    since = None
    for raw, in db.execute("SELECT entry_json FROM updates WHERE number=? ORDER BY id DESC", (n,)):
        update = json.loads(raw)
        if core.UI_LABEL not in update.get("labels", []):
            break
        since = update.get("observed_at")
    return since or kv_get(db, f"waiting:{n}", {}).get("at") or now_iso()


def public_test_commitment(db, n):
    for raw, in db.execute("SELECT entry_json FROM decisions WHERE number=? ORDER BY id DESC", (n,)):
        entry = json.loads(raw)
        if entry.get("state") != "test":
            break
        if entry.get("progress") != "unchanged":
            return entry.get("progress") == "public"
    return False


def verification_plan(db, priorities, now):
    queue, due, alerts = [], [], []
    normal = mode() == "normal"
    for n in core.verification_candidates(db, include_blocked=True):
        pending = kv_get(db, f"uiPending:{n}")
        direction = kv_get(db, f"direction:{n}", {})
        accepted = (direction.get("action") == "accepted" and direction.get("responsible") == "bot"
                    and (direction.get("source") or {}).get("kind") in ("owner", "maintainer"))
        since = datetime.fromisoformat(ui_since(db, n, pending))
        progress = datetime.fromisoformat(pending.get("progressAt") or since.isoformat())
        if accepted:
            progress = max(progress, datetime.fromisoformat(direction["at"]))
        idle = now - progress
        if idle >= timedelta(days=1) and pending.get("reviewAfter", 0) <= now.timestamp():
            due.append(n)
        if (idle >= timedelta(days=2) and not pending.get("notifiedAt")
                and (accepted or public_test_commitment(db, n))):
            alerts.append(n)
        if not normal or pending.get("retryAfter", 0) > now.timestamp():
            continue
        # Age by one class per day, preserving P0 for genuine emergencies.
        priority = int(priorities[n][1])
        rank = 0 if priority == 0 else max(1, priority - max(0, (now - since).days))
        queue.append((rank, not accepted, since, n))
    return dict(verifyFirst=[row[-1] for row in sorted(queue)], uiReviewDue=due, uiAlerts=alerts)


def audit(db):
    """Reconcile current labels with the most recent complete branch observation."""
    snapshot = kv_get(db, "branchSnapshot", {})
    gaps = dict(missingStatus=[], conflictingStatus=[], missingPriority=[], conflictingPriority=[],
                statusMismatch=[], pendingExplanation=[], decisionReview=[], conflictFollowup=[], conflictMismatch=[], conflictReview=[], conflictUnknown=[], uiMismatch=[])
    queued = {int(n) for n, v in entries(db, "uiPending:") if v}
    changes = {}
    counts = {}
    closure_checks = {}
    latest = {n: json.loads(raw) for n, raw in db.execute(
        "SELECT number,entry_json FROM decisions WHERE id IN (SELECT MAX(id) FROM decisions GROUP BY number)")}
    today = core.today()
    active = set(active_tasks(db))
    review_due, backlog, ui_priorities = [], [], {}
    locked = {n for n, in db.execute("SELECT number FROM items WHERE inflight_token IS NOT NULL")}
    for n, raw in db.execute("SELECT number,item_json FROM items WHERE state='OPEN' ORDER BY number"):
        item = json.loads(raw)
        if core.protected(db, item):
            continue
        if item["kind"] == "pullRequest" and (check := closure_check.pending(db, item)):
            closure_checks[n] = check
        group = counts.setdefault(item["kind"], dict(total=0, classified=0, decisions=0, ui=0))
        states, priorities = core.classification(item)
        decision = latest.get(n, {})
        for name, values in (("Status", states), ("Priority", priorities)):
            if len(values) != 1:
                gaps[("missing" if not values else "conflicting") + name].append(n)
        if kv_get(db, f"conflictFollowup:{n}"):
            gaps["conflictFollowup"].append(n)
        if "needs decision" in states and not core.decision_basis(decision):
            gaps["decisionReview"].append(n)
        substantive = states - {"needs triage"}
        if (decision.get("progress") == "pending" or
                (substantive and not core.explanation_urls(item)
                 and not (decision.get("progress") == "private" and decision.get("privateReason")))):
            gaps["pendingExplanation"].append(n)
        if decision.get("expectedState") and states != {decision["expectedState"]}:
            gaps["statusMismatch"].append(n)
        if (n in queued) != core.ui_labeled(item):
            gaps["uiMismatch"].append(n)
            op = "label" if n in queued else "unlabel" if core.ui_result_current(db, item) else "reconcile"
            changes[n] = dict(op=op, value=core.UI_LABEL, number=n, version=fingerprint(item, True))

        # A review cue only. Waiting for someone never authorizes a reminder.
        if decision.get("state") == "deferred":
            due = bool(decision.get("until") and decision["until"] <= today)
        else:
            pending = states & {"in progress", "needs triage", "investigating", "needs review", "needs maintainer", "awaiting implementation"}
            due = pending and decision.get("date", "") < today
        if due and n not in active and n not in queued and not core.pause_reason(db, item):
            review_due.append(n)
            if (item["kind"] == "issue" and states == {"needs triage"} and len(priorities) == 1
                    and n not in locked and decision.get("progress") != "pending" and not core.ui_labeled(item)):
                backlog.append((min(priorities), decision.get("date", ""), item["createdAt"], n))
        if n in queued:
            ui_priorities[n] = min(priorities, default="P3")
        group["total"] += 1
        group["classified"] += int(len(states) == len(priorities) == 1)
        group["decisions"] += int("needs decision" in states)
        group["ui"] += int(n in queued)
        if item["kind"] != "pullRequest":
            continue
        row = snapshot.get("rows", {}).get(str(n))
        if (not row or row["head"] != item.get("headRefOid") or row["target"] != item.get("baseRefName")
                or not row.get("base") or row.get("observedBase") != item.get("baseRefOid")):
            gaps["conflictUnknown"].append(n)
        else:
            conflicting = row["mergeable"] == "CONFLICTING"
            if conflicting != any(l["name"] == core.CONFLICT for l in item["labels"]):
                gaps["conflictMismatch"].append(n)
            if conflicting and "needs review" in states:
                gaps["conflictReview"].append(n)
    pending = [int(n) for n, v in entries(db, "mergeIssues:") if not v.get("verifiedAt")]
    return dict(issueClosureChecks=closure_checks, pendingMergeChecks=pending, classification=gaps, uiLabelChanges=changes, classificationComplete=not any(gaps.values()),
                coverage=counts, reviewDue=review_due, backlogBatch=[r[-1] for r in sorted(backlog)[:5]],
                branchesAsOf=snapshot.get("at"), **verification_plan(db, ui_priorities, datetime.fromisoformat(now_iso())))


def refactor_report(db, rows, groups):
    """Keep a read-only review queue across partial scans, including unchanged heads."""
    dev = [r for r in rows if r["baseRefName"] == "dev"]
    tips = {branch_update.base_tip(r) for r in dev}
    state = kv_get(db, "refactorPatrol", {})
    if not dev:
        kv_put(db, "refactorPatrol", {})
        return {}
    if (len(tips) != 1 or not re.fullmatch("[a-f0-9]{40}", next(iter(tips)) or "")
            or len({r["number"] for r in rows}) != len(rows)):
        return dict(status="retry", pending=[])
    tip = tips.pop()
    previous = state.get("base")
    if previous != tip:
        if not state.get("unavailable"):
            state["fromBase"] = previous or tip + "~5"
        state.update(base=tip, removed=None)
    measuring = state.get("removed") is None
    if measuring:
        removed = None
        try:
            # Compare the entire interval, not just the last commit of a coalesced push.
            data = subprocess.check_output(
                ["git", "--no-replace-objects", "-C", str(Path(__file__).resolve().parent),
                 "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--diff-filter=D",
                 "--name-only", "-z", state["fromBase"],
                 tip, "--", ":(top)Easydict", ":(top)EasydictTests"],
                timeout=10, stderr=subprocess.DEVNULL)
            removed = sum(p.endswith((b".swift", b".h", b".m", b".mm")) for p in data.split(b"\0"))
        except (OSError, subprocess.SubprocessError):
            pass
        state.update(removed=removed, unavailable=removed is None)
    dirty = sum(r["mergeable"] == "CONFLICTING" for r in dev)
    wave = dirty >= 5 and state.get("conflicts", 0) < 5
    if (measuring and (state["removed"] or 0) >= 20) or wave:
        state.update(batch=tip, reviewed={}, pending={str(r["number"]): r["headRefOid"] for r in dev})
    if wave or not groups.get("unknown"):
        state["conflicts"] = dirty
    candidates = {p["number"]: p for k in ("conflict", "eligible") for p in groups.get(k, [])}
    pending = {}
    for row in dev:
        key = str(row["number"])
        if key not in state.get("pending", {}) and key not in state.get("reviewed", {}):
            continue
        if row["number"] in candidates and candidates[row["number"]].get("mechanicalOnly"):
            continue
        if row["number"] not in candidates:
            if row["number"] in groups.get("unknown", []) + groups.get("changed", []) + groups.get("cooldown", []):
                pending[key] = row["headRefOid"]
            continue
        if state.get("reviewed", {}).get(key, {}).get("head") != row["headRefOid"]:
            pending[key] = row["headRefOid"]
    state["pending"] = pending
    kv_put(db, "refactorPatrol", state)
    return dict(base=tip, batch=state.get("batch"), removed=state["removed"], unavailable=state["unavailable"], conflicts=dirty,
                pending=[p for n, p in candidates.items() if str(n) in pending])


def record_refactor(db, n, req):
    state = kv_get(db, "refactorPatrol", {})
    key = str(n)
    item = core.get_item(db, n)
    if (not item or not state.get("base") or state["base"] != req.get("base")
            or not req.get("head") or state["pending"].get(key) != req["head"]
            or item.get("headRefOid") != req["head"] or item.get("baseRefName") != "dev"
            or item["state"] != "OPEN" or core.protected(db, item) or core.pause_reason(db, item)
            or core.summary(db, n)["version"] != req.get("version")):
        raise ValueError("Stale or protected refactor review")
    if (req.get("route") not in ("sync", "port", "reassess", "blocked")
            or not isinstance(req.get("reason"), str) or not req["reason"].strip()):
        raise ValueError("Missing refactor assessment")
    state.setdefault("reviewed", {})[key] = dict(head=req["head"], route=req["route"], reason=req["reason"], at=now_iso())
    del state["pending"][key]
    kv_put(db, "refactorPatrol", state)
    return dict(number=n, remaining=len(state["pending"]))


def conflict_backlog(db):
    now = time.time()
    result = {}
    for key, state in entries(db, "conflictAge:"):
        n = int(key)
        item = core.get_item(db, n)
        if not item or item["state"] != "OPEN" or core.hard_hold(db, item):
            continue
        age = max(0, int(now - state["since"]))
        result[n] = dict(state, hours=age // 3600, recheck=age >= 21600, report=age >= 86400)
    return result


def track_conflicts(db, snapshot, groups):
    now = int(time.time())
    routes = {x["number"] if isinstance(x, dict) else x: k for k, values in groups.items() for x in values}
    for key, _ in list(entries(db, "conflictAge:")):
        item = core.get_item(db, int(key))
        if not item or item["state"] != "OPEN" or core.hard_hold(db, item):
            db.execute("DELETE FROM kv WHERE key=?", (f"conflictAge:{key}",))
    for number, row in snapshot.items():
        n = int(number)
        key = f"conflictAge:{n}"
        if row["mergeable"] == "MERGEABLE":
            db.execute("DELETE FROM kv WHERE key=?", (key,))
        elif not core.hard_hold(db, core.get_item(db, n)):
            old = kv_get(db, key, {})
            kv_put(db, key, dict(since=old.get("since", now), checked=now, head=row["head"],
                                 route=routes.get(n), reason=core.pause_reason(db, core.get_item(db, n))))
    backlog = conflict_backlog(db)
    deadlines = [v["since"] + (v["hours"] // 6 + 1) * 21600 for v in backlog.values()]
    kv_put(db, "conflictDue", min(deadlines, default=None))
    return backlog


def branch_report(db, rows):
    groups = branch_update.plan(db, rows)
    retry = branch_update.schedule_retry(db, groups)
    unknown = set(groups.get("unknown", []))
    actions = progress(db, rows, unknown=unknown)
    cooling = set(groups.get("cooldown", []))
    deadlines = {row["number"]: branch_update.cooldown_until(db, row)
                 for row in rows if row["number"] in cooling}
    kv_put(db, "branchCooldown", min(deadlines.values(), default=None))
    for n, until in deadlines.items():
        if actions.get(n, {}).get("action") == "update":
            actions[n] = dict(action="cooldown", owner="bot", until=until)
    snapshot = {}
    changes = {}
    for row in rows:
        n = row["number"]
        if (n in unknown or not branch_update.base_tip(row) or row.get("mergeStateStatus") == "UNKNOWN"
                or row.get("mergeable") not in ("MERGEABLE", "CONFLICTING")):
            continue
        item = core.get_item(db, n)
        if not item or row["baseRefName"] != item.get("baseRefName") or row["headRefOid"] != item["headRefOid"]:
            continue
        # GitHub may retain the last merge baseRefOid on a conflicting PR. Track
        # that value separately to invalidate the observation after local sync.
        snapshot[str(n)] = dict(head=row["headRefOid"], base=branch_update.base_tip(row),
                                observedBase=item.get("baseRefOid"), target=row["baseRefName"], mergeable=row["mergeable"])
        if core.conflict_allowed(db, item) and (op := core.conflict_change(item, row)):
            changes[item["number"]] = dict(op=op, value=core.CONFLICT, number=item["number"],
                                           version=fingerprint(item, True))
    kv_put(db, "branchSnapshot", dict(at=now_iso(), rows=snapshot))
    backlog = track_conflicts(db, snapshot, groups)
    return dict(conflictBacklog=backlog, refactor=refactor_report(db, rows, groups), branches=groups, progress=actions, branchRetry=retry, conflictLabelChanges=changes)


def progress(db, branches=None, *, unknown=()):
    by_number = {b["number"]: b for b in branches or []}
    result = {}
    for n, raw in db.execute("SELECT number,item_json FROM items WHERE kind='pullRequest' AND state='OPEN' ORDER BY number"):
        if branches is not None and n not in by_number:
            continue
        item = json.loads(raw)
        if core.protected(db, item):
            continue
        action, owner = next_action(db, item, by_number.get(n), unknown=n in unknown)
        result[n] = dict(action=action, owner=owner)
    return result


def coordination_status(db):
    decisions, reviews, labels, missing = {}, {}, {}, {}
    for n, raw in db.execute("SELECT number,item_json FROM items WHERE state='OPEN'"):
        item = json.loads(raw)
        if core.protected(db, item):
            continue
        note = core.missing_intro(item)
        if note and not core.pause_reason(db, item):
            missing[n] = note["url"]
        direction = core.attention(db, item)
        if direction:
            decisions[n] = dict(action=direction, version=fingerprint(item, True))
        if item["kind"] != "pullRequest":
            continue
        state = core.codex_state(db, item)
        if state:
            reviews[n] = state
        waiting = core.codex_label_needed(db, item)
        if waiting != any(v["name"] == coord.LABEL for v in item["labels"]):
            labels[n] = dict(op="label" if waiting else "unlabel", number=n, value=coord.LABEL,
                             version=fingerprint(item, True))
    translations = [mid for mid, v in entries(db, "gmail:")
                    if v.get("candidate") == "translation" and v["status"] == "new"]
    return dict(missingIntroductions=missing, directions=decisions, codexReviews=reviews, codexLabelChanges=labels,
                translationCandidates=translations, settling=kv_get(db, "settling", {}))


def status(db):
    mail = pending_mail(db)
    notices = {n: dict(v, state=notice_status(core.get_item(db, int(n)), v))
               for n, v in entries(db, "notice:") if v}
    branches = {n: v for n, v in entries(db, "branch:")
                if v["status"] == "pending" or v["at"][:10] == core.today()}
    summary = audit(db)
    changes = summary["uiLabelChanges"]
    manual = manual_queue(db)
    return dict(schedule=patrol_status(db), conflictBacklog=conflict_backlog(db), **summary, **coordination_status(db), manualReviews=manual, creditPending=dict(entries(db, "creditPending:")),
                quality=quality.status(db), outreachPending=[v for _, v in entries(db, "outreach:")
                                                           if v["status"] == "pending"],
                uiResults={n: kv_get(db, f"uiResult:{n}") for n in changes if changes[n]["op"] != "label"},
                manualHolds=dict(entries(db, "manualHold:")), uiPending=dict(entries(db, "uiPending:")), mode=mode(), issueProgress=issue_progress(db), progress=progress(db), webhookVerified=kv_get(db, "webhookVerified"), mail=mail, backups=dict(entries(db, "backup:")), invitations={n: v for n, v in entries(db, "invitation:") if int(n) not in manual}, patrol=kv_get(db, "patrol"), notices=notices, branches=branches, active=active_tasks(db),
                followups=dict(entries(db, "follow:")), tasks=dict(entries(db, "task:")),
                prDevelopment=dict(entries(db, "prDevelopment:")),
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


def handoff(db, req, issue):
    """Transfer a verified delivery to its PR without a gap in the queue."""
    pr = core._parse_positive_number(req["pr"])
    dev = kv_get(db, f"task:{issue}", {})
    review = kv_get(db, f"task:{pr}", {})
    item = core.get_item(db, pr)
    if (issue not in active_tasks(db) or pr in active_tasks(db) or not dev.get("thread")
            or req.get("thread") != dev["thread"] or dev.get("pr", pr) != pr
            or dev.get("branch") not in (None, "HEAD", req.get("branch"))
            or review.get("issue", issue) != issue
            or review.get("thread") == dev["thread"]
            or not item or item["kind"] != "pullRequest" or item["state"] != "OPEN"
            or item["baseRefName"] != "dev" or item["headRefOid"] != req.get("head")
            or item["baseRefOid"] != req.get("base")):
        raise ValueError("Missing or conflicting delivery")
    core.guard(db, item, {})
    info = core.api(f"repos/{core.REPO}/pulls/{pr}")
    branch = info["head"]["ref"]
    if (info["state"] != "open" or info["user"]["login"] != "tisfeng"
            or info["head"]["repo"]["full_name"] != core.REPO
            or branch != req.get("branch")
            or not (is_task_name(branch) or (branch.startswith("codex/") and dev.get("branch") == branch))
            or info["head"]["sha"] != req["head"] or info["base"]["sha"] != req["base"]
            or info["base"]["ref"] != "dev"):
        raise ValueError("Unexpected PR origin or revision")
    dev.update(branch=branch, pr=pr, step="finish", result=item["url"], at=now_iso())
    review.update(issue=issue, head=req["head"], base=req["base"], step="queued", at=now_iso())
    kv_put(db, f"task:{issue}", dev)
    kv_put(db, f"task:{pr}", review)
    release(db, issue, dev)
    return follow(db, pr, "review")


def follow(db, pr, stage):
    if stage not in ("review", "fix", "ci", "merge", "manual", "done"):
        raise ValueError("Unknown follow-up stage")
    task_info = kv_get(db, f"task:{pr}", {})
    if stage == "fix" and not task_info.get("issue"):
        raise ValueError("No bound development task")
    record = dict(stage=stage, number=task_info["issue"] if stage == "fix" else pr, at=now_iso())
    if kv_get(db, f"waiting:{pr}", {}).get("progress") == "pending":
        pass  # Only a new decision can clear an outstanding explanation.
    elif stage == "manual":
        # Keep event-driven work durable without triggering the listener's short retry loop.
        item = core.get_item(db, pr)
        kv_put(db, f"waiting:{pr}", dict(record, signal=core.pr_signal(item)))
    else:
        db.execute("DELETE FROM kv WHERE key=?", (f"waiting:{pr}",))
    if stage in ("manual", "done"):
        db.execute("DELETE FROM kv WHERE key=?", (f"follow:{pr}",))
    else:
        kv_put(db, f"follow:{pr}", record)
    return record


def release(db, number, record):
    kv_put(db, "heavy", [n for n in active_tasks(db) if n != number])
    if record["step"] == "finish":
        kv_put(db, f"delivery:{number}:{uuid4().hex}",
               dict(record, number=number))


def shares_workspace(first, second):
    if first.get("thread") and first["thread"] == second.get("thread"):
        return True
    left, right = first.get("worktree"), second.get("worktree")
    return bool(left and right and Path(left).resolve() == Path(right).resolve())


def check_binding(db, active, number, candidate):
    for other in active:
        if number == other:
            continue
        bound = core.current_task(db, other)
        if shares_workspace(candidate, bound):
            raise ValueError("Task already bound to another active item")


def manual_conflict(db, item, req):
    """A specific manual request permits local integration only, never publication."""
    if (not manual_trigger() or req.get("role") != "development" or req.get("mechanicalOnly")
            or not core.manual_review(db, item)
            or (core.restriction(db, item, "development") if policy.scope()
                else core.hard_hold(db, item) or core.manual_pause(db, item))
            or item["state"] != "OPEN" or item.get("baseRefName") != "dev"
            or req.get("head") != item["headRefOid"] or not req.get("base")):
        raise ValueError("Expected a current user-requested local conflict task")
    n = item["number"]
    state, until, locked = db.execute(
        "SELECT decision_state,decision_until,inflight_token FROM items WHERE number=?", (n,)).fetchone()
    if (locked or (state == "deferred" and (not until or until > core.today()))
            or kv_get(db, f"branch:{n}", {}).get("status") == "pending"):
        raise ValueError("Resolve the hold or pending update before local integration")
    return dict(head=req["head"], base=req["base"])


def task(db, req, number):
    if req.get("role") not in (None, "development"):
        raise ValueError("Unknown task role")
    developing = req.get("role") == "development"
    review = kv_get(db, f"task:{number}", {})
    dev = kv_get(db, f"prDevelopment:{number}", {})
    item = core.get_item(db, number)
    direct = req.get("current") is True if req["op"] == "reserve" else "previousBinding" in dev
    if direct:
        thread = os.getenv("CODEX_THREAD_ID")
        if (not developing or not manual_trigger() or not thread or item["kind"] != "pullRequest"
                or (req["op"] == "reserve" and item["state"] != "OPEN") or req.get("mechanicalOnly")):
            raise ValueError("Current workspace requires a manual PR development task")
        if req["op"] != "reserve" and (thread != dev["thread"] or Path.cwd() != Path(dev["worktree"])):
            raise ValueError("Continue in the current manual PR workspace")
    if developing and (item["kind"] != "pullRequest"
                       or (review.get("issue") and not direct and not core.mechanical_only(db, item))):
        raise ValueError("Use the original issue development task")
    if req["op"] != "reserve" and developing != core.development_active(dev):
        raise ValueError("Task role mismatch")
    key = f"prDevelopment:{number}" if developing else f"task:{number}"
    old, counterpart = (dev, review) if developing else (review, dev)
    active = active_tasks(db)
    operation = "development" if developing or item["kind"] == "issue" else "review"
    directed = policy.directed(number, operation)
    if req["op"] != "reserve" and old.get("manualTask") and not directed:
        raise ValueError("Do not take over a user-directed task")
    local = None
    if req["op"] in ("reserve", "bind") and req.get("purpose") == "manual-conflict":
        local = manual_conflict(db, item, req)
    if req["op"] != "reserve" and old.get("localConflict") and not manual_trigger():
        raise ValueError("Do not take over a manual conflict task")
    if req["op"] == "reserve":
        reason = core.restriction(db, item, operation) if directed else core.pause_reason(db, item)
        if reason and not local and not (developing and req.get("mechanicalOnly") is True and core.mechanical_only(db, item)):
            raise ValueError("Task paused: " + reason)
        if old.get("pr") and kv_get(db, f"follow:{old['pr']}", {}).get("stage") != "fix":
            raise ValueError("No repair requested for delivered issue")
        if direct:
            # Keep the inbox's inactive dispatch intact for the next patrol.
            old = dict(previousBinding=dev, thread=thread, worktree=str(Path.cwd()))
            if shares_workspace(review, old):
                raise ValueError("Independent reviewer required")
        related = {number, review.get("issue"), old.get("pr")}
        if old.get("issue") and kv_get(db, f"follow:{number}", {}).get("stage") == "fix":
            raise ValueError("Awaiting repair by the development task")
        if len(active) >= 3 or related.intersection(active):
            raise ValueError("Task already active or capacity reached")
        check_binding(db, active, number, old)
        if item["kind"] == "issue":
            old["reproductionOnly"] = req.get("purpose") == "reproduction"
        old["manualTask"] = directed
        old["trigger"] = policy.trigger()
        old.pop("localConflict", None)
        if local:
            old["localConflict"] = local
        old["mechanicalOnly"] = bool(developing and not local and not directed and core.mechanical_only(db, item))
        patrol_record = kv_get(db, "patrol")
        if patrol_record and mode() == "normal" and kv_get(db, f"uiPending:{number}"):
            if audit(db)["verifyFirst"][:1] == [number]:
                kv_put(db, "patrol", dict(patrol_record, uiReserved=patrol_record.get("uiReserved", []) + [number]))
        kv_put(db, "heavy", active + [number])
    elif number not in active:
        raise ValueError("Not the active task")
    elif req["op"] == "cancel-reservation":
        if old.get("step") != "reserve" or req.get("confirmed_not_started") is not True:
            raise ValueError("Only a verified unstarted reservation can be released")
    elif req["op"] == "finish":
        if not req.get("result"):
            raise ValueError("Missing outcome")
        if developing:
            if not old.get("thread") or req.get("thread") != old["thread"] or req.get("stage"):
                raise ValueError("Development cannot deliver a review")
        elif core.manual_review(db, core.get_item(db, number)):
            if req.get("stage") or req.get("thread") != old.get("thread"):
                raise ValueError("Stop the existing review without scheduling follow-up")
        elif core.get_item(db, number)["kind"] == "pullRequest":
            if not old.get("thread") or req.get("thread") != old["thread"]:
                raise ValueError("Review thread mismatch")
            item = core.get_item(db, number)
            if (req.get("head"), req.get("base")) != (item["headRefOid"], item["baseRefOid"]):
                raise ValueError("Review revision changed")
            if req.get("stage") == "merge" and req["result"] != "pass":
                raise ValueError("Merge requires review pass")
            old.update(head=req["head"], base=req["base"], stage=req.get("stage"))
            follow(db, number, req.get("stage"))
        elif old.get("pr"):
            if not core.manual_review(db, core.get_item(db, old["pr"])):
                follow(db, old["pr"], "manual")
    else:
        if local != old.get("localConflict"):
            raise ValueError("Conflict scope or revision changed since reservation")
        if not local and not old.get("manualTask") and core.mechanical_only(db, item) and not old.get("mechanicalOnly"):
            raise ValueError("Stop the prior task before mechanical conflict work")
        if not isinstance(req.get("thread"), str) or not req["thread"].strip() or (old.get("thread") and old["thread"] != req["thread"]):
            raise ValueError("Missing or conflicting thread")
        if old.get("issue") and kv_get(db, f"task:{old['issue']}")["thread"] == req["thread"]:
            raise ValueError("Independent reviewer required")
        if ("branch" in req and old.get("branch") not in (None, "HEAD", req["branch"])):
            raise ValueError("Conflicting task branch")
        if developing or core.get_item(db, number)["kind"] == "issue":
            tree = req.get("worktree", old.get("worktree"))
            branch = req.get("branch", old.get("branch"))
            if (not isinstance(tree, str) or not Path(tree).is_absolute()
                    or (not direct and Path(tree).resolve() == Path(__file__).resolve().parents[4])
                    or not isinstance(branch, str) or not branch.strip()
                    or branch in ("dev", "main", "master") or (developing and branch == "HEAD")):
                raise ValueError("Independent development worktree and task branch required")
            req = dict(req, worktree=str(Path(tree).resolve()))
        if direct:
            root = subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()
            current = subprocess.check_output(["git", "branch", "--show-current"], text=True).strip()
            if req["worktree"] != old["worktree"] or Path(root).resolve() != Path.cwd() or current != branch:
                raise ValueError("Bind the current worktree and branch")
        if shares_workspace(counterpart, {**old, **req}):
            raise ValueError("Development and review must use separate threads and worktrees")
        old.update({k: req[k] for k in ("thread", "worktree", "branch") if k in req})
        check_binding(db, active, number, old)
        patrol_record = kv_get(db, "patrol")
        if patrol_record and number in patrol_record.get("uiReserved", []) and mode() == "normal":
            kv_put(db, "patrol", dict(patrol_record, uiDispatched=number))
    old.update(at=now_iso(), step=req["op"], result=req.get("result"))
    if req["op"] in ("finish", "cancel-reservation"):
        previous = old.pop("previousBinding", old)
        release(db, number, old)
        kv_put(db, key, previous)
        return old
    kv_put(db, key, old)
    if req["op"] == "reserve":
        role = "development" if developing or item["kind"] == "issue" else "review"
        dispatch = "resume" if old.get("thread") else "lookup"
        return dict(old, dispatch="current" if direct else dispatch, taskRole=role)
    return old


def check_credits(db, evidence, message):
    contribution.check_trailers(contribution.prepare(db, evidence), message)


def merge_gate(db, item, message):
    if core.ui_blocked(db, item):
        raise ValueError("Pending UI verification")
    core.guard(db, item, {})
    """Mechanical checks in addition to the maintainer's semantic review."""
    n = item["number"]
    if reason := core.pause_reason(db, item):
        raise ValueError("Merge paused: " + reason)
    if core.codex_state(db, item) == "findings":
        raise ValueError("Outstanding Codex findings")
    evidence = db.execute("SELECT evidence_json,pending_manual,inflight_token FROM items WHERE number=?", (n,)).fetchone()
    if evidence[1] or evidence[2] or next_action(db, item)[0] in ("deferred", "reconcile", "inflight"):
        raise ValueError("Unresolved manual or inflight action")
    ev = json.loads(evidence[0] or "{}")
    if (item["kind"] != "pullRequest" or item["state"] != "OPEN" or item["isDraft"]
            or item["baseRefName"] != "dev" or item.get("reviewDecision") == "CHANGES_REQUESTED"
            or any(not t["isResolved"] for t in item["reviewThreads"])
            or any(l["name"] in {"needs triage", "needs decision", "needs redesign", "needs author", "needs maintainer", core.CONFLICT} for l in item["labels"])
            or not item["files"]):
        raise ValueError("PR requires manual review")
    review = kv_get(db, f"task:{n}", {})
    if (review.get("step") != "finish" or review.get("result") != "pass"
            or review.get("thread") != ev.get("independent_review")
            or (review.get("head"), review.get("base")) != (item["headRefOid"], item["baseRefOid"])
            or kv_get(db, f"follow:{n}", {}).get("stage") != "merge"):
        raise ValueError("Current independent review and merge stage required")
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
    check_credits(db, ev, message)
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
    ], timeout=60))
    if (not {"GitGuardian Security Checks", "Build (macOS)"} <= {c["name"] for c in checks}
            or any(c["state"] != "SUCCESS" for c in checks)
            or fingerprint(next(core.fetch("pullRequest", n)), True) != ev["version"]
            or core.api(f"repos/{core.REPO}/branches/dev")["commit"]["sha"] != ev["base"]):
        raise ValueError("Checks incomplete or activity changed")
    if closure_check.pending(db, item):
        raise ValueError("Resolve issue closure checks before automatic merge")
    return merge_issues.before(db, n, ev["base"], ev["head"], message=message)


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
    if op in ("begin", "end"):
        return patrol(db, req)
    if op in ("pr-admission", "pr-assess"):
        import pr_admission
        return pr_admission.run(db, req)
    if op == "issue-progress":
        return issue_progress(db)
    if op == "digest":
        return digest(db)
    if op == "branches":
        if kv_get(db, "patrol"):
            raise ValueError("Patrol in progress")
        rows = []
        _, changed = core._collect_changed_open_numbers(db, "pullRequest", False, rows)
        result = core.sync_numbers(db, changed)
        result.update(branch_report(db, rows))
        return result
    if op == "scan":
        current = kv_get(db, "patrol")
        if current and (current["id"] != req.get("id") or not current["full"]):
            raise ValueError("Not the active full patrol")
        result = scan(db)
        if current:
            kv_put(db, "patrol", dict(current, scanned=True))
        return result
    if op == "status":
        return status(db)
    if op == "verify-credits":
        pending = kv_get(db, "creditPending:" + req["commit"])
        if pending:
            if pending["credits"] != req["credits"]:
                raise ValueError("Use the frozen contribution list")
            return branch_update.verify_credits(db, pending)["creditReceipt"]
        return contribution.verify(req["commit"], req["credits"])
    if op == "reported":
        import pr_admission
        pr_admission.report(db, req.get("autoClosedReceipts", []))
        kv_put(db, "report", core.today())
        return core.today()
    n = core._parse_positive_number(req["number"])
    if op in ("closure-check", "closure-notice"):
        return closure_check.run(db, core.get_item(db, n), req)
    if op == "merge-before":
        return merge_issues.before(db, n, req["base"], req["head"],
                                   local=req.get("local"), message=req.get("message"))
    if op == "merge-after":
        return merge_issues.after(db, n, req.get("fixed"))
    if op == "owner-takeover":
        item = core.get_item(db, n)
        if (not item or item["kind"] != "pullRequest" or item["state"] != "OPEN"
                or core.hard_hold(db, item) or req.get("version") != fingerprint(item, True)
                or not req.get("reason", "").strip() or core.api("user")["login"] != "tisfeng"):
            raise ValueError("Missing current owner instruction")
        state = kv_get(db, f"manualReview:{n}", {})
        if state.get("instruction") == req["reason"]:
            return state
        state.update(active=True, since=now_iso(), reason="taken-over", instruction=req["reason"])
        kv_put(db, f"manualReview:{n}", state)
        core.protect_review(db, item)
        return state
    if op == "manual-review":
        return manual_handoff(db, n, req)
    if op == "refactor-reviewed":
        return record_refactor(db, n, req)
    if op in ("update-branch", "check-branch", "conflict-plan", "preview-conflict", "resolve-conflict", "preview-repair", "apply-repair"):
        return branch_update.run(db, n, req)
    if op == "mail":
        return mail_update(db, req)
    item = core.get_item(db, n)
    if not item:
        raise ValueError("Unknown number")
    control = op in ("context", "direction") and core.manual_review(db, item) and not core.hard_hold(db, item)
    if op == "context":
        if not control:
            core.guard(db, item, {})
        return dict(version=fingerprint(item, True), prior=kv_get(db, f"direction:{n}"),
                    signals=core.human_inputs(db, item), action=core.attention(db, item))
    if op in ("prepare-credits", "check-credits"):
        core.guard(db, item, {}, operation="credits")
        if not core.members_current(db, req) or not core.members_current(db, req, live=True):
            raise ValueError("Contribution source changed, refresh before verifying")
        if op == "prepare-credits":
            return dict(number=n, members=req.get("members", {}), credits=contribution.prepare(db, req))
        check_credits(db, req, req.get("message"))
        return dict(number=n, checked=len(req["credits"]))
    if op == "check-release":
        return core.check_release(db, item)
    if op in ("reserve", "bind") and req.get("purpose") == "manual-conflict":
        if not manual_trigger():
            raise ValueError("Manual request required")
        core.sync_numbers(db, [n])
        branch = core.query(f"pullRequest(number:{n}){{{branch_update.FIELDS}}}")["pullRequest"]
        if (not branch or branch["state"] != "OPEN" or branch["baseRefName"] != "dev"
                or branch["mergeable"] != "CONFLICTING" or branch["headRefOid"] != req.get("head")
                or branch_update.base_tip(branch) != req.get("base")
                or (op == "bind" and branch["headRefName"] != req.get("branch"))):
            raise ValueError("Refresh conflict revisions before local integration")
        return task(db, req, n)
    if (not policy.scope() and op in ("reserve", "bind") and req.get("role") == "development"
            and req.get("mechanicalOnly") is True and core.mechanical_only(db, item)):
        branch = core.query(f"pullRequest(number:{n}){{{branch_update.FIELDS}}}")["pullRequest"]
        if (not branch or branch["headRefOid"] != item["headRefOid"]
                or branch_update.eligibility(db, branch) != "conflict"):
            raise ValueError("No eligible mechanical conflict")
        return task(db, req, n)
    if not control and op not in ("finish", "cancel-reservation", "cancel"):
        operation = op
        if op in ("reserve", "bind"):
            operation = "development" if req.get("role") == "development" or item["kind"] == "issue" else "review"
        core.guard(db, item, {}, operation=operation)
    if op in ("quality-pass", "quality-incomplete"):
        core.guard(db, item, req)
        notice = kv_get(db, f"qualityWarning:{n}")
        if (not core.needs_quality_check(db, item) or req.get("version") != fingerprint(item, True)
                or not req.get("evidence", "").strip()):
            raise ValueError("Review current evidence before updating quality")
        if op == "quality-incomplete":
            if not notice or quality.warning_state(db, item, notice) != "reassess":
                raise ValueError("No new submission to reassess")
            notice["submission"] = core.digest(quality.submitted(item))
            kv_put(db, f"qualityWarning:{n}", notice)
            return n
        corrected = notice and not quality.is_bug(item) and req.get("reclassified") is True
        if not corrected and (quality.is_bug(item) or (notice and notice["bug"])) and not quality.sufficient(req):
            raise ValueError("Review current evidence and verify Bug logs or confirm the problem first")
        db.execute("DELETE FROM kv WHERE key=?", (f"qualityWarning:{n}",))
        kv_put(db, f"qualityPass:{n}", quality.assessment(req))
        return n
    if op == "handoff" and item["kind"] == "issue" and kv_get(db, f"task:{n}", {}).get("reproductionOnly"):
        raise ValueError("A reproduction task cannot deliver a PR")
    if op in ("handoff", "ui-defer", "reserve") and item["kind"] == "issue":
        core.guard(db, item, req)
    if op in ("ui-defer", "ui-done", "ui-blocked", "ui-progress", "ui-reviewed", "ui-notified"):
        if req.get("version") != fingerprint(item, True):
            raise ValueError("Stale verification")
        pending = kv_get(db, f"uiPending:{n}", {})
        if op == "ui-defer":
            if not req.get("reason", "").strip() or item["state"] != "OPEN":
                raise ValueError("Missing UI verification scenario")
            pending.update(since=ui_since(db, n, pending) if pending else now_iso(),
                           reason=req["reason"], version=req["version"])
            kv_put(db, f"uiPending:{n}", pending)
        elif op != "ui-done":
            if not pending or n not in core.verification_candidates(db, include_blocked=True):
                raise ValueError("No eligible verification")
            pending["since"] = ui_since(db, n, pending)
            if op == "ui-notified":
                if n not in audit(db)["uiAlerts"]:
                    raise ValueError("No pending verification alert")
                pending["notifiedAt"] = now_iso()
            elif not req.get("reason", "").strip():
                raise ValueError("Record verification evidence or blocker and next step")
            elif op == "ui-reviewed":
                if n not in audit(db)["uiReviewDue"]:
                    raise ValueError("No verification review due")
                pending.update(reviewAfter=int(time.time()) + 86400, review=req["reason"])
            elif op == "ui-progress":
                pending.update(progressAt=now_iso(), evidence=req["reason"])
                for field in ("notifiedAt", "retryAfter", "blocker", "reviewAfter", "review"):
                    pending.pop(field, None)
            else:
                if n not in audit(db)["verifyFirst"]:
                    raise ValueError("No verification due")
                pending.update(blocker=req["reason"], retryAfter=int(time.time()) + 3600)
            kv_put(db, f"uiPending:{n}", pending)
        else:
            if req.get("outcome") not in ("verified", "cancelled") or not req.get("reason", "").strip():
                raise ValueError("Record verification result or cancellation reason")
            if req["outcome"] == "verified" and mode() != "normal":
                raise ValueError("No UI verification in quiet mode")
            if not kv_get(db, f"uiPending:{n}"):
                raise ValueError("No pending UI verification")
            result = dict(outcome=req["outcome"], reason=req["reason"], version=req["version"], at=now_iso())
            if req.get("attempt") == "not-reproduced":
                if req["outcome"] != "verified" or item["kind"] != "issue" or not quality.is_bug(item):
                    raise ValueError("Expected a completed Bug reproduction attempt")
                result.update(attempt=req["attempt"], channel=req.get("channel"), testedVersion=req.get("testedVersion"),
                              submission=core.digest(quality.submitted(item)))
            kv_put(db, f"uiResult:{n}", result)
            db.execute("DELETE FROM kv WHERE key=?", (f"uiPending:{n}",))
        return n
    if op in ("reviewers", "invite", "remind", "backup"):
        return reviewer_invites.run(db, req, item)
    if op == "handoff" and item["kind"] == "issue" and item["state"] == "OPEN":
        result = handoff(db, req, n)
        return result
    if op == "follow" and item["kind"] == "pullRequest":
        if req.get("version") != fingerprint(item, True) or not kv_get(db, f"task:{n}"):
            raise ValueError("Stale or unbound follow-up")
        active = active_tasks(db)
        if req.get("stage") == "fix":
            core.guard(db, item, req)
            branch = core.query(f"pullRequest(number:{n}){{{branch_update.FIELDS}}}")["pullRequest"]
            if (not branch or branch.get("headRefOid") != item["headRefOid"]
                    or branch_update.eligibility(db, branch) != "conflict"):
                raise ValueError("Expected a current conflict on the delivered PR")
        if (req.get("stage") not in ("review", "manual", "done", "fix")
                or {n, kv_get(db, f"task:{n}").get("issue")}.intersection(active)):
            raise ValueError("Re-review required before merge")
        task_info = kv_get(db, f"task:{n}")
        if (req["stage"] == "manual" and task_info.get("stage") == "ci"
                and kv_get(db, f"follow:{n}", {}).get("stage") == "ci"):
            task_info["stage"] = "manual"
            kv_put(db, f"task:{n}", task_info)
        result = follow(db, n, req["stage"])
        return result
    if op in ("reserve", "bind", "finish", "cancel-reservation"):
        result = task(db, req, n)
        return result
    key = f"notice:{n}"
    if op == "cancel":
        kv_put(db, key, None)
        return n
    if req.get("version") != fingerprint(item, True) or (item["state"] != "OPEN" and op != "direction"):
        raise ValueError("Stale or closed item")
    if op == "direction":
        if control and req.get("action") not in ("paused", "human-hold", "assessed", "taken-over"):
            raise ValueError("Only record human restrictions during manual review")
        notes = core.human_inputs(db, item)
        key = f"direction:{n}"
        action = req.get("action")
        if (action not in ("accepted", "human-hold", "paused", "taken-over", "assessed")
                or not req.get("reason", "").strip() or not req.get("next", "").strip()):
            raise ValueError("Missing direction assessment")
        source = next((v for v in notes if v["url"] == req.get("source")), None)
        if not source and not (not notes and action == "assessed" and (kv_get(db, key) or req.get("releaseVersion"))):
            raise ValueError("Unknown decision source")
        if action in ("accepted", "taken-over") and source["kind"] not in ("owner", "maintainer"):
            raise ValueError("Only maintainers can accept a request")
        prior = kv_get(db, key, {})
        if action == "taken-over" and req.get("explicitTakeover") is not True:
            raise ValueError("Record explicit takeover, not an acknowledgement")
        if action == "taken-over" and item["kind"] == "pullRequest":
            state = kv_get(db, f"manualReview:{n}", {})
            if not state.get("active") and core.digest(source) in state.get("takeovers", []):
                raise ValueError("Already released takeover")
            state["takeovers"] = sorted(set(state.get("takeovers", [])) | {core.digest(source)})
            kv_put(db, f"manualReview:{n}", state)
        easing = (action == prior.get("action") == "human-hold" and req.get("decisionOnly") is True
                  and not prior.get("decisionOnly"))
        if (prior.get("action") in ("paused", "taken-over", "human-hold") and (action != prior["action"] or easing)
                and not (control and prior["action"] == "taken-over")):
            if (not source or source["kind"] not in ("owner", "maintainer")
                    or source in prior.get("inputs", [])
                    or not source.get("updated") or not prior.get("at")
                    or datetime.fromisoformat(source["updated"].replace("Z", "+00:00"))
                    <= datetime.fromisoformat(prior["at"].replace("Z", "+00:00"))
                    or not req.get("releaseReason", "").strip()):
                raise ValueError("Keep hold until new maintainer confirmation")
        intent = req.get("intent", "").strip()
        responsible = req.get("responsible")
        if not intent or responsible not in ("bot", "author", "maintainer"):
            raise ValueError("Record the Agent assessment and next responsible party")
        record = dict(action=action, intent=intent, responsible=responsible, version=req["version"],
                      decisionOnly=action == "human-hold" and req.get("decisionOnly") is True,
                      source=source, inputs=notes, releaseReason=req.get("releaseReason"),
                      releaseVersion=req.get("releaseVersion"), snapshot=core.digest(notes), at=now_iso(),
                      reason=req["reason"], next=req["next"])
        kv_put(db, key, record)
        if action == "taken-over" and item["kind"] == "pullRequest":
            core.protect_review(db, item)
        return record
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
        return merge_gate(db, item, req.get("message"))
    raise ValueError("Unknown workflow operation")


def manual_queue(db):
    result = {}
    for n, raw in db.execute("SELECT number,item_json FROM items WHERE kind='pullRequest' AND state='OPEN'"):
        item = json.loads(raw)
        if not core.hard_hold(db, item) and (state := core.manual_review(db, item)):
            result[n] = dict(state, counts=coord.review_counts(item), labelPresent=core.manual_label(item),
                             pause=core.manual_pause(db, item))
    return result


def manual_handoff(db, n, req):
    """The only public writes permitted during manual review. Caller holds inbox lock."""
    key = f"manualReview:{n}"
    path = f"repos/{core.REPO}/issues/{n}"

    def refresh():
        item = next(core.fetch("pullRequest", n))
        core._upsert_item(db, item, fetched=True)
        db.commit()
        if (item["state"] != "OPEN" or core.hard_hold(db, item)
                or core.summary(db, n)["inflight"]):
            raise ValueError("Handoff paused")
        return item, core.manual_review(db, item)

    item, state = refresh()
    if not state:
        return dict(active=False)
    if not core.manual_label(item) and state.get("labeled"):
        event = core.maintainer_removal(n, coord.MANUAL)
        if not event or event["id"] == state.get("releaseEvent"):
            raise ValueError("Unverified manual review removal")
        latest, state = refresh()
        if fingerprint(latest, True) != fingerprint(item, True):
            raise ValueError("Refresh manual review removal")
        counts = coord.review_counts(item)
        for k, value in state.get("releasedCounts", {}).items():
            counts[k] = max(counts[k], value)
        state.update(active=False, labeled=False, releasedCounts=counts,
                     releaseEvent=event["id"], releasedBy=event["actor"]["login"], releasedAt=now_iso())
        kv_put(db, key, state)
        prior = kv_get(db, f"direction:{n}", {})
        if prior.get("action") == "taken-over":
            kv_put(db, f"direction:{n}", dict(prior, action="assessed", releaseEvent=event["id"]))
        db.execute("UPDATE items SET wake=1 WHERE number=?", (n,))
        return state

    if core.manual_pause(db, item):
        raise ValueError("Handoff paused pending human assessment")
    if core.manual_label(item):
        return state
    preview = dict(number=n, version=fingerprint(item, True), sender=core.comment_bot.SLUG,
                   label=None if core.manual_label(item) else coord.MANUAL,
                   comment=None)
    if "approved" not in req:
        return dict(preview, token=core.digest(preview))
    if req["approved"] != core.digest(preview) or core.api("user")["login"] != "tisfeng":
        raise ValueError("Stale or unauthorized handoff")
    token = core.comment_bot.installation_token(core.api, core.ROOT, "pullRequest")
    if preview["label"]:
        try:
            core.api(f"repos/{core.REPO}/labels/manual%20review", bearer=token)
        except core.ApiError as exc:
            if exc.status != 404:
                raise
            core.api(f"repos/{core.REPO}/labels", dict(name=coord.MANUAL, color="7057ff",
                     description="Maintainer review only. Automated review and follow-up paused."), bearer=token)
        latest, state = refresh()
        if fingerprint(latest, True) != preview["version"]:
            raise ValueError("PR changed before labeling")
        core.api(path + "/labels", dict(labels=[coord.MANUAL]), bearer=token)
    item, state = refresh()
    if not core.manual_label(item) or core.manual_pause(db, item):
        raise ValueError("Manual review label missing or handoff paused")
    return state

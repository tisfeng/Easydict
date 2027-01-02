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
import maintenance_time
import nightly
import issue_quality as quality
import coordination as coord
from maintenance_time import manual_trigger, shanghai_day, task_mode as mode
import contribution
import pr_admission
import invitation_state
import issue_pr
import recovery
import security_alerts
import policy
import branch_update
import branch_sync
import reviewer_invites
import pr_review
import review_report
import website_dependencies
import workspaces
import mail_evidence
import closed_pr_labels
from inbox import active_tasks, kv_get, kv_put, now_iso, fingerprint

def is_task_name(branch):
    script = Path(__file__).resolve().parents[2] / "git-commit/scripts/branch_name.py"
    return runpy.run_path(str(script))["is_task_name"](branch)

PRIORITY = core.PRIORITY
PATROL_TTL = 7200
TASK_TTL = 14400
CAPACITY = {"static": 2, "work": 1, "ui": 1}


def open_items(db, kind=None, *, include_protected=False):
    if isinstance(db, core.Report):
        rows = db.items.items()
    else:
        rows = ((n, json.loads(raw)) for n, raw in db.execute(
            "SELECT number,item_json FROM items WHERE state='OPEN' AND (? IS NULL OR kind=?) ORDER BY number",
            (kind, kind)))
    for n, item in rows:
        if (kind is None or item["kind"] == kind) and (include_protected or not core.protected(db, item)):
            yield n, item


def entries(db, prefix):
    for key, value in db.execute("SELECT key,value FROM kv WHERE key GLOB ?", (prefix + "*",)):
        yield key[len(prefix):], json.loads(value)


def incremental(start):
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
    return numbers


def collect_scan(db, targets):
    # Do not advance the cursor before all pages and snapshots are committed.
    end = int(time.time())
    numbers = incremental(kv_get(db, "gitThrough", end - 86400))
    numbers.update(targets)
    # Include review/CI changes on existing PRs even without a notification.
    branches = []
    open_prs, changed = core._collect_changed_open_numbers(db, "pullRequest", branches)
    numbers.update(changed)
    opened, dirty = core._collect_changed_open_numbers(db, "issue")
    numbers.update(dirty)
    numbers.update(n for n, in db.execute("SELECT number FROM items WHERE kind='issue' AND state='OPEN'") if n not in opened)
    numbers.update(n for n, raw in db.execute("SELECT number,labels_json FROM items WHERE kind='pullRequest' AND state='OPEN'")
                   if {"needs triage", "needs review", "needs maintainer", "needs author", "in progress"}.intersection(json.loads(raw)) or n not in open_prs)
    numbers.update(int(n) for n, v in entries(db, "notice:") if v)
    return end, open_prs, branches, sorted(numbers)


def scan(db, prepared=None):
    prepared = prepared or {}
    targets = (kv_get(db, "patrol") or {}).get("numbers", [])
    end, open_prs, branches, numbers = prepared.get("scan") or collect_scan(db, targets)
    fetched = prepared.get("fetched")
    extra = set(targets).difference(numbers)
    if extra:
        found, missing = core.fetch_many(sorted(extra))
        fetched[0].update(found)
        fetched[1].update(missing)
        numbers = sorted(set(numbers) | extra)
    result = core.sync_numbers(db, numbers, all_holds=True, fetched=fetched)
    result.update(branch_report(db, branches))
    if (current := kv_get(db, "patrol")) and current.get("full"):
        kv_put(db, "patrolBranches", dict(id=current["id"], rows=branches,
               bases={str(n): (core.get_item(db, n) or {}).get("baseRefOid") for n in open_prs}))
    report = task_report(db)
    result["issueProgress"] = issue_progress(report)
    result.update(audit(report))
    rows = kv_get(db, "branchSnapshot")["rows"]
    current = dict(at=now_iso(), total=len(report.items),
                   clean=[n for n, row in rows.items() if row["mergeable"] == "MERGEABLE"],
                   conflicts=[n for n, row in rows.items() if row["mergeable"] == "CONFLICTING"])
    last = kv_get(db, "lastInventory")
    if not last or last["at"][:10] != current["at"][:10]:
        kv_put(db, "inventoryBaseline", last or current)
    kv_put(db, "lastInventory", current)
    result["manualReviews"] = manual_queue(report)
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
    if kv_get(db, "patrol"):
        result["closedPRHistory"] = closed_pr_labels.discover(db, shanghai_day(end), prepared.get("closed"))
    return result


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


def _last_activity_ts(record):
    """Return the latest valid Unix timestamp across started, at, and lastActiveAt."""
    if not isinstance(record, dict):
        return None
    timestamps = []
    started = record.get("started")
    if isinstance(started, (int, float)):
        timestamps.append(float(started))
    for field in ("at", "lastActiveAt"):
        raw = record.get(field)
        if isinstance(raw, str) and raw:
            try:
                timestamps.append(datetime.fromisoformat(raw).timestamp())
            except ValueError:
                pass
    return max(timestamps) if timestamps else None


def _patrol_expired(current, now):
    if not current:
        return False
    last_ts = _last_activity_ts(current)
    return last_ts is None or now - last_ts >= PATROL_TTL


def _active_patrol(db, now=None):
    current = kv_get(db, "patrol")
    if not current:
        return None
    now = time.time() if now is None else now
    if _patrol_expired(current, now):
        kv_put(db, "patrol", None)
        return None
    return current


def patrol_status(db, now=None):
    now = time.time() if now is None else now
    current = kv_get(db, "patrol")
    expired = _patrol_expired(current, now)
    last_ts = _last_activity_ts(current)
    today_sh = shanghai_day(now)
    last_full_day = kv_get(db, "lastFullDay")
    return dict(
        lastFullDay=last_full_day,
        dailyFullDue=last_full_day != today_sh,
        activePatrol=None if (not current or expired) else current["id"],
        patrolExpired=expired,
        checkOwner=current["id"] if current and not expired and last_ts is not None and now - last_ts >= 3600 else None,
        lastFailure=kv_get(db, "slotFailure"),
    )


def patrol(db, req, *, processing=False, prepared=None):
    """Serialize whole patrols across CLI calls with TTL auto-expiry and explicit reset."""
    now = time.time()
    if req["op"] == "reset":
        previous = kv_get(db, "patrol")
        kv_put(db, "patrol", None)
        return dict(reset=previous["id"] if previous else None, schedule=patrol_status(db, now))
    current = _active_patrol(db, now)
    if req["op"] == "touch":
        if not current or (req.get("id") and current["id"] != req.get("id")):
            raise ValueError("Patrol ownership changed")
        current["lastActiveAt"] = now_iso()
        kv_put(db, "patrol", current)
        return current
    if req["op"] == "begin":
        daily_due = kv_get(db, "lastFullDay") != shanghai_day(now)
        automatic = policy.trigger() in ("webhook", "auto")
        if automatic:
            daily_due = not nightly.covered(db, now)
        if automatic and "wake" not in req and req.get("full"):
            if not daily_due or datetime.fromtimestamp(now, maintenance_time.SHANGHAI).hour < 3:
                return dict(skipped="covered")
        if req.get("scheduled") is True:
            if "wake" in req:
                raise ValueError("Scheduled patrol cannot claim an event")
            if not daily_due:
                return dict(skipped="covered", schedule=patrol_status(db, now))
        if current:
            return dict(busy=current, schedule=patrol_status(db, now))
        current_mode = mode()
        full = (req.get("full") is True or req.get("dailyFull") is True
                or req.get("scheduled") is True or (daily_due and current_mode == "normal"))
        current = dict(mode=current_mode, id=uuid4().hex, at=now_iso(), started=int(now), full=full)
        event = kv_get(db, "webhook")
        if "wake" in req:
            if not event or event.get("completed") or not req["wake"] or req["wake"] != event.get("wake"):
                return dict(skipped="staleWake")
            needs_scan = event["scan"] and event.get("received", now) >= kv_get(db, "lastFullStart", 0)
            current.update(deliveries=event["ids"], numbers=event["numbers"], full=full or needs_scan)
            if event.get("local"):
                current.update(realtime=True, full=False, security=event["security"], uiOnly=bool(event.get("uiOnly")))
                if current["uiOnly"]:
                    # A wake is not a verification attempt. Throttle only automatic re-delivery.
                    cooldown = {n: at for n, at in kv_get(db, "uiResumeAfter", {}).items() if at > now}
                    cooldown[str(current["numbers"][0])] = now + 1800
                    kv_put(db, "uiResumeAfter", cooldown)
        elif automatic and full:
            queue = kv_get(db, "nightQueue", {})
            current.update(nightIds=list(queue), numbers=sorted({n for row in queue.values() for n in row["numbers"] if n}))
        kv_put(db, "dispatchStatus", dict(state="started", at=now))
        resume = kv_get(db, "recovery") or {}
        if (automatic and current["full"] and os.getenv("EASYDICT_MAINTENANCE") == "1"
                and (not resume.get("error") or now >= resume.get("retry", 0) or resume.get("reserved"))
                and (resume or (daily_due and current["full"]))):
            recovery.prepare(db, current, incremental, (prepared or {}).get("audit"))
        related = (current.get("deliveries") and (event.get("security") or
                   any(t.get("pr") in current["numbers"] for t in security_alerts.active_tasks(db).values())))
        if related and current.get("realtime"):
            current["security"] = True
        if not current["full"] and (related
                or current.get("recovery") or (not current.get("realtime") and (kv_get(db, "securityRetry") or float("inf")) <= now)):
            current["securityErrors"] = security_alerts.sync(db)["errors"]
        if current.get("realtime"):
            kv_put(db, "patrol", current)
            return {k: v for k, v in current.items() if k != "deliveries"}
        current["qualityDue"] = [int(n) for n, warning in entries(db, "qualityWarning:")
                                 if warning["deadline"] <= current["started"]
                                 and (item := core.get_item(db, int(n))) and item["state"] == "OPEN"
                                 and not core.protected(db, item)]
        current["codexDue"] = [int(n) for n, clock in entries(db, "codex:")
                               if clock.get("waiting") and clock.get("nextCheck", clock["deadline"]) <= current["started"]]
        if not current["full"] and core.branch_check_due(db, current["started"]):
            current.update(refresh_branches(db))
        if not kv_get(db, "qualitySince"):
            kv_put(db, "qualitySince", current["at"])
        if os.getenv("EASYDICT_MAINTENANCE") == "1":
            kv_put(db, "prDiscovery", prepared["policy"] if prepared else pr_admission.policy())
        if not processing:
            current["prInvitations"] = pr_admission.refresh_invitations(db)
            current["issuePRs"] = list(issue_pr.pending(db))
        kv_put(db, "patrol", current)
        return {k: v for k, v in current.items() if k != "nightIds"}
    if req.get("force") is True:
        previous = kv_get(db, "patrol")
        kv_put(db, "patrol", None)
        return dict(ended=previous["id"] if previous else None, forced=True,
                    schedule=patrol_status(db, now), **audit(db))
    if not current or current["id"] != req.get("id"):
        raise ValueError("Patrol ownership changed")
    fast = current.get("realtime")
    pending = pr_admission.refresh_invitations(db)
    blocked = [n for n in pending if current["full"] or not current.get("deliveries") or n in current["numbers"]]
    unsynced = sorted(set(current.get("numbers", [])) - set(current.get("synced", [])))
    incomplete = bool(current.get("recovery") and (
        (current.get("numbers") and req.get("handled") != current["numbers"])
        or (current["full"] and not current.get("scanned"))))
    if "nightIds" in current and (not current.get("scanned") or (current["numbers"] and req.get("handled") != current["numbers"])):
        incomplete = True
    if (blocked or unsynced or incomplete) and req.get("completed") is True:
        req = dict(req, completed=False)
    assignments = []
    recovery.finish(db, current, req)
    retired = []
    if (not current.get("uiOnly") and req.get("completed") is True and policy.trigger() in ("auto", "webhook")
            and os.getenv("EASYDICT_MAINTENANCE") == "1"
            and (not current.get("deliveries") or req.get("handled") == current["numbers"])):
        if fast:
            scope = current["numbers"]
            assignments = issue_pr.retry_assignments(db, scope=scope)
            retired = [result for n in scope if (item := core.get_item(db, n))
                       and item["state"] in ("MERGED", "CLOSED") and (result := closed_pr_labels.on_close(db, n))]
        else:
            assignments = issue_pr.retry_assignments(db, full=bool(current.get("scanned")))
            retired = [closed_pr_labels.finish(db, n) for n in closed_pr_labels.cached(db)]
    if current.get("scanned") and req.get("completed") is True:
        if "nightIds" in current:
            nightly.finish(db, current["nightIds"], errors=current.get("securityErrors"))
            reserved = kv_get(db, "webhook") or {}
            if reserved.get("local") and set(reserved["ids"]).issubset(current["nightIds"]):
                kv_put(db, "webhook", None)
            kv_put(db, "lastNightDay", shanghai_day(current["started"]))
            nightly.count(db, "nightCompleted")
        elif kv_get(db, "lastNightDay") is None:
            # Migrate the pre-split cursor before a manual scan changes it.
            kv_put(db, "lastNightDay", kv_get(db, "lastFullDay", ""))
        kv_put(db, "lastFullStart", current["started"])
        kv_put(db, "lastFullDay", shanghai_day(current["started"]))
    elif current["full"] and req.get("completed") is not True:
        kv_put(db, "slotFailure", dict(day=shanghai_day(current["started"]), id=current["id"], at=now_iso()))
    if current.get("deliveries"):
        event = kv_get(db, "webhook")
        if event and current["deliveries"] == event["ids"]:
            if current.get("uiOnly"):
                kv_put(db, "webhook", None)
            elif (req.get("completed") is True and req.get("handled") == current["numbers"]
                    and (not current["full"] or current.get("scanned"))):
                kv_put(db, "webhook", dict(event, completed=True, securityErrors=current.get("securityErrors")))
            else:
                kv_put(db, "webhook", dict(event, after=time.time() + 600))
    if fast:
        if not current.get("uiOnly") and req.get("completed") is True and req.get("handled") == current["numbers"]:
            nightly.count(db, "realCompleted")
            if req.get("noChange") is True and not assignments and not retired:
                nightly.count(db, "noChange")
        kv_put(db, "patrol", None)
        return dict(ended=current["id"], unsynced=unsynced, prInvitations=pending,
                    assignments=assignments, closedPRLabels=retired,
                    status="ended" if req.get("completed") and req.get("handled") == current["numbers"] else "blocked")
    now = time.time()
    local = datetime.fromtimestamp(now, maintenance_time.SHANGHAI)
    opening, _ = maintenance_time.window(local)
    if mode() == "normal" and not core.ui_busy(db) and any(core.verification_candidates(db)):
        idle = kv_get(db, "uiIdle") or now
        kv_put(db, "uiIdle", max(idle, opening.timestamp()))
    else:
        kv_put(db, "uiIdle", None)
    kv_put(db, "patrol", None)
    return dict(ended=current["id"], schedule=patrol_status(db), prInvitations=pending,
                assignments=assignments, closedPRLabels=retired,
                issuePRs=list(issue_pr.pending(db)),
                unsynced=unsynced, status="blocked" if blocked or unsynced or incomplete else "ended", **audit(db))


def verification_action(pending):
    if pending.get("awaitChange"):
        return "await_environment"
    return "verify" if mode() == "normal" and core.retry_due(pending) else "defer-ui"


def issue_progress(db):
    result = {}
    active = set(active_tasks(db))
    decisions = {n: fields for n, *fields in db.execute(
        "SELECT number,wake,pending_manual,inflight_token,decision_state,decision_until "
        "FROM items WHERE kind='issue' AND state='OPEN'")}
    for n, item in open_items(db, "issue"):
        wake, manual, inflight, state, until = decisions[n]
        states, priority = map(sorted, core.classification(item))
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
        elif core.awaiting_pr(db, item):
            action = "await_pr"
        elif state == "deferred" and (not until or until > core.today()) and not wake:
            action = "deferred"
        elif pending and state == "author" and not wake:
            action = "await_author"
        elif pending:
            action = verification_action(pending)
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


def daily_brief(db, *, compact=False):
    day = core.today()
    if kv_get(db, "report") == day:
        return dict(date=day, reported=day)
    report = digest(db, brief=True)
    a = report["activity"]
    tokens = a["tokens"]
    completed = [t for t in report["tasks"] if not t.get("manualTask")]
    measured = [t["tokenDelta"] for t in completed if t.get("tokenDelta") is not None]
    a["completedTasks"] = len(completed)
    a["measuredTasks"] = len(measured)
    a["meanTaskTokens"] = sum(measured) // len(measured) if measured else None
    lines = [f"### 维护明细 · {report['date']}", "",
             f"- 入队消息包含实时 {a.get('realWakes', 0)} 次、凌晨汇总 {a.get('nightWakes', 0)} 次、"
             f"实测续办 {a.get('uiWakes', 0)} 次。Agent 领取 {a.get('agentStarted', 0)} 次，"
             f"完成 {a.get('agentCompleted', 0)} 次，未完成 {a.get('agentIncomplete', 0)} 次。",
             f"- 待处理 {a['queued']} 条，最久 {a['oldestHours']} 小时。复用快照 {a.get('snapshotReused', 0)} 次，"
             f"重新查询 {a.get('snapshotExpired', 0)} 次。本地收尾 {a.get('localBatches', 0)} 批。",
             f"- 本地消化 CI {a.get('unchangedCI', 0)} 条，重复同步 {a.get('repeatSync', 0)} 条，"
             f"重复讨论 {a.get('repeatDiscussion', 0)} 条，重复投递 {a.get('replayed', 0)} 条。无变化收尾 {a.get('noChange', 0)} 次。",
             f"- 对话 Token 增量 {tokens['total']:,}，采样 {tokens['measured']} 个对话，缺失 {tokens['missing']} 个。"]
    for field, title in (("merged", "观察到合并"), ("triaged", "完成分类"), ("uiVerified", "完成实测")):
        links = []
        for n in sorted(set(report["outcomes"][field])):
            item = core.get_item(db, n)
            if item:
                links.append(core.post_link(n, "PR" if item["kind"] == "pullRequest" else "Issue"))
        if links:
            lines.append(f"- {title} " + "、".join(links))
    for kind, title in (("issue", "Issue"), ("pullRequest", "PR")):
        counts = report["coverage"].get(kind, {})
        lines.append(f"- {title} 已分类 {counts.get('classified', 0)}/{counts.get('total', 0)}，"
                     f"待决定 {counts.get('decisions', 0)}，待实测 {counts.get('ui', 0)}。")
    lines.append(f"- 邮件已回读 {report['read']} 封，待指派 {len(report['pendingAssignments'])} 项。")
    queue = report["dispatch"]
    security = report["security"]
    lines.append(f"- 静态审查等待 {queue['staticWaiting']} 项，UI 等待 {queue['uiWaiting']} 项，可实测 {queue['uiReady']} 项。"
                 f"回收工作树 {queue['reclaimed']['trees']} 个，待清理 {len(queue['cleanup'])} 个。")
    lines.append(f"- 安全告警开放 {len(security['alerts'])} 条，跟进任务 {len(security['tasks'])} 项。"
                 f"任务 Token 采样 {len(measured)}/{len(completed)}。")
    if tokens["byRole"]:
        lines.append("- 各类对话 Token 增量 " + "、".join(f"{k} {v:,}" for k, v in tokens["byRole"].items()))
    causes = [f"{k[6:]} {v}" for k, v in a.items() if k.startswith("cause:")]
    if causes:
        lines.append("- 消息触发原因（同批可多项） " + "、".join(causes))
    released = [core.post_link(n, "Issue") for n, i in open_items(db, "issue")
                if "fixed in next release" in core.classification(i)[0]]
    if released:
        lines.append("- 已修复待发布 " + "、".join(released))
    for action in report["actions"]:
        url = action["receipt"]
        if isinstance(url, str) and url.startswith(f"https://github.com/{core.REPO}/"):
            lines.append(f"- [Bot 操作 #{action['number']}]({url}) · {action['op']}")
    report["markdown"] = "\n".join(dict.fromkeys(lines))
    if compact:
        return compact_daily(report)
    return report


def compact_daily(report):
    result = {k: report[k] for k in ("date", "markdown", "progress", "issueProgress", "autoClosedPRs",
              "issuePRChanges", "pendingMergeChecks", "invitedIssues", "outreach") if report[k]}
    result["recovery"] = report["recovery"]["alerts"]
    result["attention"] = [k for k in ("issuePRs", "recovered", "conflictReady") if report[k]]
    if any(row.get("error") or row.get("warning") or row.get("stale") for row in report["security"].get("analysis", [])):
        result["attention"].append("security.analysis")
    if report["dispatch"]["cleanup"]:
        result["attention"].append("dispatch.cleanup")
    result["security"] = {k: report["security"].get(k) for k in ("changes", "errors") if report["security"].get(k)}
    result["reviewRisks"] = {n: r["openThreads"] for n, r in report["reviewRisks"].items()}
    result["conflicts"] = {r["number"]: r.get("blocker") or "待验证" for r in report["conflictAlerts"]}
    result["uiFollowup"] = list(report["uiFollowup"])
    result["classification"] = {k: v for k, v in report["classification"].items() if v}
    result["tasks"] = [[r["number"], r.get("lane"), str(r.get("result", ""))[:80]] for r in report["tasks"]]
    result["assignmentErrors"] = [r for r in report["pendingAssignments"] if r["error"]]
    return {k: v for k, v in result.items() if v}


def digest(db, *, brief=False):
    db = task_report(db)
    day = core.today()
    actions = [json.loads(row[0]) for row in db.execute(
        "SELECT record_json FROM actions WHERE status='done' AND substr(json_extract(record_json,'$.verifiedAt'),1,10)=?", (day,))]
    risks = {n: risk for n, item in open_items(db, "pullRequest")
             if (risk := coord.review_risk(item))}
    issues, prs = issue_progress(db), progress(db)
    dispatch = dispatch_plan(db, prs)
    tasks = [v for _, v in entries(db, "delivery:") if v["at"][:10] == day]
    executed = [r for r in actions if r.get("resolution") == "executed"]
    if brief:
        issues = {n: v for n, v in issues.items() if v["action"] == "decision"}
        prs = {n: v for n, v in prs.items() if v.get("decisionSummary")}
        tasks = [{k: v for k, v in t.items() if k in ("number", "lane", "result", "manualTask", "tokenDelta")} for t in tasks]
        executed = [dict(number=r["action"]["number"], op=r["action"]["op"],
                         purpose=r["action"].get("purpose"), receipt=r["receipt"])
                    for r in executed if r.get("receipt") and r.get("verifiedAt")
                    and r["action"].get("sender") == core.comment_bot.SLUG]
    return dict(date=day, activity=nightly.activity(db, tokens=True), dispatch=dispatch, invitedIssues=invitation_state.daily(db, day), reviewRisks=risks, autoClosedPRs=pr_admission.pending_report(db), outcomes=outcomes(db, day), **audit(db), outreach=[v for _, v in entries(db, "outreach:") if v["at"][:10] == day],
                issuePRs=list(issue_pr.pending(db)),
                issuePRChanges=[v for _, v in entries(db, "issuePRHistory:") if v["date"] == day],
                security=security_alerts.status(db),
                recovery=recovery.status(db, time.time()), pendingAssignments=issue_pr.assignment_queue(db),
                codexReviews={n: state for n, item in open_items(db, "pullRequest") if (state := core.codex_state(db, item))}, mode=mode(), issueProgress=issues, progress=prs, reported=kv_get(db, "report"), actions=executed,
                schedule=patrol_status(db), conflictBacklog=conflict_backlog(db),
                recovered=[r for r in actions if r.get("resolution") != "executed"],
                branches=[v for _, v in entries(db, "verifiedBranch:") if v["verifiedAt"][:10] == day],
                read=sum(v["status"] == "read" and v["at"][:10] == day for _, v in entries(db, "gmail:")),
                tasks=tasks)


def pending_mail(db):
    mail = {}
    for mid, rec in entries(db, "gmail:"):
        if rec["status"] == "processed" and core.mail_blocked(db, core.get_item(db, rec["number"])):
            continue
        if rec["status"] not in ("read", "keep"):
            mail.setdefault(rec["status"], {}).setdefault(rec["number"], []).append(mid)
    return mail


def pending_pr_write(db, n, locked, wait, invite, backup):
    return (locked or wait.get("progress") == "pending"
            or kv_get(db, f"branch:{n}", {}).get("status") == "pending"
            or any(v.get("status") in ("pending", "failed") or ("reminder" in v and not v["reminder"].get("receipt"))
                   for v in (invite, backup)))


def merge_readiness(db, pr, *, live=False):
    n = pr["number"]
    ev = pr_review.evidence(db, n)
    if not reviewer_invites.accepted(pr, kv_get(db, f"task:{n}", {}), ev):
        return "review"
    if (db.execute("SELECT pending_manual FROM items WHERE number=?", (n,)).fetchone()[0]
            or not reviewer_invites.reviewable(pr) or not pr.get("files") or not safe_files(pr, ev)
            or "needs decision" in core.classification(pr)[0]
            or core.codex_state(db, pr) == "findings"
            or pr_review.many_commits(pr["headRefOid"], pr["baseRefOid"], pr["commits"].get("totalCount", 0))):
        return "check_handoff"
    if not pr_review.candidate(pr, ev, live=live, db=db):
        return "verify_approval" if pr_review.assess(ev)["route"] == "approval" else "review"
    return "merge"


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
    if pending_pr_write(db, n, locked, wait, invite, backup):
        return "reconcile", "bot"
    if {n, task.get("issue")}.intersection(active_tasks(db)):
        return "inflight", "bot"
    if (branch and branch.get("mergeable") == "CONFLICTING" and core.mechanical_only(db, pr)
            and branch_update.eligibility(db, branch) == "conflict"):
        return "conflict", "bot"
    if reason := core.pause_reason(db, pr):
        return reason, "bot"
    if short.get("stage") == "fix":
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
            state = branch_update.eligibility(db, branch)
            return (state, "author" if state in ("protected", "no_permission") else "bot")
    if not short or short.get("stage") in ("ci", "merge"):
        progress = branch_sync.sync_progress(db, pr)
        if progress == "check_handoff" and short.get("stage") != "merge":
            return "check_handoff", "maintainer"
        if progress == "verify_sync":
            ci = core.ci_state(pr)
            if ci != "SUCCESS":
                return ("await_ci", "github") if ci in ("PENDING", "EXPECTED") else ("check_ci", "bot")
            return "verify_sync", "bot"
    pending = kv_get(db, f"uiPending:{n}")
    if wait:
        reviewed = core.review_input(pr)
        changed = (wait["reviewed"] != reviewed if "reviewed" in wait else wait["signal"] != core.pr_signal(pr))
        acknowledged = pending and pending.get("reviewed") == reviewed and wait.get("state") == "test"
        if changed and not acknowledged and not current_note(db, pr):
            return "recheck", "bot"
    if pending:
        if core.author_blocked(db, pr):
            return "await_author", "author"
        return verification_action(pending), "maintainer" if pending.get("awaitChange") else "bot"
    if core.ui_labeled(pr):
        return "reconcile", "bot"
    if not wait and not current_note(db, pr):
        if task.get("head") and (task["head"], task.get("base")) != (pr["headRefOid"], pr["baseRefOid"]):
            return "recheck", "bot"
        if wake and state in ("author", "shown", "test"):
            return "recheck", "bot"
    if short.get("stage") == "review":
        return "review", "bot"
    if not short and (state == "author" or any(l["name"] == "needs author" for l in pr["labels"])):
        if not core.author_blocked(db, pr):
            return "assess_repair", "bot"
        return "await_author", "author"
    if pr.get("reviewDecision") == "CHANGES_REQUESTED" or any(not t["isResolved"] for t in pr["reviewThreads"]):
        return "verify_threads", "bot"
    ci = core.ci_state(pr)
    if ci != "SUCCESS":
        return ("await_ci", "github") if ci in ("PENDING", "EXPECTED") else ("check_ci", "bot")
    if short:
        if short["stage"] == "merge":
            action = merge_readiness(db, pr)
            if action == "merge" and branch:
                if branch["mergeStateStatus"] == "BEHIND":
                    return "update", "bot"
                if branch_update.base_tip(branch) != pr["baseRefOid"]:
                    return "verify_base", "bot"
            return action, "bot"
        if short["stage"] != "ci":
            return short["stage"], "bot"
        ready = merge_readiness(db, pr)
        return ("prepare_merge" if ready == "merge" else ready), "bot"
    ev = pr_review.evidence(db, n)
    if (reviewer_invites.accepted(pr, task, ev) and ev.get("signal") == core.pr_signal(pr)
            and reviewer_invites.reviewable(pr)):
        route = pr_review.assess(ev)["route"]
        # Revisit a legacy dependency handoff without clearing any manual decision.
        if (route == "manual" and ev.get("risk") == "manual" and not ev.get("dependency_blocker")
                and website_dependencies.in_scope(pr, {f["path"] for f in pr["files"]})):
            return "recheck", "bot"
        if route == "candidate" or (route == "approval" and pr_review.approved(pr, ev, db=db)):
            if merge_readiness(db, pr) == "merge":
                return "prepare_merge", "bot"
            return "check_handoff", "maintainer"
        if route == "approval":
            if pr_review.owner_review(pr):
                return "verify_approval", "bot"
            if (invite.get("status") == "done" and invite.get("purpose", "review") == "review"
                    and invite.get("head") != pr["headRefOid"]):
                return "reconfirm", "maintainer"
            if not invite and not reviewer_invites.gate(db, pr):
                return "prepare_invite", "bot"
        if route in ("complete_report", "improve", "reassess", "manual", "validate"):
            return route, "maintainer" if route == "manual" else "bot"
    if state == "test" or task.get("result") == "static_pass":
        return "validate", "bot"
    if pr_review.owner_review(pr) or pr.get("reviewDecision") == "APPROVED":
        return "verify_approval", "bot"
    if invite.get("status") == "done":
        if invite.get("purpose", "review") != "review":
            return "reconcile", "bot"
        if not reviewer_invites.gate(db, pr):
            if current_note(db, pr):
                return "check_handoff", "maintainer"
            return "recheck", "bot"
        age = time.time() - invite["at"]
        if backup:
            return ("await_reviewer", "reviewer") if backup["status"] == "done" else ("reconcile", "bot")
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


def ui_followup(item, pending, eligible, now):
    """Plan only. Patrol uses the normal preview/apply path after checking the live discussion."""
    n = item["number"]
    plan = {}
    if bool(pending) != core.ui_labeled(item):
        plan["label"] = dict(number=n, version=core.discussion_version(item),
                             op="label" if pending else "unlabel", value=core.UI_LABEL)
    if not eligible or not pending or pending.get("awaitChange"):
        return plan
    since = pending.get("since")
    try:
        baseline = pending.get("progressAt") or since
        if pending.get("retryAfter") and pending["retryAfter"] > datetime.fromisoformat(baseline).timestamp():
            baseline = datetime.fromtimestamp(pending["retryAfter"], maintenance_time.SHANGHAI).isoformat()
        _, end = maintenance_time.first_full_window(baseline)
    except (ValueError, TypeError):
        return dict(plan, checkSince=True)
    if now >= end:
        plan["overdueSince"] = end.isoformat()
    return plan


def audit(db):
    """Reconcile current labels with the most recent complete branch observation."""
    snapshot = kv_get(db, "branchSnapshot", {})
    gaps = dict(missingStatus=[], conflictingStatus=[], missingPriority=[], conflictingPriority=[],
                statusMismatch=[], conflictFollowup=[], conflictMismatch=[], conflictReview=[], conflictUnknown=[])
    queued = {int(n) for n, v in entries(db, "uiPending:") if v}
    counts = {}
    latest = {n: json.loads(raw) for n, raw in db.execute(
        "SELECT number,entry_json FROM decisions WHERE id IN (SELECT MAX(id) FROM decisions GROUP BY number)")}
    today = core.today()
    active = set(active_tasks(db))
    review_due, backlog = [], []
    locked = {n for n, in db.execute("SELECT number FROM items WHERE inflight_token IS NOT NULL")}
    candidates = list(core.verification_candidates(db, include_blocked=True))
    eligible = set(candidates)
    now = datetime.now(maintenance_time.SHANGHAI)
    followup = {}
    for n, item in open_items(db):
        group = counts.setdefault(item["kind"], dict(total=0, classified=0, decisions=0, ui=0))
        states, priorities = core.classification(item)
        decision = latest.get(n, {})
        if ((n in queued or core.ui_labeled(item)) and n not in locked and not core.protected(db, item)
                and not core.pause_reason(db, item) and not core.awaiting_pr(db, item)):
            plan = ui_followup(item, kv_get(db, f"uiPending:{n}"),
                               n in eligible and not core.verification_needs_decision(item, decision), now)
            if plan:
                followup[n] = plan
        for name, values in (("Status", states), ("Priority", priorities)):
            if len(values) != 1:
                gaps[("missing" if not values else "conflicting") + name].append(n)
        if kv_get(db, f"conflictFollowup:{n}"):
            gaps["conflictFollowup"].append(n)
        if ((decision.get("expectedState") and states != {decision["expectedState"]})
                or (item["kind"] == "pullRequest" and "needs triage" in states
                    and (n in queued or decision.get("state") == "test"))):
            gaps["statusMismatch"].append(n)

        # A review cue only. Waiting for someone never authorizes a reminder.
        if decision.get("state") == "deferred":
            due = bool(decision.get("until") and decision["until"] <= today)
        else:
            pending = states & {"in progress", "needs triage", "investigating", "needs review", "needs maintainer", "awaiting implementation"}
            due = pending and decision.get("date", "") < today
        if due and not core.awaiting_pr(db, item) and n not in active and n not in queued and not core.pause_reason(db, item):
            review_due.append(n)
            if (item["kind"] == "issue" and states == {"needs triage"} and len(priorities) == 1
                    and n not in locked and decision.get("progress") != "pending" and not core.ui_labeled(item)):
                backlog.append((core.queue_rank(db, item), decision.get("date", ""), item["createdAt"], n))
        group["total"] += 1
        group["classified"] += int(len(states) == len(priorities) == 1)
        group["decisions"] += int("needs decision" in states)
        group["ui"] += int(n in queued and not core.awaiting_pr(db, item))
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
    # A UI retry deadline only controls foreground work. Keep all other eligibility checks.
    verify_first = []
    foreground = mode() == "normal"
    alerts = []
    # Pending foreground checks do not prevent preparing a merge candidate in quiet hours.
    ready = []
    for n in candidates:
        verification = kv_get(db, f"uiPending:{n}")
        due = core.retry_due(verification)
        item = core.get_item(db, n)
        manual = core.verification_needs_decision(item, latest.get(n, {}))
        if foreground and due and not manual and not core.assignment_blocked(db, item, active):
            verify_first.append(n)
        row = snapshot.get("rows", {}).get(str(n))
        age = kv_get(db, f"conflictAge:{n}")
        if (not row or not age or age.get("route") != "conflict" or n in gaps["conflictUnknown"]
                or row["mergeable"] != "CONFLICTING" or age["head"] != row["head"]):
            continue
        task = kv_get(db, f"task:{n}", {})
        if task.get("issue") in active or "needs author" in core.classification(item)[0]:
            continue
        development = kv_get(db, f"prDevelopment:{n}") or {}
        if not development and task.get("issue"):
            source = kv_get(db, f"task:{task['issue']}") or {}
            if source.get("pr") == n:
                development = source
        entry = dict(number=n, head=row["head"], base=row["base"], since=age["since"],
                     developmentThread=development.get("thread"))
        if not due:
            entry["uiDeferredUntil"] = verification["retryAfter"]
        if not manual or "needs decision" in core.classification(item)[0]:
            ready.append(entry)
        # Recommend delivery blockers immediately, independently of the 24h inventory report.
        current = verification.get("head") == row["head"]
        blocker = verification.get("blocker") if current else None
        tree = verification.get("conflictTree") if current and verification.get("base") == row["base"] else None
        if manual or tree or blocker or time.time() - age["since"] >= 21600:
            alerts.append(dict(entry, tree=tree, blocker=blocker, pendingManual=manual,
                               retryAfter=verification.get("retryAfter") if current else None))
    ready.sort(key=lambda row: (core.queue_rank(db, core.get_item(db, row["number"])),
                                "uiDeferredUntil" in row, row["since"], row["number"]))
    alerts.sort(key=lambda row: (not row["blocker"], row["since"], row["number"]))
    return dict(uiFollowup=followup, pendingMergeChecks=pending, classification=gaps, classificationComplete=not any(gaps.values()),
                coverage=counts, reviewDue=review_due, backlogBatch=[r[-1] for r in sorted(backlog)[:5]],
                branchesAsOf=snapshot.get("at"), verifyFirst=verify_first, conflictReady=ready, conflictAlerts=alerts)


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
        elif not core.hard_hold(db, item := core.get_item(db, n)):
            old = kv_get(db, key, {})
            kv_put(db, key, dict(since=old.get("since", now), checked=now, head=row["head"],
                                 route=routes.get(n), reason=core.pause_reason(db, item)))
    backlog = conflict_backlog(db)
    deadlines = [v["since"] + (v["hours"] // 6 + 1) * 21600 for v in backlog.values()]
    kv_put(db, "conflictDue", min(deadlines, default=None))
    return backlog


def refresh_branches(db):
    rows = []
    _, changed = core._collect_changed_open_numbers(db, "pullRequest", rows)
    return {**core.sync_numbers(db, changed), **branch_report(db, rows)}


def branch_actions(db, rows, groups):
    actions = progress(db, rows, unknown=set(groups.get("unknown", [])))
    for row in groups.get("eligible", []):
        n = row["number"]
        if actions.get(n, {}).get("action") in ("check_ci", "verify_threads"):
            actions[n] = dict(action="update_for_repair", owner="bot")
    cooling = set(groups.get("cooldown", []))
    deadlines = {row["number"]: branch_update.cooldown_until(db, row)
                 for row in rows if row["number"] in cooling}
    for n, until in deadlines.items():
        if actions.get(n, {}).get("action") == "update":
            actions[n] = dict(action="cooldown", owner="bot", until=until)
    for state, members in groups.items():
        if state not in ("eligible", "conflict", "cooldown"):
            for n in members:
                if actions.get(n, {}).get("action") == "update":
                    actions[n] = dict(action=state, owner="maintainer")
    return actions, min(deadlines.values(), default=None)


def branch_report(db, rows):
    groups = branch_update.plan(db, rows)
    retry = branch_update.schedule_retry(db, groups)
    unknown = set(groups.get("unknown", []))
    actions, deadline = branch_actions(db, rows, groups)
    kv_put(db, "branchCooldown", deadline)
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
                                           version=core.discussion_version(item))
    kv_put(db, "branchSnapshot", dict(at=now_iso(), rows=snapshot))
    backlog = track_conflicts(db, snapshot, groups)
    return dict(conflictBacklog=backlog, branches=groups, progress=actions, branchRetry=retry,
                priority=priority(db, actions), conflictLabelChanges=changes)


def priority(db, actions):
    rank = {"merge": 0, "prepare_merge": 0, "update": 0, "verify_approval": 0,
            "assess_invite": 1, "prepare_invite": 1, "reconfirm": 1,
            "recheck": 2, "verify_threads": 2, "verify": 3, "validate": 3}

    def order(n):
        item = core.get_item(db, n)
        return (core.queue_rank(db, item), rank.get(actions[n]["action"], 4), n)

    return sorted(actions, key=order)


def owner_priority(db, scope=None):
    rows = open_items(db) if scope is None else (
        (n, item) for n in scope if (item := core.get_item(db, n))
        and item["state"] == "OPEN" and not core.protected(db, item))
    # Read new instructions (including cancellations) before resuming older work.
    ordered = sorted((not core.new_owner_reply(db, item), core.queue_rank(db, item),
                      item["createdAt"], n)
                     for n, item in rows if core.owner_first(db, item))
    return [row[-1] for row in ordered]


def owner_queue(db, scope=None):
    goals, changes = {}, []
    for n, goal in core.numbered(db, "ownerGoal", scope):
        item = core.get_item(db, n)
        if not item or core.protected(db, item) or core.pause_reason(db, item):
            continue
        wanted = not goal.get("outcome")
        if item["state"] == "OPEN" and wanted:
            goals[n] = goal
        if wanted == core.owner_labeled(item):
            continue
        action = dict(number=n, version=core.discussion_version(item),
                      op="label" if wanted else "unlabel", value=core.OWNER_LABEL)
        if item["state"] == "OPEN" or core.closed_owner_cleanup(item, action):
            changes.append(action)
    return dict(ownerPriority=owner_priority(db, scope), ownerGoals=goals, ownerLabelChanges=changes)


def owner_check(db, req):
    current = _active_patrol(db)
    if not current or current["id"] != req.get("id"):
        raise ValueError("Patrol ownership changed")
    if current.get("realtime"):
        return dict(synced=[], **owner_queue(db, current["numbers"]))
    # Read ahead without claiming or acknowledging another relay batch.
    arrivals = current.get("arrivals", {})
    seen = set(current.get("checked", []))
    numbers = sorted({n for key, ns in arrivals.items() if key not in seen for n in ns})
    missing = []
    if numbers:
        missing = core.sync_numbers(db, numbers)["missingMergeSnapshot"]
        current = kv_get(db, "patrol")
        current["checked"] = list(arrivals)
        kv_put(db, "patrol", current)
    return dict(synced=numbers, missingMergeSnapshot=missing, **owner_queue(core.Report(db)))


def current_note(db, pr):
    note = kv_get(db, f"reviewNote:{pr['number']}")
    return note if note and note["reviewed"] == core.review_input(pr) else None


def review_outcome(db, item):
    """Surface missing public results even after a private handoff. Never clear a hold."""
    n = item["number"]
    task = kv_get(db, f"task:{n}", {})
    if (task.get("trigger") not in ("webhook", "auto") or task.get("manualTask")
            or task.get("step") != "finish" or task.get("result") == "static_review"
            or not task.get("thread") or item["baseRefName"] != "dev" or item.get("isDraft")
            or core.hard_hold(db, item) or core.manual_review(db, item) or core.pause_reason(db, item)):
        return None
    ev = pr_review.evidence(db, n)
    if (ev.get("independent_review") != task["thread"] or ev.get("signal") != core.pr_signal(item)
            or any(r.get("head") != item["headRefOid"] or r.get("base") != item["baseRefOid"]
                   for r in (task, ev))):
        return None
    route = pr_review.assess(ev)["route"]
    approved = route == "approval" and pr_review.approved(item, ev, db=db)
    technical = review_report.technical_outcome(ev, route, {"pass"})
    status = review_report.workflow_outcome(technical, route, approved)
    if status in ("pass", "risk") and not reviewer_invites.accepted(item, task, ev):
        return "recheck"
    if review_report.latest_outcome(item) == status:
        return None
    return {"pass": "publish_and_check_merge", "risk": "publish_and_request_owner"}.get(status, "publish_status")


def progress(db, branches=None, *, unknown=()):
    by_number = {b["number"]: b for b in branches or []}
    result = {}
    for n, item in open_items(db, "pullRequest"):
        if branches is not None and n not in by_number:
            continue
        action, owner = next_action(db, item, by_number.get(n), unknown=n in unknown)
        result[n] = dict(action=action, owner=owner)
        if (action in ("assess_invite", "prepare_invite", "reconfirm", "await_reviewer", "assess_reminder",
                       "assess_backup", "check_handoff")
                and "needs decision" in core.classification(item)[0] and reviewer_invites.reviewable(item)):
            ev = pr_review.evidence(db, n)
            if (ev.get("signal") == core.pr_signal(item) and pr_review.assess(ev)["route"] == "approval"
                    and not pr_review.approved(item, ev, db=db) and not pr_review.owner_review(item)
                    and (summary := review_report.published_summary(item))):
                result[n]["decisionSummary"] = summary
        if action not in ("inflight", "deferred", "reconcile", "refresh") and (outcome := review_outcome(db, item)):
            result[n]["reviewOutcome"] = outcome
        if action in ("recheck", "verify_sync"):
            ev = pr_review.evidence(db, n)
            if ev.get("head") and ev.get("base"):
                result[n]["compare"] = [ev["head"], ev["base"], item["headRefOid"], item["baseRefOid"]]
                if branches is not None and (ev["head"], ev["base"]) != (item["headRefOid"], item["baseRefOid"]):
                    result[n]["scope"] = pr_review.incremental(*result[n]["compare"]) or "review"
        if delivery := core.manual_progress(db, item):
            result[n]["manualProgress"] = delivery
    return result


def coordination_status(db):
    decisions, reviews, labels = {}, {}, {}
    for n, item in open_items(db):
        direction = core.attention(db, item)
        if direction:
            decisions[n] = dict(action=direction, version=core.discussion_version(item))
        if item["kind"] != "pullRequest":
            continue
        state = core.codex_state(db, item)
        if state:
            reviews[n] = state
        waiting = core.codex_label_needed(db, item)
        if waiting != any(v["name"] == coord.LABEL for v in item["labels"]):
            labels[n] = dict(op="label" if waiting else "unlabel", number=n, value=coord.LABEL,
                             version=core.discussion_version(item))
    translations = [mid for mid, v in entries(db, "gmail:")
                    if v.get("candidate") == "translation" and v["status"] == "new"]
    return dict(directions=decisions, codexReviews=reviews, codexLabelChanges=labels,
                translationCandidates=translations, settling=kv_get(db, "settling", {}))


def available_slots(db):
    slots = CAPACITY.copy()
    for n in active_tasks(db):
        task = core.current_task(db, n)
        if not task.get("manualTask"):
            lane = task.get("lane", "work")
            slots[lane] = max(0, slots[lane] - 1)
    return slots


def can_start(db, item, patrol, window):
    n = item["number"]
    if patrol.get("realtime"):
        return n in patrol["numbers"] and (not patrol.get("uiOnly") or window)
    return window or nightly.personal(db, item, time.time(), new_mentions=False)


def dispatch_plan(db, actions=None, missing=None):
    if actions is None:
        actions = progress(db)
    active = set(active_tasks(db))
    slots = available_slots(db)
    queue = []
    patrol = kv_get(db, "patrol") or {}
    window = maintenance_time.scheduled_mode() == "normal"
    for n in actions if missing is None else missing:
        item = core.get_item(db, n)
        if not manual_trigger() and not can_start(db, item, patrol, window):
            continue
        if (core.assignment_blocked(db, item, active) or actions[n]["action"] in ("inflight", "reconcile", "deferred", "refresh")
                or (actions[n]["owner"] != "bot" and actions[n]["action"] != "await_ci") or item.get("isDraft")
                or item["baseRefName"] != "dev" or core.protected(db, item) or core.pause_reason(db, item)
                or core.author_blocked(db, item) or core.mechanical_only(db, item)):
            continue
        if missing is None:
            ev = pr_review.evidence(db, n)
            if current_note(db, item) or (ev and ev.get("signal") == core.pr_signal(item)
                                         and pr_review.assess(ev)["route"] != "complete_report"):
                continue
        queue.append((core.queue_rank(db, item), kv_get(db, f"reviewSince:{n}") or item["updatedAt"], n))
    now = datetime.now(maintenance_time.SHANGHAI)
    ui, longest = core.ui_queue(db, now.timestamp())
    next_ui = ui[0] if mode() == "normal" and slots["ui"] and ui else None
    completed = [v for _, v in entries(db, "delivery:") if v["at"][:10] == core.today() and not v.get("manualTask")]
    ages = [max(0, int((now - datetime.fromisoformat(since)).total_seconds()))
            for _, _, n in queue if (since := kv_get(db, f"reviewSince:{n}"))]
    idle = kv_get(db, "uiIdle")
    opening, _ = maintenance_time.window(now)
    reclaimed = [v for _, v in entries(db, "reclaimed:") if v["at"][:10] == core.today()]
    return dict(free=slots, static=[n for _, _, n in sorted(queue) if n != next_ui][:slots["static"]],
                cleanup={k: v for k, v in entries(db, "workspace:") if v.get("released")},
                reclaimed=dict(trees=len(reclaimed), branches=sum(bool(v["branch"]) for v in reclaimed),
                               kib=sum(v["kib"] for v in reclaimed)),
                staticWaiting=len(queue), meanWaitSeconds=sum(ages) // len(ages) if ages else None,
                timedReviews=len(ages), uiIdleSeconds=max(0, int(now.timestamp() - max(idle, opening.timestamp())))
                if idle and next_ui else 0,
                staticCompleted=sum(v.get("result") == "static_review" for v in completed),
                nextUI=next_ui, uiReady=len(ui), uiWaiting=sum(1 for _ in entries(db, "uiPending:")),
                longestReadySeconds=longest, uiCompleted=kv_get(db, "uiCount:" + core.today(), 0))


def verification_states(db):
    """Join the two queues for display, never infer ownership from a PR number."""
    path = Path.home() / "Library/Application Support/Agent-UI/debug-queue.json"
    try:
        tickets = json.loads(path.read_text())
    except (OSError, ValueError):
        tickets = []
    states = {}
    for number, item in open_items(db, include_protected=True):
        pending = kv_get(db, f"uiPending:{number}")
        result = kv_get(db, f"uiResult:{number}")
        if pending:
            states[number] = "blocked" if pending.get("blocker") else "pending"
        elif result and result.get("outcome") == "verified" and (
                core.ui_result_current(db, item) or
                (result.get("head") and result["head"] == item.get("headRefOid")
                 and result.get("base") == item.get("baseRefOid"))):
            states[number] = "reused" if result.get("reuse") else "verified"
    for ticket in reversed(tickets):
        if ticket.get("app") == "com.izual.Easydict-debug" and ticket.get("number"):
            states[ticket["number"]] = ticket.get("state", "queued")
    return states


def mail_report(db):
    mail = pending_mail(db)
    recheck = {}
    for state in ("manual", "new"):
        for n, ids in mail.get(state, {}).items():
            item = core.get_item(db, n)
            if not item or core.hard_hold(db, item) or core.pause_reason(db, item):
                continue
            if item["state"] in ("CLOSED", "MERGED") and (state == "manual" or core.manual_review(db, item)):
                recheck.setdefault(n, []).extend(ids)
            elif state == "manual" and item["state"] == "OPEN" and not core.manual_review(db, item):
                for mid in ids:
                    decision = kv_get(db, "gmail:" + mid)
                    if (decision.get("at") and datetime.fromisoformat(item["updatedAt"])
                            > datetime.fromisoformat(decision["at"])):
                        recheck.setdefault(n, []).append(mid)
    return dict(mail=mail, mailRecheck=recheck, mailReviews={n: v for n, v in entries(db, "mailReview:")
                             if not core.mail_blocked(db, core.get_item(db, int(n)))})


def review_status(db):
    actions = progress(db)
    reports = {n: dict(pr_review.assess(ev), current=ev.get("signal") == core.pr_signal(item))
               for n, item in open_items(db, "pullRequest") if (ev := pr_review.evidence(db, n))}
    notes = {n: note for n, item in open_items(db, "pullRequest") if (note := current_note(db, item))}
    missing = [n for n in actions if n not in notes and
               (not reports.get(n, {}).get("current") or reports[n]["route"] == "complete_report")]
    return dict(progress=actions, priority=priority(db, actions), assessments=reports,
                reviewNotes=notes, assessmentBacklog=missing)


def status(db, section=None):
    if section:
        report = task_report(db)
        if section == "mail":
            return mail_report(report)
        if section == "ui":
            summary = audit(report)
            return dict(uiFollowup=summary["uiFollowup"], conflictAlerts=summary["conflictAlerts"],
                        uiStates=verification_states(report))
        if section == "review":
            result = review_status(report)
            return {k: result[k] for k in ("priority", "progress", "assessmentBacklog")}
        if section == "recovery":
            summary = audit(report)
            return dict(active=active_tasks(report), staleManualTasks=stale_manual(report),
                        outreachPending=[v for _, v in entries(report, "outreach:") if v["status"] == "pending"],
                        recovery=recovery.status(report, time.time()), creditPending=dict(entries(report, "creditPending:")),
                        quality=quality.status(report), codexLabelChanges=coordination_status(report)["codexLabelChanges"],
                        notices=notice_report(report), **{k: summary[k] for k in ("pendingMergeChecks", "conflictReady",
                            "conflictAlerts", "uiFollowup", "verifyFirst", "backlogBatch", "reviewDue")})
        raise ValueError("Unknown status section")
    pending_invitations = sorted(set(pr_admission.invitations(db)).union(invitation_state.candidates(db)))
    db = task_report(db)
    notices = notice_report(db)
    branches = {n: v for n, v in entries(db, "branch:")
                if v["status"] == "pending" or v["at"][:10] == core.today()}
    summary = audit(db)
    manual = manual_queue(db)
    review = review_status(db)
    return dict(**review, dispatch=dispatch_plan(db, review["progress"], review["assessmentBacklog"]),
                **owner_queue(db), **mail_report(db), closedPRLabels=closed_pr_labels.cached(db),
                security=security_alerts.status(db),
                recovery=recovery.status(db, time.time()), pendingAssignments=issue_pr.assignment_queue(db),
                issuePRs=list(issue_pr.pending(db)),
                prInvitations=pending_invitations, schedule=patrol_status(db), conflictBacklog=conflict_backlog(db), **summary, **coordination_status(db), manualReviews=manual, creditPending=dict(entries(db, "creditPending:")),
                quality=quality.status(db), outreachPending=[v for _, v in entries(db, "outreach:")
                                                           if v["status"] == "pending"],
                uiResults=dict(entries(db, "uiResult:")), uiStates=verification_states(db),
                localVerification={n: result for n, pr in open_items(db, "pullRequest")
                                   if (result := core.local_verification(db, pr))},
                manualHolds=dict(entries(db, "manualHold:")), uiPending=dict(entries(db, "uiPending:")), mode=mode(), issueProgress=issue_progress(db), webhookVerified=kv_get(db, "webhookVerified"), backups=dict(entries(db, "backup:")), invitations={n: v for n, v in entries(db, "invitation:") if int(n) not in manual}, patrol=kv_get(db, "patrol"), notices=notices, branches=branches, active=active_tasks(db),
                followups=dict(entries(db, "follow:")), tasks=dict(entries(db, "task:")),
                prDevelopment=dict(entries(db, "prDevelopment:")),
                staleManualTasks=stale_manual(db),
                gitThrough=kv_get(db, "gitThrough"), report=kv_get(db, "report"))


def notice_report(db):
    return {n: dict(v, state=notice_status(core.get_item(db, int(n)), v)) for n, v in entries(db, "notice:") if v}


def stale_manual(db):
    return [n for n in active_tasks(db) if "previousBinding" in (task := core.current_task(db, n))
            and time.time() - (_last_activity_ts(task) or 0) >= TASK_TTL]


def check_notifications(db, number, req):
    """Only stage verified delivery IDs. Gmail readback remains a separate operation."""
    item = core.get_item(db, number)
    if (req.get("account") != "Primary" or req.get("complete") is not True
            or not isinstance(req.get("messages"), list) or core.mail_blocked(db, item)):
        raise ValueError("Expected complete Primary notifications for an available item")
    live = next(core.fetch(item["kind"], number))
    if core.mail_blocked(db, live) or core.discussion_version(item) != core.discussion_version(live):
        raise ValueError("Refresh the thread before checking notifications")
    verifier = mail_evidence.Notifications(live)
    processed, skipped = [], []
    for msg in req["messages"]:
        mid = msg["id"]
        if not isinstance(mid, str) or not mid.strip():
            raise ValueError("Missing Gmail message ID")
        record = kv_get(db, "gmail:" + mid)
        if (msg.get("is_read") is not False or not isinstance(msg.get("links"), list)
                or (record and (record["number"] != number or record["status"] != "new"))):
            skipped.append(mid)
            continue
        reason = verifier.check(msg)
        if not reason:
            skipped.append(mid)
            continue
        if not record:
            kv_put(db, "gmail:" + mid, dict(number=number, status="new", received=now_iso()))
        kv_put(db, "mailSeen" + core.digest(mid), True)
        mail_update(db, dict(number=number, ids=[mid], status="processed", reason=reason))
        processed.append(mid)
    return dict(processed=processed, skipped=skipped)


def mail_backfill(db, number, req):
    """Only explicitly reviewed Gmail messages qualify. Never advance the incremental cursor."""
    item = core.get_item(db, number)
    if core.mail_blocked(db, item):
        raise ValueError("Unavailable or protected mail target")
    if req["op"] == "mail-review":
        if not core.version_matches(item, req.get("version")):
            raise ValueError("Refresh handled activity first")
        return core.queue_mail_review(db, number, "handled", item=item)

    key = f"mailReview:{number}"
    review = kv_get(db, key)
    if not review or review["token"] != req.get("token"):
        raise ValueError("Stale mail review")
    if req.get("account") != "Primary" or req.get("complete") is not True or not isinstance(req.get("messages"), list):
        raise ValueError("Expected complete Primary mailbox search")
    handled = req.get("handled")
    if not isinstance(handled, dict):
        raise ValueError("List reviewed message IDs and reasons separately from email data")
    cutoff = datetime.fromisoformat(review["activity"])
    processed, skipped = [], []
    for msg in req["messages"]:
        mid = msg["id"]
        if not isinstance(mid, str) or not mid.strip():
            raise ValueError("Missing Gmail message ID")
        target = core.mail_target(msg)
        if not target or target[:2] != (number, item["kind"]) or msg.get("is_read") is not False:
            skipped.append(mid)
            continue
        rec = kv_get(db, "gmail:" + mid)
        if rec and rec["number"] != number:
            raise ValueError("Wrong delivery")
        reason = handled.get(mid)
        try:
            received = datetime.fromisoformat(msg.get("email_ts"))
        except (TypeError, ValueError):
            received = None
        if (not isinstance(reason, str) or not reason.strip() or not received or not received.tzinfo
                or received > cutoff
                or (rec and rec["status"] != "new")):
            skipped.append(mid)
            continue
        if not rec:
            kv_put(db, "gmail:" + mid, dict(number=number, status="new", received=now_iso()))
        kv_put(db, "mailSeen" + core.digest(mid), True)
        mail_update(db, dict(number=number, ids=[mid], status="processed", reason=reason))
        processed.append(mid)
    if time.time() >= review["nextCheck"]:
        db.execute("DELETE FROM kv WHERE key=?", (key,))
    else:
        review["searched"] = True
        kv_put(db, key, review)
    return dict(processed=processed, skipped=skipped)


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
        elif (target not in ("manual", "processed", "keep")
              or (rec["status"] not in ("new", "manual") and not (target == "keep" and rec["status"] == "processed"))
              or not req.get("reason") or not kv_get(db, "mailSeen" + core.digest(mid))):
            raise ValueError("Missing sync, decision or invalid transition")
        else:
            rec["reason"] = req["reason"]
        if target == "processed":
            rec["nextCheck"] = int(time.time()) + 900
        else:
            rec.pop("nextCheck", None)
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
    release(db, issue, dev, published=req["head"])
    review.update(issue=issue, head=req["head"], base=req["base"], step="queued", at=now_iso())
    kv_put(db, f"task:{issue}", dev)
    kv_put(db, f"task:{pr}", review)
    source = core.get_item(db, issue)
    if core.owner_pending(db, source) and not info.get("draft") and not item.get("isDraft"):
        core.end_owner_goal(db, source, item["url"])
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
        kv_put(db, f"waiting:{pr}", dict(record, signal=core.pr_signal(item), reviewed=core.review_input(item)))
    else:
        db.execute("DELETE FROM kv WHERE key=?", (f"waiting:{pr}",))
    if stage in ("manual", "done"):
        db.execute("DELETE FROM kv WHERE key=?", (f"follow:{pr}",))
    else:
        record["nextCheck"] = int(time.time()) + (3600 if stage == "ci" else 1800)
        kv_put(db, f"follow:{pr}", record)
    return record


def release(db, number, record, *, published=None):
    kv_put(db, "heavy", [n for n in active_tasks(db) if n != number])
    if record["step"] in ("finish", "cancel-reservation"):
        workspaces.release(db, record, published)
    if record["step"] == "finish":
        if record.get("startTokens") is not None and record.get("thread"):
            total = nightly.thread_tokens([record["thread"]]).get(record["thread"])
            if total is not None and total >= record["startTokens"]:
                record = dict(record, tokenDelta=total - record["startTokens"])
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
            raise policy.Blocked("Task already bound to another active item")


def manual_conflict(db, item, req):
    """A specific manual request permits local integration only, never publication."""
    if (not manual_trigger() or req.get("role") != "development" or req.get("mechanicalOnly")
            or not core.manual_review(db, item)
            or core.hard_hold(db, item)
            or item["state"] != "OPEN" or item.get("baseRefName") != "dev"
            or req.get("head") != item["headRefOid"] or not req.get("base")):
        raise policy.Blocked("Expected a current user-requested local conflict task")
    n = item["number"]
    if (core.summary(db, n)["inflight"]
            or kv_get(db, f"branch:{n}", {}).get("status") == "pending"):
        raise policy.Blocked("Resolve the hold or pending update before local integration")
    return dict(head=req["head"], base=req["base"])


def task_report(db):
    report = core.Report(db)
    report.values["heavy"] = core.encode(prune_active_tasks(report, persist=False))
    return report


def prune_active_tasks(db, now=None, *, persist=True):
    """Drop heavy task slots whose last activity exceeded TASK_TTL and expire their bindings."""
    now = time.time() if now is None else now
    active = active_tasks(db)
    kept = []
    for n in active:
        rec = core.current_task(db, n)
        last_ts = _last_activity_ts(rec)
        # A lost heartbeat is not permission to write over a maintainer.
        if "previousBinding" in rec or (last_ts is not None and now - last_ts < TASK_TTL):
            kept.append(n)
            continue
        if not persist:
            continue
        dev = kv_get(db, f"prDevelopment:{n}", {})
        if core.development_active(dev):
            dev.update(step="expired", at=now_iso())
            previous = dev.pop("previousBinding", dev)
            kv_put(db, f"prDevelopment:{n}", previous)
        review = kv_get(db, f"task:{n}", {})
        if review.get("step") in ("reserve", "bind"):
            review.update(step="expired", at=now_iso())
            kv_put(db, f"task:{n}", review.pop("priorPass", review))
    if persist and kept != active:
        kv_put(db, "heavy", kept)
    return kept


def ui_candidate(db, item, pending):
    row = kv_get(db, "branchSnapshot", {}).get("rows", {}).get(str(item["number"]), {})
    return core.digest([pending, item.get("headRefOid"), item.get("baseRefOid"), item.get("title"),
                        item.get("body"), coord.signals(item), row.get("base") if pending.get("conflictTree") else None])


def dispatch_brief(db, item, binding, req, developing, link):
    """Keep operational context out of the message sent to the bound conversation."""
    number = item["number"]
    kind = "Issue" if item["kind"] == "issue" else "PR"
    action = ("实测" if binding.get("lane") == "ui" else
              "解冲突" if binding.get("mechanicalOnly") or req.get("purpose") == "conflict" else
              "验证" if binding.get("reproductionOnly") else
              "修复" if developing else "开发" if kind == "Issue" else "审查")
    ticket = uuid4().hex[:16]
    parent = os.getenv("EASYDICT_MAINTENANCE_TASK") or os.getenv("CODEX_THREAD_ID")
    brief = dict(ticket=ticket, thread=binding["thread"], trigger=policy.trigger(), parent=parent,
                 origin=os.getenv("EASYDICT_MAINTENANCE_ORIGIN") or os.getenv("CODEX_THREAD_ID"),
                 version=core.discussion_version(item), head=item.get("headRefOid"), base=item.get("baseRefOid"),
                 context=req.get("context"), action=action, binding=binding)
    kv_put(db, f"brief:{number}", brief)
    focus = " ".join(str(req.get("focus") or "").split())[:70]
    goal = f" · {focus}" if focus else ""
    entry = f"本地 dev · maintainer-inbox「自动交接」 {brief['trigger']} {ticket}"
    return dict(binding, ticket=ticket, message=f"{action} {link}{goal}  \n{entry}")


def task_receipt(db, item, req):
    number = item["number"]
    key = f"brief:{number}"
    brief = kv_get(db, key) or {}
    bound = core.current_task(db, number)
    if (number not in active_tasks(db) or bound.get("step") != "bind"
            or not brief or req.get("ticket") != brief["ticket"] or bound.get("thread") != brief["thread"]
            or brief["trigger"] != policy.trigger()):
        raise policy.Blocked("Refresh the task binding and candidate")
    changed = core.discussion_version(item) != brief["version"]
    if req["op"] == "task-read":
        return dict(changed=changed, version=brief["version"], receipt=brief.get("receipt"))
    if os.getenv("CODEX_THREAD_ID") != brief["thread"]:
        raise policy.Blocked("Use the bound task conversation")
    if req["op"] == "task-brief":
        return dict(brief, changed=changed)
    receipt = req.get("receipt")
    if not isinstance(receipt, dict) or not receipt or ("receipt" in brief and brief["receipt"] != receipt):
        raise policy.Blocked("Expected one structured result per assignment")
    kv_put(db, key, dict(brief, receipt=receipt))
    return dict(saved=True)


def task(db, req, number):
    if req.get("role") not in (None, "development"):
        raise policy.Blocked("Unknown task role")
    active = prune_active_tasks(db)
    review = kv_get(db, f"task:{number}", {})
    dev = kv_get(db, f"prDevelopment:{number}", {})
    developing = (req.get("role") == "development"
                  or (req["op"] == "touch" and req.get("role") is None and core.development_active(dev)))
    item = core.get_item(db, number)
    key = f"prDevelopment:{number}" if developing else f"task:{number}"
    old, counterpart = (dev, review) if developing else (review, dev)
    operation = "development" if developing or item["kind"] == "issue" else "review"
    directed = manual_trigger()
    if core.direct_task_busy(db, item) and not (req["op"] == "force-release" and directed and developing):
        raise policy.Blocked("Manual PR task in progress")
    if req["op"] != "reserve" and old.get("manualTask") and not directed:
        raise policy.Blocked("Do not take over a user-directed task")
    if req["op"] == "touch":
        if number not in active:
            raise policy.Blocked("Not the active task")
        old["lastActiveAt"] = now_iso()
        kv_put(db, key, old)
        return old
    if req["op"] == "force-release":
        if developing != core.development_active(dev):
            raise policy.Blocked("Task role mismatch")
        old.update(at=now_iso(), step="force-release", result=req.get("result") or "released")
        previous = old.pop("previousBinding", old) if developing else old.pop("priorPass", old)
        release(db, number, old)
        kv_put(db, key, previous)
        return old
    direct = req.get("current") is True if req["op"] == "reserve" else "previousBinding" in dev
    if direct:
        thread = (os.getenv("CODEX_THREAD_ID") or os.getenv("ANTIGRAVITY_CONVERSATION_ID")
                  or req.get("thread") or f"manual:{Path.cwd().resolve()}")
        if (not developing or not directed or item["kind"] != "pullRequest"
                or (req["op"] == "reserve" and item["state"] != "OPEN") or req.get("mechanicalOnly")):
            raise policy.Blocked("Current workspace requires a manual PR development task")
        if (req["op"] not in ("reserve", "cancel-reservation")
                and Path.cwd().resolve() != Path(dev["worktree"]).resolve()):
            raise policy.Blocked("Continue in the current manual PR workspace")
    if developing and (item["kind"] != "pullRequest"
                       or (review.get("issue") and not direct and not core.mechanical_only(db, item))):
        raise policy.Blocked("Use the original issue development task")
    if req["op"] != "reserve" and developing != core.development_active(dev):
        raise policy.Blocked("Task role mismatch")
    local = None
    if req["op"] in ("reserve", "bind") and not directed:
        patrol = kv_get(db, "patrol") or {}
        lane = req.get("lane", "work") if req["op"] == "reserve" else old.get("lane")
        if lane == "ui":
            binding = req["op"] == "bind"
            if mode() != "normal" or not any(core.verification_candidates(db, number=number, binding=binding)):
                raise policy.Blocked("UI verification unavailable")
            if binding and old.get("uiCandidate") != ui_candidate(db, item, kv_get(db, f"uiPending:{number}")):
                raise policy.Blocked("UI candidate changed since reservation")
        if patrol.get("uiOnly") and lane != "ui":
            raise policy.Blocked("UI continuation only")
        if not can_start(db, item, patrol, maintenance_time.scheduled_mode() == "normal"):
            raise policy.Blocked("Outside automatic start window or batch")
    if req["op"] in ("reserve", "bind") and req.get("purpose") == "manual-conflict":
        local = manual_conflict(db, item, req)
    if req["op"] != "reserve" and old.get("localConflict") and not directed:
        raise policy.Blocked("Do not take over a manual conflict task")
    if req["op"] == "reserve":
        mechanical = developing and not local and not directed and core.mechanical_only(db, item)
        repair = mechanical and req.get("mechanicalOnly") is True
        if not directed and not repair and (reason := core.pause_reason(db, item)):
            raise policy.Blocked(reason)
        if (old.get("pr") and kv_get(db, f"follow:{old['pr']}", {}).get("stage") != "fix"
                and policy.automation_delay("delivered-issue")):
            raise policy.Blocked("No repair requested for delivered issue")
        if direct:
            # Keep the inbox's inactive dispatch intact for the next patrol.
            if pending_pr_write(db, number, core.summary(db, number)["inflight"],
                                kv_get(db, f"waiting:{number}", {}), kv_get(db, f"invitation:{number}", {}),
                                kv_get(db, f"backup:{number}", {})):
                raise policy.Blocked("Reconcile pending PR writes first")
            old = dict(previousBinding=dev, thread=thread, worktree=str(Path.cwd().resolve()),
                       head=item["headRefOid"])
            if shares_workspace(review, old):
                raise policy.Blocked("Independent reviewer required")
        related = {number, review.get("issue"), old.get("pr")}
        if (old.get("issue") and kv_get(db, f"follow:{number}", {}).get("stage") == "fix"
                and policy.automation_delay("awaiting-repair")):
            raise policy.Blocked("Awaiting repair by the development task")
        if related.intersection(active):
            raise policy.Blocked("Task already active")
        pending = kv_get(db, f"uiPending:{number}")
        lane = req.get("lane", "work")
        if lane not in CAPACITY or (directed and lane != "work"):
            raise policy.Blocked("Expected an automatic task lane")
        if lane == "static" and (developing or item["state"] != "OPEN" or item["kind"] != "pullRequest" or item.get("isDraft")
                                 or mechanical or item["baseRefName"] != "dev" or core.assignment_blocked(db, item, active)):
            raise policy.Blocked("Static review requires a ready PR")
        if not directed and not available_slots(db)[lane]:
            policy.note(automationOnly=True)
            raise policy.Blocked("Automatic task capacity reached")
        check_binding(db, active, number, old)
        if not developing and item["kind"] == "pullRequest" and old.get("step") == "finish" and old.get("result") == "pass":
            old["priorPass"] = dict(old)
        if item["kind"] == "issue":
            old["reproductionOnly"] = req.get("purpose") == "reproduction"
        old["manualTask"] = directed
        old.pop("cleanup", None)
        old["lane"] = lane
        if lane == "ui":
            old["uiCandidate"] = ui_candidate(db, item, pending)
        old["trigger"] = policy.trigger()
        old.pop("localConflict", None)
        if local:
            old["localConflict"] = local
        old["mechanicalOnly"] = bool(mechanical)
        if pending and lane != "static" and not directed and not repair and (
                core.verification_needs_decision(item, core.latest_decision(db, number)) or not core.retry_due(pending)):
            # Do not let a background reservation consume a UI slot or clear the retry.
            if not (developing and req.get("purpose") == "conflict"
                    and any(row["number"] == number and row["head"] == req.get("head")
                            and row["base"] == req.get("base") for row in audit(db)["conflictReady"])):
                raise policy.Blocked("Verification retry not due" if not core.retry_due(pending)
                                     else "Awaiting maintainer decision")
        elif lane == "ui":
            kv_put(db, "uiIdle", None)
        workspaces.resume(db, old)
        kv_put(db, "heavy", active + [number])
    elif number not in active:
        raise policy.Blocked("Not the active task")
    elif req["op"] == "cancel-reservation":
        if old.get("step") not in ("reserve", "bind"):
            raise policy.Blocked("Only a reserved or bound task can be cancelled")
    elif req["op"] == "finish":
        if old.get("lane") == "static" and req.get("result") != "static_review":
            raise policy.Blocked("Static review cannot approve or deliver a PR")
        if not req.get("result"):
            raise policy.Blocked("Missing outcome")
        if developing:
            if not old.get("thread") or req.get("thread") != old["thread"] or req.get("stage"):
                raise policy.Blocked("Development cannot deliver a review")
            if direct:
                if req.get("head") != item["headRefOid"]:
                    raise policy.Blocked("Sync and confirm the delivered PR head")
                old.update(current=True, head=req["head"], base=item["baseRefOid"])
        elif req.get("result") == "static_review":
            # A local review may acknowledge a queue change, never an approval or a UI pass.
            note = req.get("report")
            if (item["kind"] != "pullRequest" or item["state"] != "OPEN" or core.hard_hold(db, item)
                    or old.get("step") != "bind" or not old.get("thread") or req.get("thread") != old["thread"]
                    or req.get("stage") or req.get("version") != core.discussion_version(item)
                    or (req.get("head"), req.get("base")) != (item["headRefOid"], item["baseRefOid"])
                    or not isinstance(note, dict) or not pr_review.filled(note, *pr_review.WEIGHTS, "alternative", "next")
                    or not isinstance(note.get("scores"), dict) or set(note["scores"]) != set(pr_review.WEIGHTS)
                    or any(v is not None and not pr_review.valid_score(v) for v in note["scores"].values())):
                raise policy.Blocked("Expected a bound local assessment on the current PR")
            old.update(head=req["head"], base=req["base"], stage="manual")
            kv_put(db, f"reviewNote:{number}", dict(report=note, reviewed=core.review_input(item),
                   readyForUI=req.get("readyForUI") is True,
                   head=req["head"], base=req["base"], thread=old["thread"], at=now_iso()))
        elif core.manual_review(db, item):
            if req.get("stage") or req.get("thread") != old.get("thread"):
                raise policy.Blocked("Stop the existing review without scheduling follow-up")
        elif item["kind"] == "pullRequest":
            if not old.get("thread") or req.get("thread") != old["thread"]:
                raise policy.Blocked("Review thread mismatch")
            stage = req.get("stage")
            revision_changed = (req.get("head"), req.get("base")) != (item["headRefOid"], item["baseRefOid"])
            if revision_changed:
                old["revisionChanged"] = True
                if stage == "merge":
                    stage = "review"
            elif stage == "merge" and req["result"] != "pass":
                raise policy.Blocked("Merge requires review pass")
            old.update(head=req.get("head") or item["headRefOid"],
                       base=req.get("base") or item["baseRefOid"], stage=stage)
            follow(db, number, stage)
        elif old.get("pr") and kv_get(db, f"follow:{old['pr']}", {}).get("stage") == "fix":
            if not core.manual_review(db, core.get_item(db, old["pr"])):
                follow(db, old["pr"], "manual")
    else:
        if local != old.get("localConflict"):
            raise policy.Blocked("Conflict scope or revision changed since reservation")
        if not local and not old.get("manualTask") and core.mechanical_only(db, item) and not old.get("mechanicalOnly"):
            raise policy.Blocked("Stop the prior task before mechanical conflict work")
        if not isinstance(req.get("thread"), str) or not req["thread"].strip() or (old.get("thread") and old["thread"] != req["thread"]):
            raise policy.Blocked("Missing or conflicting thread")
        if old.get("issue") and kv_get(db, f"task:{old['issue']}")["thread"] == req["thread"]:
            raise policy.Blocked("Independent reviewer required")
        if ("branch" in req and old.get("branch") not in (None, "HEAD", req["branch"])):
            raise policy.Blocked("Conflicting task branch")
        temporary = req.get("temporary") is True
        if old.get("workspace") and req.get("worktree", old["worktree"]) != old["worktree"]:
            raise policy.Blocked("Resume the retained workspace")
        if temporary:
            branch = req.get("branch")
            if (directed or old.get("step") != "reserve" or old.get("workspace") or "worktree" in req
                    or (operation == "development" and (not branch or not is_task_name(branch)))
                    or (operation == "review" and branch is not None)):
                raise policy.Blocked("Expected a new automatic workspace")
            token = uuid4().hex
            req = dict(req, worktree=str(core.ROOT / "worktrees" / token), branch=branch or "HEAD")
        if developing or item["kind"] == "issue":
            tree = req.get("worktree", old.get("worktree"))
            branch = req.get("branch", old.get("branch"))
            if (not isinstance(tree, str) or not Path(tree).is_absolute()
                    or (not direct and Path(tree).resolve() == Path(__file__).resolve().parents[4])
                    or not isinstance(branch, str) or not branch.strip()
                    or branch in ("dev", "main", "master") or (developing and branch == "HEAD")):
                raise policy.Blocked("Independent development worktree and task branch required")
            req = dict(req, worktree=str(Path(tree).resolve()))
        if direct:
            root = subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()
            current = subprocess.check_output(["git", "branch", "--show-current"], text=True).strip()
            if req["worktree"] != old["worktree"] or Path(root).resolve() != Path.cwd().resolve() or current != branch:
                raise policy.Blocked("Bind the current worktree and branch")
        if shares_workspace(counterpart, {**old, **req}):
            raise policy.Blocked("Development and review must use separate threads and worktrees")
        old.update({k: req[k] for k in ("thread", "worktree", "branch") if k in req})
        check_binding(db, active, number, old)
        if not directed:
            # Validate before creating a worktree, which a database rollback cannot undo.
            kind = "Issue" if item["kind"] == "issue" else "PR"
            link = core.post_link(number, kind, req.get("anchor", "").removeprefix("#"))
        if temporary:
            source = core.get_item(db, old["pr"]) if item["kind"] == "issue" and old.get("pr") else item
            workspaces.create(db, source, number, req["branch"] if operation == "development" else None, req["thread"], token)
            old["workspace"] = token
    now_stamp = now_iso()
    old.update(at=now_stamp, step=req["op"], result=req.get("result"))
    if req["op"] in ("reserve", "bind"):
        old["lastActiveAt"] = now_stamp
    if req["op"] in ("finish", "cancel-reservation"):
        previous = old.pop("previousBinding", old)
        prior = old.pop("priorPass", None)
        if prior and (req["op"] == "cancel-reservation" or req.get("result") == "static_review"):
            previous = prior
        managed = bool(old.get("workspace"))
        release(db, number, old, published=item["headRefOid"] if developing else None)
        if managed and previous is prior:
            # Restore the review decision, never a checkout that was just removed.
            for field in ("worktree", "workspace", "branch", "cleanup"):
                previous.pop(field, None)
                if field in old:
                    previous[field] = old[field]
        kv_put(db, key, previous)
        return old
    if req["op"] == "bind" and not directed:
        lane = old.get("lane", "work")
        old["startTokens"] = nightly.baseline(db, old["thread"], lane)
        nightly.count(db, lane)
    kv_put(db, key, old)
    if req["op"] == "reserve":
        kv_put(db, f"brief:{number}", None)
        dispatch = "resume" if old.get("thread") else "lookup"
        kind = "Issue" if item["kind"] == "issue" else "PR"
        role = ("验证" if old.get("reproductionOnly") else "开发") if kind == "Issue" else ("修复" if developing else "审查")
        return dict(old, dispatch="current" if direct else dispatch, taskRole=operation,
                    titlePrefix=None if direct else f"[自动] {kind} #{number} · {role} · ")
    if req["op"] == "bind" and not directed:
        return dispatch_brief(db, item, old, req, developing, link)
    return old


def check_credits(db, evidence, message):
    credits = contribution.prepare(db, evidence)
    contribution.check_trailers(credits, message)
    return credits


def merge_gate(db, item, message, integration=None):
    import merge_issues
    if core.ui_blocked(db, item):
        raise ValueError("Pending UI verification")
    core.guard(db, item, {})
    n = item["number"]
    if reason := core.pause_reason(db, item):
        raise ValueError("Merge paused: " + reason)
    if core.codex_state(db, item) == "findings":
        raise ValueError("Outstanding Codex findings")
    evidence = db.execute("SELECT evidence_json,pending_manual,inflight_token FROM items WHERE number=?", (n,)).fetchone()
    if evidence[1] or evidence[2] or next_action(db, item)[0] in ("deferred", "reconcile", "inflight"):
        raise ValueError("Unresolved manual or inflight action")
    ev = json.loads(evidence[0] or "{}")
    if (not reviewer_invites.reviewable(item) or not item["files"]
            or any(l["name"] == "needs decision" for l in item["labels"])):
        raise ValueError("PR requires manual review")
    if (kv_get(db, f"follow:{n}", {}).get("stage") != "merge"
            or not reviewer_invites.accepted(item, kv_get(db, f"task:{n}", {}), ev)
            or (ev.get("head"), ev.get("base")) != (item["headRefOid"], item["baseRefOid"])
            or not pr_review.candidate(item, ev, db=db)):
        raise ValueError("Current independent review and merge stage required")
    if not core.members_current(db, ev, live=True):
        raise ValueError("Associated evidence changed or is unavailable")
    credits = contribution.prepare(db, ev)
    if core.api("user")["login"] != "tisfeng":
        raise ValueError("Unexpected maintainer account")
    if not safe_files(item, ev):
        raise ValueError("PR files require manual review")
    info = core.api(f"repos/{core.REPO}/pulls/{n}")
    if (info["mergeable_state"] != "clean" or info["head"]["sha"] != ev["head"]
            or info["base"]["sha"] != ev["base"] or pr_review.many_commits(ev["head"], ev["base"], info["commits"])):
        raise ValueError("Complex, blocked or stale PR")
    checks = json.loads(subprocess.check_output([
        "gh", "pr", "checks", str(n), "-R", core.REPO, "--required", "--json", "name,state"
    ], timeout=60))
    if ev["risk"] == "dependency":
        # Website CI is path-filtered and absent from the required checks.
        jobs = json.loads(subprocess.check_output([
            "gh", "pr", "checks", str(n), "-R", core.REPO, "--json", "workflow,name,state"
        ], timeout=60))
        if not website_dependencies.ci_passed(jobs):
            raise ValueError("Website CI missing or incomplete")
    live = next(core.fetch("pullRequest", n))
    if (not {"GitGuardian Security Checks", "Build (macOS)"} <= {c["name"] for c in checks}
            or any(c["state"] != "SUCCESS" for c in checks)
            or (live["headRefOid"], live["baseRefOid"]) != (ev["head"], ev["base"])
            or core.api(f"repos/{core.REPO}/branches/dev")["commit"]["sha"] != (integration or {}).get("tip", ev["base"])):
        raise ValueError("Checks incomplete or activity changed")
    if (core.hard_hold(db, live) or core.pause_reason(db, live)
            or core.codex_state(db, live) == "findings"
            or not reviewer_invites.reviewable(live)
            or any(l["name"] == "needs decision" for l in live["labels"])
            or not core.version_matches(live, core.discussion_version(item))):
        raise ValueError("Live PR state or activity changed")
    if not pr_review.candidate(live, ev, live=True, db=db):
        raise ValueError("Current assessment and maintainer approval required")
    if not manual_trigger() and review_report.latest_outcome(live) != "pass":
        raise ValueError("Publish and verify the bot review on the current head before automatic merge")
    return merge_issues.before(db, n, (integration or {}).get("tip", ev["base"]), ev["head"],
                               credits=credits, message=message, integration=integration)


def safe_path(path):
    if re.search(r"(?i)(security|privacy|credential|keychain|permission|signing|migration|/auth|/update|AGENTS\.md)", path):
        return False
    return (path in ("README.md", "README_ZH.md") or
            (path.startswith("docs/user-docs/") and path.endswith(".md")) or
            (path.startswith(("Easydict/", "EasydictTests/")) and
             path.endswith((".swift", ".m", ".h", ".strings", ".xcstrings"))))


def safe_files(item, evidence):
    paths = {f["path"] for f in item["files"]}
    if evidence.get("risk") == "dependency":
        return website_dependencies.eligible(item, paths)
    project = "Easydict.xcodeproj/project.pbxproj"
    if project in paths:
        return (evidence.get("risk") == "localization" and all(map(safe_path, paths - {project}))
                and any(p.endswith(".xcstrings") for p in paths)
                and pr_review.localization_project(item, project))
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


def branch_refresh_needed(pr, row, base):
    return (row.get("headRefOid") != pr["headRefOid"] or row.get("baseRefName") != pr["baseRefName"]
            or base != pr.get("baseRefOid") or not branch_update.base_tip(row)
            or row.get("mergeStateStatus") == "UNKNOWN" or row.get("mergeable") not in ("MERGEABLE", "CONFLICTING"))


def current_branches(db, report, snapshot):
    rows = {row["number"]: row for row in snapshot["rows"]}
    bases = snapshot.setdefault("bases", {})
    changed = False
    for n, pr in open_items(report, "pullRequest"):
        row = rows.get(n, {})
        if not branch_refresh_needed(pr, row, bases.get(str(n))):
            continue
        fresh = core.query(f"pullRequest(number:{n}){{{branch_update.FIELDS}}}")["pullRequest"]
        if (fresh and fresh["state"] == "OPEN" and fresh["headRefOid"] == pr["headRefOid"]
                and fresh["baseRefName"] == pr["baseRefName"]):
            rows[n] = fresh
            bases[str(n)] = pr.get("baseRefOid")
        else:
            rows.pop(n, None)
        changed = True
    if changed:
        snapshot["rows"] = list(rows.values())
        kv_put(db, "patrolBranches", snapshot)
    return snapshot["rows"]


def next_batch(db, req, scanned=None):
    """Refresh arrivals and rank runnable work without serializing the entire ledger."""
    owner = owner_check(db, req)
    current = kv_get(db, "patrol")
    scope = current["numbers"] if current.get("realtime") else None
    if scope is not None:
        posts = {}
        for n in scope:
            item = core.get_item(db, n)
            if not item:
                posts[n] = dict(action="missing")
                continue
            pr = item["kind"] == "pullRequest"
            post = posts[n] = dict(link=core.post_link(n, "PR" if pr else "Issue"), state=item["state"])
            if item["state"] != "OPEN":
                continue
            if core.protected(db, item) or core.pause_reason(db, item):
                post["action"] = "protected"
            elif n in active_tasks(db):
                post["action"] = "inflight"
            elif pr:
                post["action"], post["owner"] = next_action(db, item, None)
                post.update(ci=core.ci_state(item), openThreads=sum(not t["isResolved"] for t in item["reviewThreads"]))
            else:
                post["action"] = "check_feedback"
        plan = dict(posts=posts, free=available_slots(db))
    else:
        report = task_report(db)
        snapshot = kv_get(db, "patrolBranches", {})
        if scanned is not None and not owner["synced"]:
            actions = scanned["progress"]
        elif snapshot.get("id") == current["id"]:
            rows = current_branches(db, report, snapshot)
            actions, _ = branch_actions(report, rows, branch_update.plan(report, rows))
        else:
            actions = progress(report)
        plan = dict(dispatch=dispatch_plan(report, actions),
                    priority=[dict(number=n, **actions[n]) for n in priority(report, actions)
                              if actions[n]["owner"] == "bot"])
    if (req["op"] == "process-event" or owner["synced"]) and scope != [] and not current.get("uiOnly"):
        admission = pr_admission.discovery(db, kv_get(db, "prDiscovery"), scope)
        plan.update(admission=admission, issuePRs=list(issue_pr.pending(db, scope)))
    return dict(mode=mode(), **owner, **plan)


def collect_event(db, event, reuse=None):
    """Read-only network phase. The caller checks the ledger revision before applying."""
    if event is None:
        targets = {n for row in kv_get(db, "nightQueue", {}).values() for n in row["numbers"] if n}
        observed = recovery.collect(db, int(time.time()))
        targets.update(observed[1].get("numbers", []))
        inputs = collect_scan(db, targets)
        return dict(scan=inputs, audit=observed, security=security_alerts.collect(db),
                    closed=closed_pr_labels.collect(db, shanghai_day(inputs[0])),
                    policy=pr_admission.policy(), fetched=core.fetch_many(inputs[3]))
    reuse = reuse or {}
    fetched = core.fetch_many([n for n in event["numbers"] if n not in reuse])
    fetched[0].update(reuse)
    cached = kv_get(db, "prDiscovery")
    if not cached or any(i["kind"] == "pullRequest" or pr_admission.has_invitation_label(i)
                         or any(pr_admission.comment_command(c) or "/invite" in (c.get("body") or "") for c in i["comments"])
                         for i in fetched[0].values()):
        cached = pr_admission.policy()
    return dict(fetched=fetched, policy=cached)


def complete_scan(db, prepared=None):
    result = scan(db, prepared)
    result["security"] = security_alerts.sync(db, (prepared or {}).get("security"))
    if current := kv_get(db, "patrol"):
        kv_put(db, "patrol", dict(current, scanned=True, securityErrors=result["security"]["errors"]))
    return result


def take_plan(db, req):
    saved = kv_get(db, "localPlan")
    if not saved or saved["wake"] != req.get("wake") or _active_patrol(db):
        return
    event = kv_get(db, "webhook") or {}
    if req.get("full"):
        if nightly.covered(db, time.time()) or saved["day"] != shanghai_day():
            return
    elif (event.get("wake") != saved["wake"] or event.get("completed")
          or event.get("ids") != saved["deliveries"]):
        return
    kv_put(db, "localPlan", None)
    if (not 0 <= time.time() - saved["at"] <= 300 or saved["day"] != shanghai_day()
            or saved["revision"] != ledger_revision(db)):
        nightly.count(db, "snapshotExpired")
        return
    inputs = saved["inputs"]
    items, missing = inputs["fetched"]
    inputs["fetched"] = {i["number"]: i for i in items}, set(missing)
    nightly.count(db, "snapshotReused")
    return inputs


def ledger_revision(db):
    # Exclude transport counters, but invalidate on handoffs, human overrides and new deliveries.
    return core.digest([db.execute("SELECT number,version,synced_at,inflight_token,decision_state,wake,pending_manual,"
                                   "json_extract(item_json,'$.commits') FROM items ORDER BY number").fetchall(),
                        db.execute("SELECT token,status FROM actions WHERE status!='done' ORDER BY token").fetchall(),
                        db.execute("SELECT max(id) FROM decisions").fetchone(),
                        db.execute("SELECT key,value FROM kv WHERE key NOT IN ('localPlan','dispatchStatus','relayHealth',"
                                   "'webhook','dailyFullRetry','usageAfter','settling','relayAck','recentDeliveries') "
                                   "AND key NOT GLOB 'activity:*' AND key NOT GLOB 'threadUsage:*' AND key NOT GLOB 'usage:*' ORDER BY key").fetchall()])


def process_event(db, req, *, prepared=None):
    if ("wake" in req) == (req.get("full") is True):
        raise ValueError("Supply a wake or full=true")
    if prepared is None:
        prepared = take_plan(db, req)
    claim = patrol(db, dict(op="begin", **({"wake": req["wake"]} if "wake" in req else {"full": True})),
                   processing=True, prepared=prepared)
    if "id" not in claim:
        return dict(status="busy" if "busy" in claim else "skipped", reason=claim.get("skipped"))
    numbers = claim.get("numbers", [])
    result = dict(id=claim["id"], numbers=numbers, full=claim["full"],
                  realtime=claim.get("realtime", False), uiOnly=claim.get("uiOnly", False))
    if claim["full"]:
        scan_result = complete_scan(db, prepared)
        if unknown := scan_result["branches"].get("unknown"):
            result["unknownBranches"] = unknown
        result.update({k: v for k, v in claim.items() if k in ("recovery", "qualityDue", "codexDue")})
        result.update({k: scan_result[k] for k in ("conflictLabelChanges", "branchRetry", "verifyFirst",
                                                  "backlogBatch", "reviewReady", "openReviewThreads") if scan_result.get(k)})
    else:
        if numbers and not claim.get("uiOnly"):
            kv_put(db, "prDiscovery", prepared["policy"] if prepared else pr_admission.policy())
        before = {n: core.get_item(db, n) for n in numbers}
        scan_result = core.sync_numbers(db, numbers, fetched=(prepared or {}).get("fetched")) if numbers else {}
        result["changes"] = {n: nightly.delta(before[n], core.get_item(db, n)) for n in numbers}
    result["sync"] = {k: scan_result[k] for k in ("changed", "gone", "releasePending", "missingMergeSnapshot",
                      "prInvitations", "closedPRHistory") if scan_result.get(k)}
    if claim["full"] or claim.get("security"):
        result["security"] = security_alerts.status(db)
    result.update(next_batch(db, dict(op="process-event", id=claim["id"]),
                             scan_result if claim["full"] else None))
    return result


def run(db, req):
    op = req["op"]
    if op in ("process-event", "next"):
        if policy.trigger() != "webhook" or os.getenv("EASYDICT_MAINTENANCE") != "1":
            raise policy.Blocked("Webhook only")
        if op == "next":
            return next_batch(db, req)
        plan = process_event(db, req)
        if "id" in plan:
            nightly.count(db, "agentStarted")
        return plan
    if op == "cleanup":
        if not re.fullmatch("[0-9a-f]{32}", req["token"]):
            raise ValueError("Expected a workspace receipt")
        return workspaces.cleanup(db, req["token"])
    if op == "integration":
        return pr_review.integration(req["head"], req["tip"]) or {"current": True}
    if op == "security":
        return security_alerts.run(db, req)
    if op in ("begin", "end", "reset") or (op == "touch" and "number" not in req):
        result = patrol(db, req)
        if op == "end" and policy.trigger() == "webhook" and not req.get("force"):
            successful = result.get("status") == "ended" and req.get("completed") is True
            nightly.count(db, "agentCompleted" if successful else "agentIncomplete")
        return result
    if op in ("pr-admission", "pr-assess"):
        return pr_admission.run(db, req)
    if op == "issue-pr":
        return issue_pr.run(db, req)
    if op == "invitation-state":
        if not manual_trigger():
            raise policy.Blocked("Use the active patrol admission queue")
        return invitation_state.run(db, req)
    if op == "issue-progress":
        return issue_progress(task_report(db))
    if op == "digest":
        if "sections" in req:
            fields = req["sections"]
            if not isinstance(fields, list) or not fields or not all(isinstance(k, str) for k in fields):
                raise ValueError("Expected digest field names")
            data = daily_brief(db)
            if data.get("reported") == data["date"]:
                return dict(date=data["date"], reported=data["date"])
            return {k: data[k] for k in fields}
        return daily_brief(db, compact=req.get("compact") is True) if req.get("brief") is True else digest(db)
    if op in ("branches", "scan", "handoff", "update-branch", "conflict-plan", "preview-conflict",
              "resolve-conflict", "preview-repair", "apply-repair", "gate"):
        prune_active_tasks(db)
    if op == "branches":
        if _active_patrol(db):
            raise ValueError("Patrol in progress")
        return refresh_branches(db)
    if op == "scan":
        current = _active_patrol(db)
        if current and (current["id"] != req.get("id") or not current["full"]):
            raise ValueError("Not the active full patrol")
        return complete_scan(db)
    if op == "status":
        batch = kv_get(db, "patrol") or {}
        if batch.get("realtime") and policy.trigger() in ("webhook", "auto"):
            return dict(realtime=True, mode=mode(), numbers=batch["numbers"], free=available_slots(db),
                        activity=nightly.activity(db),
                        security=security_alerts.status(db) if batch.get("security") else None)
        return status(db, req.get("section"))
    if op == "owner-check":
        return owner_check(db, req)
    if op == "closed-pr-labels":
        if not manual_trigger():
            raise policy.Blocked("Manual history cleanup only")
        if "number" not in req:
            return closed_pr_labels.history(db)
        return closed_pr_labels.retire(db, core._parse_positive_number(req["number"]), approved=req.get("approved"))
    if op == "verify-credits":
        pending = kv_get(db, "creditPending:" + req["commit"])
        if pending:
            if pending["credits"] != req["credits"]:
                raise ValueError("Use the frozen contribution list")
            return branch_update.verify_credits(db, pending)["creditReceipt"]
        return contribution.verify(req["commit"], req["credits"])
    if op == "reported":
        pr_admission.report(db, req.get("autoClosedReceipts", []))
        kv_put(db, "report", core.today())
        return core.today()
    n = core._parse_positive_number(req["number"])
    if op in ("mail-review", "mail-backfill"):
        return mail_backfill(db, n, req)
    if op == "mail-check":
        return check_notifications(db, n, req)
    if op == "merge-before":
        import merge_issues
        if req.get("method", "local") != ("local" if req.get("local") is not None else "squash"):
            raise ValueError("Supply local commit SHA or explicitly select method=squash")
        if not core.members_current(db, req) or not core.members_current(db, req, live=True):
            raise ValueError("Contribution source changed, refresh before merging")
        return merge_issues.before(db, n, req["base"], req["head"],
                                   credits=contribution.prepare(db, req), local=req.get("local"),
                                   message=req.get("message"), withdrawals=req.get("withdrawals"), integration=req.get("integration"))
    if op == "merge-after":
        import merge_issues
        result = merge_issues.after(db, n, req.get("fixed"), req.get("replies"))
        if result.get("verifiedAt") or result.get("status") == "closed-without-merge":
            result["closedPRLabels"] = closed_pr_labels.on_close(db, n)
        return result
    if op == "owner-takeover":
        if not manual_trigger():
            policy.note(automationOnly=True)
            raise policy.Blocked("Manual takeover required")
        item = core.get_item(db, n)
        if (not item or item["kind"] != "pullRequest" or item["state"] != "OPEN"
                or core.hard_hold(db, item) or not core.version_matches(item, req.get("version"))
                or not req.get("reason", "").strip() or core.api("user")["login"] != "tisfeng"):
            raise ValueError("Missing current owner instruction")
        state = kv_get(db, f"manualReview:{n}", {})
        if (state.get("active") and state.get("reason") == "taken-over"
                and state.get("instruction") == req["reason"]):
            return state
        state.update(active=True, since=now_iso(), reason="taken-over", instruction=req["reason"])
        kv_put(db, f"manualReview:{n}", state)
        core.protect_review(db, item)
        return state
    if op == "manual-review":
        return manual_handoff(db, n, req)
    if op in ("update-branch", "check-branch", "conflict-plan", "preview-conflict", "resolve-conflict", "preview-repair", "apply-repair"):
        return branch_update.run(db, n, req)
    if op == "mail":
        return mail_update(db, req)
    item = core.get_item(db, n)
    if not item:
        raise ValueError("Unknown number")
    control = op in ("context", "direction") and core.manual_review(db, item) and not core.hard_hold(db, item)
    if op in ("task-brief", "task-return", "task-read"):
        return task_receipt(db, item, req)
    if op == "context":
        if not control:
            core.guard(db, item, {})
        return dict(version=core.discussion_version(item), **core.direction_context(db, item))
    if op in ("prepare-credits", "check-credits"):
        import merge_issues
        core.guard(db, item, {}, operation="credits")
        if not core.members_current(db, req) or not core.members_current(db, req, live=True):
            raise ValueError("Contribution source changed, refresh before verifying")
        credits = (contribution.prepare(db, req) if op == "prepare-credits"
                   else check_credits(db, req, req.get("message")))
        if credits and item["kind"] == "pullRequest" and item["state"] == "OPEN":
            merge_issues.remember_credits(db, n, item["headRefOid"], credits, preparing=True)
        if op == "prepare-credits":
            return dict(number=n, members=req.get("members", {}), credits=credits)
        return dict(number=n, checked=len(credits))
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
    if (op in ("reserve", "bind") and req.get("role") == "development"
            and req.get("mechanicalOnly") is True and core.mechanical_only(db, item)):
        branch = core.query(f"pullRequest(number:{n}){{{branch_update.FIELDS}}}")["pullRequest"]
        if (not branch or branch["headRefOid"] != item["headRefOid"]
                or branch_update.eligibility(db, branch) != "conflict"):
            raise ValueError("No eligible mechanical conflict")
        return task(db, req, n)
    if not control and op not in ("finish", "cancel-reservation", "force-release", "touch", "cancel"):
        operation = op
        if op in ("reserve", "bind"):
            operation = "development" if req.get("role") == "development" or item["kind"] == "issue" else "review"
        check_issue = item["kind"] == "issue" and op in ("handoff", "ui-pending", "ui-defer", "reserve")
        core.guard(db, item, req if check_issue else {}, operation=operation)
    if op in ("quality-pass", "quality-incomplete"):
        return quality.review(db, item, req)
    if op == "handoff" and item["kind"] == "issue" and kv_get(db, f"task:{n}", {}).get("reproductionOnly"):
        raise ValueError("A reproduction task cannot deliver a PR")
    if op in ("ui-pending", "ui-defer", "ui-done", "ui-clear"):
        if op == "ui-clear":
            db.execute("DELETE FROM kv WHERE key IN (?,?)", (f"uiPending:{n}", f"uiResult:{n}"))
            return n
        updating_pr = item["kind"] == "pullRequest" and op in ("ui-pending", "ui-defer")
        if (updating_pr or req.get("version")) and not core.version_matches(item, req.get("version")):
            raise ValueError("Stale verification")
        reason = (req.get("reason") or "").strip()
        if not reason:
            raise ValueError("Record verification evidence or next step")
        ver = core.discussion_version(item)
        if op == "ui-done":
            outcome = req.get("outcome", "verified")
            reuse = req.get("reuse")
            if reuse is not None:
                receipt = core.local_verification(db, item)
                pending = kv_get(db, f"uiPending:{n}", {})
                if (not receipt or receipt["match"] != "exact" or outcome != "verified"
                        or pending.get("conflictTree") or not isinstance(reuse, list) or not reuse
                        or not all(isinstance(k, str) and k.startswith("ui.") and k in receipt["checks"] for k in reuse)
                        or not core.version_matches(item, req.get("version"))):
                    raise ValueError("Missing matching local UI evidence")
            if outcome not in ("verified", "cancelled"):
                raise ValueError("Expected outcome verified or cancelled")
            if outcome == "verified" and mode() != "normal":
                raise ValueError("No UI verification in quiet mode")
            if outcome == "verified" and not manual_trigger():
                task_info = core.current_task(db, n)
                if n not in active_tasks(db) or task_info.get("lane") != "ui" or task_info.get("step") != "bind":
                    raise policy.Blocked("Reserve and bind the UI lane first")
                pending = kv_get(db, f"uiPending:{n}", {})
                if task_info.get("uiCandidate") != ui_candidate(db, item, pending):
                    raise policy.Blocked("Candidate changed during UI verification")
                if not pending:
                    raise policy.Blocked("Missing UI queue entry")
                count = "uiCount:" + core.today()
                kv_put(db, count, kv_get(db, count, 0) + 1)
                kv_put(db, "uiStreak", (kv_get(db, "uiStreak", 0) + 1) % 4)
            result = dict(outcome=outcome, reason=reason, version=ver, at=now_iso())
            if item["kind"] == "pullRequest":
                result.update(head=item["headRefOid"], base=item["baseRefOid"])
            if reuse:
                result.update(reuse={k: receipt["checks"][k] for k in reuse})
            if req.get("attempt") == "not-reproduced":
                if outcome != "verified" or item["kind"] != "issue" or not quality.is_bug(item):
                    raise ValueError("Expected a completed Bug reproduction attempt")
                result.update(attempt=req["attempt"], channel=req.get("channel"), testedVersion=req.get("testedVersion"),
                              submission=core.digest(quality.submitted(item)))
            kv_put(db, f"uiResult:{n}", result)
            db.execute("DELETE FROM kv WHERE key=?", (f"uiPending:{n}",))
            return n
        if item["state"] != "OPEN":
            raise ValueError("Closed item")
        previous = kv_get(db, f"uiPending:{n}", {})
        # A renewed assessment replaces the old deferral, including legacy review fields.
        pending = dict(since=previous.get("since"), head=item["headRefOid"]) if updating_pr else previous.copy()
        pending.update(reason=reason, version=ver, since=pending.get("since") or now_iso())
        if previous.get("progressAt"):
            pending["progressAt"] = previous["progressAt"]
        pending.pop("quiet", None)
        if mode() == "quiet" and op == "ui-pending" and not req.get("retryAfter"):
            pending["quiet"] = True
        if updating_pr:
            reviewed = core.review_input(item)
            if req.get("checked") is True and req["version"] != ver:
                raise ValueError("Refresh the full discussion before acknowledging review")
            if req.get("checked") is True or previous.get("reviewed") == reviewed:
                pending["reviewed"] = reviewed
        if updating_pr and "conflictTree" in req:
            row = kv_get(db, "branchSnapshot", {}).get("rows", {}).get(str(n), {})
            if (row.get("mergeable") != "CONFLICTING" or row.get("head") != item["headRefOid"]
                    or not row.get("base") or row["base"] != req.get("base")
                    or not re.fullmatch("[0-9a-f]{40}", str(req["conflictTree"]))):
                raise ValueError("Refresh conflict revisions before recording a candidate")
            pending.update(conflictTree=req["conflictTree"], base=row["base"])
            # Recording a background candidate does not reassess foreground availability.
            if previous.get("head") == row["head"] and not core.retry_due(previous):
                pending.update({key: previous[key] for key in ("blocker", "retryAfter", "awaitChange") if key in previous})
        if req.get("retryAfter") is not None:
            retry = req["retryAfter"]
            if updating_pr:
                blocker = req.get("blocker")
                now = time.time()
                if (not isinstance(blocker, str) or not blocker.strip()
                        or not isinstance(retry, (float, int)) or not now < retry <= now + 86400):
                    raise ValueError("Provide a current blocker and a recheck within 24 hours")
                pending["blocker"] = blocker
                if (op == "ui-defer" and previous.get("head") == item["headRefOid"]
                        and previous.get("blocker") == blocker and core.retry_due(previous)):
                    pending["awaitChange"] = True
            pending["retryAfter"] = retry
        # Count a fresh window when the environment becomes available again.
        if not updating_pr and not req.get("retryAfter") and core.retry_due(previous):
            for field in ("retryAfter", "blocker", "awaitChange"):
                pending.pop(field, None)
        if req.get("advanced") is True or (previous.get("retryAfter") and not pending.get("retryAfter")):
            pending["progressAt"] = now_iso()
        if updating_pr and previous and previous != pending:
            kv_put(db, f"previousVerification:{n}", previous)
        kv_put(db, f"uiPending:{n}", pending)
        return n
    if op in ("reviewers", "invite", "remind", "backup"):
        return reviewer_invites.run(db, req, item)
    if op == "handoff" and item["kind"] == "issue" and item["state"] == "OPEN":
        return handoff(db, req, n)
    if op == "follow" and item["kind"] == "pullRequest":
        if not core.version_matches(item, req.get("version")) or not kv_get(db, f"task:{n}"):
            raise ValueError("Stale or unbound follow-up")
        active = active_tasks(db)
        if req.get("stage") == "fix":
            core.guard(db, item, req)
            branch = core.query(f"pullRequest(number:{n}){{{branch_update.FIELDS}}}")["pullRequest"]
            if (not branch or branch.get("headRefOid") != item["headRefOid"]
                    or branch_update.eligibility(db, branch) != "conflict"):
                raise ValueError("Expected a current conflict on the delivered PR")
        if req.get("stage") == "merge":
            core.guard(db, item, req)
            if (next_action(db, item)[0] != "prepare_merge"
                    or merge_readiness(db, item, live=True) != "merge"):
                raise ValueError("Re-review required before merge")
            return follow(db, n, "merge")
        if (req.get("stage") not in ("review", "manual", "done", "fix")
                or {n, kv_get(db, f"task:{n}").get("issue")}.intersection(active)):
            raise ValueError("Re-review required before merge")
        task_info = kv_get(db, f"task:{n}")
        if req["stage"] in ("manual", "done") and not manual_trigger() and review_outcome(db, item):
            raise ValueError("Publish the current review before ending follow-up")
        if (req["stage"] == "manual" and task_info.get("stage") == "ci"
                and kv_get(db, f"follow:{n}", {}).get("stage") == "ci"):
            task_info["stage"] = "manual"
            kv_put(db, f"task:{n}", task_info)
        return follow(db, n, req["stage"])
    if op in ("reserve", "bind", "finish", "cancel-reservation", "force-release", "touch"):
        result = task(db, req, n)
        current = kv_get(db, "patrol") or {}
        if (op == "finish" and policy.trigger() == "webhook" and current.get("full")
                and current.get("id") == req.get("patrolId") and not _patrol_expired(current, time.time())):
            db.commit()  # A failed refresh must not undo a completed task.
            try:
                return dict(result, next=next_batch(db, dict(op="next", id=current["id"])))
            except (core.ApiError, OSError, subprocess.SubprocessError) as error:
                db.rollback()
                return dict(result, refreshError=type(error).__name__)
        return result
    key = f"notice:{n}"
    if op == "cancel":
        kv_put(db, key, None)
        return n
    if not core.version_matches(item, req.get("version")) or (item["state"] != "OPEN" and op != "direction"):
        raise ValueError("Stale or closed item")
    if op == "direction":
        return coord.record_direction(db, item, req, control)
    if op == "owner-delivered":
        goal = kv_get(db, f"ownerGoal:{n}", {})
        if (item["kind"] != "pullRequest" or not core.owner_pending(db, item)
                or goal.get("goal") == "merge" or not req.get("head")
                or req["head"] != item["headRefOid"] or not req.get("evidence", "").strip()
                or n in active_tasks(db) or core.ui_blocked(db, item)):
            raise ValueError("Verify the requested fix on the current PR head first")
        core.end_owner_goal(db, item, dict(head=req["head"], evidence=req["evidence"]))
        return owner_queue(db, core.realtime_scope(db))
    if op == "labels":
        return core.preview(db, [req])
    if op == "notice":
        return schedule(db, item, req["token"])
    if op == "expire":
        notice = kv_get(db, key)
        if not notice or notice_status(item, notice) != "due":
            raise ValueError("Not due or activity changed")
        return core.preview(db, [dict(number=n, version=req["version"], op="close",
                                     state_reason="not_planned", comment_token=notice["token"])])
    if op == "gate":
        return merge_gate(db, item, req.get("message"), req.get("integration"))
    raise ValueError("Unknown workflow operation")


def manual_queue(db):
    result = {}
    for n, item in open_items(db, "pullRequest", include_protected=True):
        if not core.hard_hold(db, item) and (state := core.manual_review(db, item)):
            result[n] = dict(state, labelPresent=core.manual_label(item),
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
        if not core.check_release(db, item, coord.MANUAL):
            raise policy.Blocked("Unverified manual review removal")
        return kv_get(db, key)

    if core.manual_pause(db, item):
        raise ValueError("Handoff paused pending human assessment")
    if core.manual_label(item):
        return state
    preview = dict(number=n, version=core.discussion_version(item), sender=core.comment_bot.SLUG,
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
        if core.discussion_version(latest) != preview["version"]:
            raise ValueError("PR changed before labeling")
        core.api(path + "/labels", dict(labels=[coord.MANUAL]), bearer=token)
    item, state = refresh()
    if not core.manual_label(item) or core.manual_pause(db, item):
        raise ValueError("Manual review label missing or handoff paused")
    return state

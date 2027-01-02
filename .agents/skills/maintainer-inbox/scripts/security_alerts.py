"""Private, read-only GitHub alert inventory. IDs never enter the Issue namespace."""
from datetime import datetime
import os
import subprocess
import re
import time
from urllib.parse import urlsplit
from uuid import UUID

import inbox as core
import nightly
from maintenance_time import manual_trigger

ROOT = f"repos/{core.REPO}"
KINDS = ("dependabot", "code-scanning")
RANK = {"critical": 0, "high": 1, "medium": 2, "low": 3}
READ_ERRORS = (RuntimeError, OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError)


def normalize(kind, raw):
    if kind == "dependabot":
        dep = raw["dependency"]
        package = dep["package"]
        name, path = package["name"], dep["manifest_path"]
        patch = (raw["security_vulnerability"].get("first_patched_version") or {}).get("identifier")
        family = [package["ecosystem"], name, path, patch]
        severity = raw["security_advisory"]["severity"]
        scope = dep.get("scope")
        reach = (raw.get("reachability") or {}).get("verdict")
    else:
        instance, rule = raw["most_recent_instance"], raw["rule"]
        name, path = rule["id"], instance["location"]["path"]
        family = [raw["tool"]["name"], name, path, raw["number"]]
        severity = rule.get("security_severity_level") or "unknown"
        patch, scope = None, instance.get("ref")
        reach = None
    return dict(key=f"{kind}:{raw['number']}", group=core.digest([kind, family])[:24], kind=kind,
                name=name, path=path, patch=patch, scope=scope, severity=severity, state=raw["state"],
                updated=raw["updated_at"], url=raw["html_url"], reach=reach)


def reconcile(previous, rows):
    groups = {}
    for row in rows:
        if row["state"] == "open":
            groups.setdefault(row["group"], []).append(row)
    tasks = {}
    for group, members in groups.items():
        ids = sorted(m["key"] for m in members)
        revision = core.digest(sorted((m["key"], m["updated"], m["severity"], m["scope"], m["reach"]) for m in members))
        old = previous.get(group, {})
        # A newly published patch can move an alert between remediation groups.
        sources = []
        for prior in previous.values():
            if prior["step"] == "closed":
                continue
            for candidate in ([prior] if prior.get("thread") else prior.get("candidates", [])):
                if set(ids).intersection(candidate["alerts"]) and candidate not in sources:
                    sources.append(candidate)
        if not sources:
            sources = [old] if old.get("thread") else old.get("candidates", [])
        task = dict(old)
        if old.get("revision") != revision or old.get("step") == "closed":
            priority = min(max(RANK.get(m["severity"], 2), 2 if m["scope"] == "development"
                               or m["reach"] == "unreachable" else 0) for m in members)
            bindings = {(t["thread"], t.get("pr")) for t in sources}
            thread, pr = next(iter(bindings)) if len(bindings) == 1 else (None, None)
            task = dict(step="assess", priority=priority, thread=thread, pr=pr)
            if len(bindings) > 1:
                task.update(step="decision", candidates=sorted(sources, key=lambda t: t["thread"]))
        tasks[group] = dict(task, alerts=ids, revision=revision)
    for group, old in previous.items():
        if group not in tasks:
            tasks[group] = dict(old, step="closed")
    return tasks


def inventory(kind, prior, errors):
    route = f"{ROOT}/{kind}/alerts"
    opened = {}
    query = "state=open&per_page=100"
    seen = set()
    while query:
        if query in seen:
            raise ValueError("Repeated security cursor")
        seen.add(query)
        rows, links = core.api(f"{route}?{query}", with_links=True)
        for raw in rows:
            row = normalize(kind, raw)
            opened[row["key"]] = row
        if 'rel="next"' not in links:
            break
        match = re.search(r'<([^>]+)>; rel="next"', links)
        if not match or not (query := urlsplit(match[1]).query):
            raise ValueError("Missing security cursor")
    for key, old in prior.items():
        if old["kind"] == kind and key not in opened:
            # A missing page, permission change or branch filter is not a fix.
            if old["state"] == "open":
                try:
                    opened[key] = normalize(kind, core.api(f"{route}/{key.split(':')[1]}"))
                except READ_ERRORS as exc:
                    errors[key] = type(exc).__name__
    return opened


def analysis():
    head = core.api(f"{ROOT}/branches/dev")["commit"]["sha"]
    rows = core.api(f"{ROOT}/code-scanning/analyses?ref=refs/heads/dev&tool_name=CodeQL&per_page=100")
    latest = {}
    for row in rows:
        latest.setdefault(row["category"], row)
    return [dict(category=r["category"], at=r["created_at"], head=r["commit_sha"] == head,
                 error=bool(r.get("error")), warning=bool(r.get("warning")),
                 stale=time.time() - datetime.fromisoformat(r["created_at"]).timestamp() > 8 * 86400)
            for r in latest.values()]


def active_tasks(db, data=None):
    if data is None:
        data = core.kv_get(db, "securityLedger", {})
    return {k: v for k, v in data.get("tasks", {}).items() if v["step"] != "closed"}


def status(db):
    data = core.kv_get(db, "securityLedger", {})
    active = active_tasks(db, data)
    for task in active.values():
        if task.get("pr"):
            row = db.execute("SELECT state FROM items WHERE number=? AND kind='pullRequest'", (task["pr"],)).fetchone()
            task["prState"] = row[0] if row else "unknown"
    return dict(data, tasks=active, changes=[c for c in data.get("changes", []) if c["day"] == core.today()],
                alerts={k: v for k, v in data.get("alerts", {}).items() if v["state"] == "open"})


def collect(db):
    data = core.kv_get(db, "securityLedger", {})
    alerts = data.setdefault("alerts", {})
    previous = {k: v["state"] for k, v in alerts.items()}
    errors = {}
    for kind in (*KINDS, "analysis"):
        try:
            if kind == "analysis":
                data["analysis"] = analysis()
                if not data["analysis"]:
                    errors[kind] = "missing"
            else:
                alerts.update(inventory(kind, alerts, errors))
        except READ_ERRORS as exc:
            errors[kind] = type(exc).__name__
    day = core.today()
    changes = [c for c in data.get("changes", []) if c["day"] == day]
    for k, v in alerts.items():
        if previous.get(k) != v["state"]:
            task = data.get("tasks", {}).get(v["group"], {})
            changes.append(dict(day=day, key=k, state=v["state"], url=v["url"], group=v["group"],
                                thread=task.get("thread"), pr=task.get("pr")))
    data.update(checked=core.now_iso(), errors=errors, changes=changes,
                tasks=reconcile(data.get("tasks", {}), alerts.values()))
    return data


def sync(db, observed=None):
    data = collect(db) if observed is None else observed
    core.kv_put(db, "securityLedger", data)
    core.kv_put(db, "securityRetry", int(time.time()) + 3600 if data["errors"] else None)
    return status(db)


def run(db, req):
    if not manual_trigger():
        patrol = core.kv_get(db, "patrol") or {}
        if not patrol.get("id") or patrol["id"] != req.get("id") or os.getenv("EASYDICT_MAINTENANCE") != "1":
            raise ValueError("Active patrol required")
    if "group" not in req:
        return sync(db)
    ledger = core.kv_get(db, "securityLedger")
    task = ledger["tasks"][req["group"]]
    if task["step"] == "closed" or req["revision"] != task["revision"]:
        raise ValueError("Refresh security inventory")
    thread = str(UUID(req["thread"]))
    if task.get("thread") and task["thread"] != thread:
        raise ValueError("Resume the bound security thread")
    if task.get("candidates") and not manual_trigger():
        raise ValueError("Verify conflicting task bindings manually")
    task.pop("candidates", None)
    if req["step"] not in ("working", "decision", "review", "verify") or not req["evidence"].strip():
        raise ValueError("Record the impact assessment")
    priority = req.get("priority", task["priority"])
    if type(priority) is not int or not 0 <= priority <= 3:
        raise ValueError("Invalid priority")
    if req.get("pr"):
        task["pr"] = core._parse_positive_number(req["pr"])
        item = core.get_item(db, task["pr"])
        if not item or item["kind"] != "pullRequest":
            raise ValueError("Sync and verify the linked PR first")
    if not manual_trigger():
        nightly.baseline(db, thread, "security")
    task.update(thread=thread, step=req["step"], priority=priority,
                evidence=req["evidence"].strip()[:400], at=core.now_iso())
    core.kv_put(db, "securityLedger", ledger)
    return task

"""Read GitHub delivery evidence. Never replay external payloads or mutate GitHub."""
from datetime import datetime
import http.client
import json
import re
import subprocess
from uuid import UUID

import inbox as core
import webhook_listener
import webhook_relay

HOOK = f"repos/{core.REPO}/hooks/725898304/deliveries"
RETENTION = 3 * 86400


def failures(since):
    route = HOOK + "?per_page=100"
    successful, failed, seen = set(), {}, set()
    while route:
        if route in seen or len(seen) >= 200:
            raise ValueError("Incomplete GitHub delivery pagination")
        seen.add(route)
        rows, link = core.api(route, with_links=True)
        older = False
        for row in rows:
            if datetime.fromisoformat(row["delivered_at"]).timestamp() < since:
                older = True
                continue
            guid = str(UUID(row["guid"]))
            if 200 <= int(row.get("status_code") or 0) < 300:
                successful.add(guid)
            else:
                failed[guid] = int(row["id"])
        if older or 'rel="next"' not in link:
            break
        cursor = re.search(r'[?&]cursor=([a-zA-Z0-9_-]+)>; rel="next"', link)
        if not cursor:
            raise ValueError("Invalid GitHub delivery cursor")
        route = HOOK + "?per_page=100&cursor=" + cursor[1]
    return {k: v for k, v in failed.items() if k not in successful}


def audit(since, now):
    config = json.loads((core.ROOT / "relay.json").read_text())
    failed = failures(max(since - 300, now - RETENTION))
    missing = set(failed)
    ids = list(failed)
    for start in range(0, len(ids), 100):
        known = webhook_listener.request(config, "pull", {"lookup": ids[start:start + 100]})
        missing.difference_update(known["known"])
    targets = set()
    for guid in sorted(missing):
        delivery = core.api(f"{HOOK}/{failed[guid]}")
        if delivery["guid"] != guid:
            raise ValueError("Delivery changed")
        targets.update(webhook_relay.select(delivery["event"], delivery["request"]["payload"]))
    return dict(through=now, failed=len(ids), missing=sorted(missing), numbers=sorted(targets - {0}),
                full=0 in targets or now - since >= RETENTION)


def collect(db, now):
    pending = core.kv_get(db, "recovery") or {}
    since = min(pending.get("since", now), core.kv_get(db, "deliveryThrough", now - 86400))
    try:
        return since, audit(since, now), None
    except (RuntimeError, ValueError, KeyError, TypeError, OSError, http.client.HTTPException,
            subprocess.SubprocessError) as exc:
        return since, {}, type(exc).__name__


def prepare(db, current, incremental, observed=None):
    since, report, error = observed or collect(db, current["started"])
    if error:
        return defer_audit(db, current, since, error)
    pending = core.kv_get(db, "recovery") or {}
    try:
        current["full"] |= bool(pending.get("full") or report["full"])
        numbers = set(report["numbers"])
        if pending and not current["full"]:
            numbers.update(incremental(pending["since"]))
        current["numbers"] = sorted(set(current.get("numbers", [])) | numbers)
        current["recovery"] = dict(report, request=pending.get("at"))
    except (RuntimeError, ValueError, KeyError, TypeError, OSError, http.client.HTTPException,
            subprocess.SubprocessError) as exc:
        defer_audit(db, current, since, type(exc).__name__)


def defer_audit(db, current, since, error):
    # The ordinary scan uses independent APIs. Still reconcile it on this run.
    now = current["started"]
    current.update(full=True, auditError=error)
    core.kv_put(db, "recovery", dict(at=now, since=since, full=True, error=error, retry=now + 3600))


def finish(db, current, req):
    report = current.get("recovery")
    if not report or req.get("completed") is not True:
        return
    if current["full"] and not current.get("scanned"):
        return
    if current.get("numbers") and (req.get("handled") != current["numbers"]
                                   or not set(current["numbers"]).issubset(current.get("synced", []))):
        return
    core.kv_put(db, "deliveryThrough", report["through"])
    core.kv_put(db, "lastRecovery", report)
    if (core.kv_get(db, "recovery") or {}).get("at") == report["request"]:
        core.kv_put(db, "recovery", None)


def status(db, now):
    relay = core.kv_get(db, "relayHealth", {})
    pending = core.kv_get(db, "recovery")
    patrol = core.kv_get(db, "patrol") or {}
    alerts = []
    if now - relay.get("at", 0) > 300:
        alerts.append("relayOffline")
    if relay.get("version") != webhook_relay.VERSION:
        alerts.append("relayVersion")
    if now - core.kv_get(db, "gitThrough", 0) > 86400:
        alerts.append("githubStale")
    if now - core.kv_get(db, "lastFullStart", 0) > 129600:
        alerts.append("fullScanStale")
    if pending and pending.get("error"):
        alerts.append("deliveryAuditFailed")
    if patrol and now - patrol["started"] > 1800:
        last = patrol.get("lastActiveAt")
        if not last or now - datetime.fromisoformat(last).timestamp() > 1800:
            alerts.append("patrolStale")
    if relay.get("oldest") and now - relay["oldest"] > 1800 and (not patrol or "patrolStale" in alerts):
        alerts.append("backlogStalled")
    dispatch = dict(core.kv_get(db, "dispatchStatus") or {})
    dispatch.pop("wake", None)
    event = core.kv_get(db, "webhook") or {}
    if dispatch.get("state") == "unavailable":
        alerts.append("queueUnavailable")
    if dispatch.get("state") == "resumeFailed":
        alerts.append("resumeFailed")
    if dispatch.get("count", 0) > 1 or event.get("attempts", 0) > 1:
        alerts.append("repeatedWake")
    if dispatch.get("failures", 0) >= 2:
        alerts.append("dispatchFailed")
    if dispatch.get("state") in ("queued", "sending", "submitted", "resumeFailed", "claiming") and now - dispatch.get("since", dispatch["at"]) >= 300:
        alerts.append("wakeStalled")
    uncertain = []
    for key, raw in db.execute("SELECT key,value FROM kv WHERE key GLOB 'issueAssigned:*' OR key GLOB 'outreach:*'"):
        value = json.loads(raw)
        if isinstance(value, dict) and ("intent" in value or value.get("status") == "pending"):
            uncertain.append(key)
    uncertain.extend(str(n) for n, in db.execute("SELECT number FROM actions WHERE status='uncertain' "
                                                 "UNION SELECT number FROM items WHERE inflight_token IS NOT NULL"))
    if uncertain:
        alerts.append("verifyWrites")
    return dict(alerts=alerts, dispatch=dispatch, uncertain=uncertain, relay=relay, pending=pending,
                last=core.kv_get(db, "lastRecovery"), disconnect=core.kv_get(db, "lastDisconnect"))

"""Mac-side webhook consumer. Only the final local instruction carries wake parameters."""
import asyncio
import fcntl
import hashlib
import http.client
import json
import os
import sqlite3
import subprocess
import time
from pathlib import Path
from contextlib import contextmanager
from datetime import datetime
from urllib.parse import urlsplit
from uuid import UUID, uuid4
from zoneinfo import ZoneInfo

import branch_sync
import inbox
import nightly
import maintenance_time
from inbox import (ROOT, active_tasks, branch_check_due, current_task, get_item, post_link,
                   hard_hold, init_db, kv_get, kv_put, mail_blocked, pause_reason, ui_busy, verification_candidates)
from webhook_relay import EVENTS, SECURITY
from maintenance_time import mode, shanghai_day

WAKE_RESERVATION = 1800
CLAIM_GRACE = 180
QUEUE_TIMEOUT = 60
HANDOFF_TIMEOUT = QUEUE_TIMEOUT + 2 * 10 + 5  # daemon version/start, then queue
# Only the standalone listener runs from the deployed copy. CLI commands run from dev.
LISTENER_FILES = (
    "branch_sync.py", "nightly.py",
    "comment_bot.py", "coordination.py", "inbox.py", "issue_quality.py",
    "maintenance_time.py", "policy.py", "webhook_listener.py", "webhook_relay.py",
)


def listener_version(directory):
    files = {name: hashlib.sha256((directory / name).read_bytes()).hexdigest() for name in LISTENER_FILES}
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


PREFIX = "📥 Easydict · "
WAKE_PREFIXES = (PREFIX, "收到 Easydict 自动维护事件。")
ENTRY = "本地 dev · maintainer-inbox「Webhook 入口」"
TOPICS = {"plugin": "插件", "tts": "语音朗读", "input": "输入翻译", "settings": "设置",
          "query": "查询", "selection": "划词", "screenshot": "截图翻译", "wordbook": "生词本",
          "openai": "OpenAI", "custom-openai": "自定义 OpenAI", "ollama": "Ollama", "mdict": "MDICT",
          "language": "语言偏好", "replacement": "文本替换", "dict": "词典", "service": "翻译服务"}
EVENT_NAMES = {"issues": "Issue 更新", "pull_request": "PR 更新", "issue_comment": "评论变更",
               "pull_request_review": "评审变更", "pull_request_review_comment": "行内评论",
               "pull_request_review_thread": "审查线程", "check_suite": "CI 完成"}
ACTION_NAMES = {
    "issues": {"opened": "新 Issue", "closed": "Issue 关闭", "reopened": "Issue 重开"},
    "pull_request": {"opened": "新 PR", "closed": "PR 关闭", "merged": "PR 合并",
                     "reopened": "PR 重开", "synchronize": "新提交", "ready_for_review": "待评审"},
    "issue_comment": {"created": "新评论", "edited": "评论编辑", "deleted": "评论删除"},
    "pull_request_review": {"submitted": "提交评审"},
    "pull_request_review_thread": {"resolved": "线程解决", "unresolved": "线程重开"},
}


def event_summary(db, pending):
    parts = []
    if pending.get("security"):
        parts.append("安全告警（私下处理）")
    if pending.get("scan"):
        parts.append("dev 更新")
    posts = []
    for number in pending["numbers"]:
        item = get_item(db, number) or {}
        events = set(pending.get("events", {}).get(str(number), []))
        ci_only = events == {"check_suite"}
        if ci_only and item.get("kind") == "issue":
            continue
        posts.append((ci_only, number, item))
    for _, number, item in sorted(posts)[:3]:
        events = pending.get("events", {}).get(str(number), [])
        is_pr = any(e.startswith("pull_request") or e == "check_suite" for e in events)
        kind = {"pullRequest": "PR", "issue": "Issue"}.get(item.get("kind"))
        if not kind:
            kind = "PR" if is_pr else "Issue" if "issues" in events else ""
        # Emit only local vocabulary. Never concatenate author-controlled text into a wake.
        scope = (item.get("title") or "").partition("(")[2].partition("):")[0].lower()
        topic = TOPICS.get(scope)
        labels = sorted(pending.get("labels", {}).get(str(number), []), key=lambda s: s == "CI 完成")
        label = "、".join(labels[:2]) or "动态"
        label = "、".join(part.removeprefix(kind + " ") for part in label.split("、"))
        parts.append(f"{post_link(number, kind)} {label}" + (f" · {topic}" if topic else ""))
    if len(posts) > 3:
        parts.append(f"另有 {len(posts) - 3} 个帖子")
    if not parts:
        parts.append("核对 CI 关联")
    heading = f"{len(pending['ids'])} 条事件\n" if len(pending["ids"]) > 1 else ""
    return (heading + "\n".join(parts)).replace("\n", "  \n")


def request(config, action, payload=None):
    url = urlsplit(config["endpoint"])
    if url.scheme != "https" or not url.hostname or url.username or url.query or url.fragment:
        raise ValueError("Invalid HTTPS endpoint")
    conn = http.client.HTTPSConnection(url.hostname, url.port, timeout=35)
    try:
        conn.request("POST", url.path.rstrip("/") + "/" + action, json.dumps(payload),
                     {"Authorization": "Bearer " + config["token"], "Content-Type": "application/json"})
        response = conn.getresponse()
        if response.status != 200:
            raise RuntimeError("Relay HTTP " + str(response.status))
        return json.loads(response.read(1024 * 1024))
    finally:
        conn.close()


@contextmanager
def locked():
    with (ROOT / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        db = sqlite3.connect(ROOT / "inbox.sqlite3")
        try:
            with db:
                if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='kv'").fetchone():
                    init_db(db)
                yield db
        finally:
            db.close()


def batch(rows):
    if not isinstance(rows, list) or not 1 <= len(rows) <= 500:
        raise ValueError("Invalid relay batch")
    ids, numbers, labels = [], set(), {}
    for row in rows:
        ids.append(str(UUID(row["id"])))
        if row["event"] not in EVENTS | {"ping"}:
            raise ValueError("Invalid event")
        for n in row["numbers"]:
            if type(n) is not int or not 0 <= n < 2**31:
                raise ValueError("Invalid event number")
            if row["event"] != "ping":
                numbers.add(n)
                event = row["event"]
                if n and event in EVENT_NAMES:
                    name = ACTION_NAMES.get(event, {}).get(row.get("action"), EVENT_NAMES[event])
                    labels.setdefault(str(n), {})[name] = None
    pushes = [key for key, row in zip(ids, rows) if row["event"] == "push" and 0 in row["numbers"]]
    events = {n: sorted({row["event"] for row in rows if n in row["numbers"]}) for n in numbers}
    security = any(row["event"] in SECURITY for row in rows)
    return dict(ids=ids, numbers=sorted(numbers - {0}), scan=bool(pushes), pushes=pushes, security=security,
                events={str(n): kinds for n, kinds in events.items()},
                labels={n: list(names) for n, names in labels.items()})


def allowed(config, now):
    days = config.get("days", list(range(7)))
    start = config.get("start", 0)
    stop = config.get("stop", 24)
    return now.weekday() in days and start <= now.hour < stop


def _parse_iso_ts(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def overdue_active_task(db, now, threshold=3600):
    for n in active_tasks(db):
        task = current_task(db, n)
        timestamps = [ts for ts in (_parse_iso_ts(task.get("at")), _parse_iso_ts(task.get("lastActiveAt"))) if ts is not None]
        if not timestamps or now - max(timestamps) >= threshold:
            return True
    return False


def mail_pending_due(db, now):
    pending = kv_get(db, "mailPending")
    if not pending:
        return False
    if isinstance(pending, dict):
        return now >= pending.get("retryAfter", pending.get("nextCheck", 0))
    return True


def follow_due(db, now, fallback=1800):
    for key, raw in db.execute("SELECT key, value FROM kv WHERE key GLOB 'follow:*'"):
        try:
            number = int(key.split(":", 1)[1])
        except ValueError:
            continue
        item = get_item(db, number)
        if not item or item.get("state") != "OPEN" or hard_hold(db, item) or pause_reason(db, item):
            continue
        record = json.loads(raw)
        if record.get("stage") == "merge" and branch_sync.sync_progress(db, item) == "verify_sync":
            continue  # The next independent patrol checks the new base before merging.
        next_check = record.get("nextCheck")
        if next_check is not None:
            if next_check <= now:
                return True
            continue
        at = record.get("at")
        if not at:
            continue
        try:
            ts = datetime.fromisoformat(at.replace("Z", "+00:00")).timestamp()
        except ValueError:
            continue
        if ts + fallback <= now:
            return True
    return False


def gmail_due(db, now):
    for raw, in db.execute(
            "SELECT value FROM kv WHERE key GLOB 'mailReview:*' OR "
            "(key GLOB 'gmail:*' AND json_extract(value,'$.status') IN ('new','processed'))"):
        record = json.loads(raw)
        next_check = record.get("nextCheck")
        if next_check is None or next_check > now:
            continue
        number = record.get("number")
        if number is not None:
            try:
                item = get_item(db, int(number))
            except (TypeError, ValueError):
                continue
            if mail_blocked(db, item):
                continue
            if record.get("status") == "new" and item.get("state") != "OPEN":
                continue
        return True
    return False


def due(db, now):
    if (kv_get(db, "securityRetry") or float("inf")) <= now:
        return "安全告警复查"
    if kv_get(db, "prInvitationPending"):
        return "协作邀请待处理"
    local = datetime.fromtimestamp(now, ZoneInfo("Asia/Shanghai"))
    if mode(local) == "normal" and not ui_busy(db) and any(verification_candidates(db)):
        return "界面实测待办"
    for check, reason in ((overdue_active_task, "在途任务超时复查"), (mail_pending_due, "邮件重试"),
                          (branch_check_due, "分支状态复查"), (follow_due, "跟进到期"),
                          (gmail_due, "邮件补漏")):
        if check(db, now):
            return reason
    row = db.execute("""
        SELECT key FROM kv WHERE
           (key GLOB 'codex:*' AND json_extract(value,'$.waiting')=1
            AND coalesce(json_extract(value,'$.nextCheck'), json_extract(value,'$.deadline')) <= ?)
        OR (key GLOB 'notice:*' AND json_extract(value,'$.deadline') <= ?)
        OR (key GLOB 'branch:*' AND json_extract(value,'$.status')='pending'
            AND coalesce(json_extract(value,'$.nextCheck'), 0) <= ?)
        LIMIT 1""", (now, now, now)).fetchone()
    if row:
        return {"codex": "评审复查", "notice": "通知到期", "branch": "分支复查"}[row[0].split(":")[0]]


def enabled(config):
    if config.get("enabled", True) is not True:
        return False
    path = ROOT / "relay.json"
    return path.is_file() and json.loads(path.read_text()) == config


def authorized_event_thread(config):
    """Authorize event dispatch directly from local relay.json (2-conversation model)."""
    if config.get("enabled", True) is not True:
        return None
    raw_thread = config.get("thread")
    if not raw_thread:
        return None
    event = str(UUID(raw_thread))
    daily = config.get("dailyThread")
    if daily and str(UUID(daily)) == event:
        return None
    return event


PATROL_TTL = 7200


def patrol_active(db, now=None, ttl=PATROL_TTL):
    patrol = kv_get(db, "patrol")
    if not patrol:
        return False
    now = time.time() if now is None else now
    activity = patrol.get("started", 0)
    last_active = _parse_iso_ts(patrol.get("lastActiveAt"))
    if last_active is not None:
        activity = max(activity, last_active)
    return now - activity < ttl


def daily_full_due(db, now):
    """Trigger at most one daily full scan per Shanghai day from 03:00, including late recovery."""
    local = datetime.fromtimestamp(now, ZoneInfo("Asia/Shanghai"))
    if local.hour < 3:
        return False
    if nightly.covered(db, now):
        return False
    if patrol_active(db, now):
        return False
    return now >= kv_get(db, "dailyFullRetry", 0)


def handle_branches(db, config, event):
    try:
        return branch_sync.handle(db, event)
    except (OSError, ValueError, KeyError, TypeError, RuntimeError,
            http.client.HTTPException, subprocess.SubprocessError) as exc:
        print("branch sync needs reconciliation", type(exc).__name__, flush=True)
        return False


async def queue_snapshot(cli, thread):
    """Query the same local Codex queue as the CLI without resuming the conversation."""
    async with asyncio.timeout(5):
        proc = await asyncio.create_subprocess_exec(cli, "app-server", stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, limit=2**20)

        async def call(method, params):
            request = dict(id=method, method=method, params=params)
            proc.stdin.write(json.dumps(request).encode() + b"\n")
            await proc.stdin.drain()
            while line := await proc.stdout.readline():
                reply = json.loads(line)
                if reply.get("id") == method:
                    return reply["result"]
            raise ValueError("Codex queue unavailable")

        try:
            await call("initialize", dict(clientInfo=dict(name="inbox", version="1"),
                                          capabilities=dict(experimentalApi=True)))
            cursor, count = None, 0
            while True:
                page = await call("thread/queue/list", dict(threadId=thread, cursor=cursor, limit=20))
                count += sum(any(part.get("text", "").startswith(WAKE_PREFIXES)
                                 for part in item["input"]) for item in page["data"])
                cursor = page.get("nextCursor")
                if not cursor or count > 1:
                    if count:
                        return count, 0
                    # A separate app-server can report a live Desktop turn as interrupted.
                    # Use the persisted start time, never its inferred runtime status.
                    turns = await call("thread/turns/list", dict(threadId=thread, limit=1, itemsView="notLoaded"))
                    return 0, (turns["data"][0].get("startedAt") or 0) if turns["data"] else 0
        finally:
            proc.stdin.close()
            if proc.returncode is None:
                try:
                    proc.kill()
                except ProcessLookupError:
                    pass
            await asyncio.wait_for(proc.communicate(), timeout=1)


def ensure_daemon(cli):
    for command in ("version", "start"):
        result = subprocess.run([cli, "app-server", "daemon", command],
                                capture_output=True, timeout=10,
                                env={k: v for k, v in os.environ.items() if not k.startswith("EASYDICT_MAINTENANCE")})
        if result.returncode == 0:
            return json.loads(result.stdout)["socketPath"]
    raise OSError("Codex daemon unavailable")


async def resume_queued(socket, thread):
    """Resume only a maintenance wake at the front of the bound queue, without appending."""
    import websockets

    async with asyncio.timeout(10), websockets.unix_connect(socket, close_timeout=1) as ws:
        async def call(method, **params):
            await ws.send(json.dumps(dict(id=method, method=method, params=params)))
            while True:
                reply = json.loads(await ws.recv())
                if reply.get("id") == method:
                    return reply["result"]

        await call("initialize", clientInfo=dict(name="inbox", version="1"),
                   capabilities=dict(experimentalApi=True))
        page = await call("thread/queue/list", threadId=thread, limit=1)
        if not page["data"]:
            return "dequeued"
        if not any(part.get("text", "").startswith(WAKE_PREFIXES) for part in page["data"][0]["input"]):
            return "waiting"
        await call("thread/resume", threadId=thread, excludeTurns=True)
        return "resumed"


def check_delivery(config):
    # Check the existing submission independently of the 30-minute redelivery deadline.
    with locked() as db:
        now = time.time()
        status = kv_get(db, "dispatchStatus") or {}
        if (status.get("state") not in ("submitted", "queued", "resumeFailed", "sending")
                or now < status.get("resumeAfter", status.get("at", now) + 90)
                or patrol_active(db, now) or not enabled(config)
                or not allowed(config, datetime.now(ZoneInfo("Asia/Shanghai")))):
            return
        thread = authorized_event_thread(config)
        if not thread:
            return
    try:
        result = asyncio.run(resume_queued(ensure_daemon(config["cli"]), thread))
    except Exception as exc:
        # RPC errors can include user content. Keep only the exception type.
        print("queue resume failed", type(exc).__name__, flush=True)
        result = "failed"
    with locked() as db:
        if kv_get(db, "dispatchStatus") != status or not enabled(config):
            return
        state = {"failed": "resumeFailed", "dequeued": "claiming"}.get(result, "queued")
        # A broken resume RPC must never postpone the independent CLI queue check.
        updated = dict(status, state=state, resume=result, resumeAfter=now + 90)
        if state == "claiming":
            updated["probeAfter"] = now + CLAIM_GRACE
            event = kv_get(db, "webhook")
            if event and not event.get("completed") and event.get("wake") == status.get("wake") and event.get("wake"):
                kv_put(db, "webhook", dict(event, after=min(event["after"], updated["probeAfter"])))
        kv_put(db, "dispatchStatus", updated)


def defer_claim(db, previous, last_start, now):
    if not last_start or now >= last_start + CLAIM_GRACE or previous.get("state") == "started":
        return False
    kv_put(db, "dispatchStatus", dict(state="claiming", at=now, probeAfter=last_start + CLAIM_GRACE,
                                     since=previous.get("since", previous.get("at", now))))
    return True


def reserve_wake(event, now):
    return dict(event, wake=event.get("wake") or uuid4().hex[:16],
                attempts=event.get("attempts", 0) + 1, after=now + WAKE_RESERVATION)


def ui_resume(db, now):
    if (not nightly.covered(db, now) or mode(datetime.fromtimestamp(now, maintenance_time.SHANGHAI)) != "normal"
            or now < kv_get(db, "uiProbeAfter", 0) or ui_busy(db)):
        return None
    kv_put(db, "uiProbeAfter", now + 300)
    tried = kv_get(db, "uiResume:" + shanghai_day(now), [])
    number = next((n for n in verification_candidates(db) if n not in tried), None)
    if not number or not maintenance_time.desktop_idle():
        return None
    kind = "issues" if get_item(db, number)["kind"] == "issue" else "pull_request"
    event = batch([dict(id=str(uuid4()), event=kind, numbers=[number])])
    return dict(event, local=True, uiOnly=True, claimed=[number], batched=True, after=now, received=now)


def dispatch(config):
    with locked() as db:
        if not enabled(config):
            print("Event dispatch skipped: disabled or relay.json changed", flush=True)
            return False
        if not allowed(config, datetime.now(ZoneInfo("Asia/Shanghai"))):
            print("Event dispatch skipped: outside allowed schedule window", flush=True)
            return None
        thread = authorized_event_thread(config)
        if not thread:
            print("Event dispatch suspended: invalid thread binding in relay.json", flush=True)
            return False
        args = ""
        now = time.time()
        nightly.snapshot_usage(db, now)
        daily_full = daily_full_due(db, now)
        if patrol_active(db, now):
            return None
        pending = kv_get(db, "webhook")
        if pending and pending.get("completed"):
            return None
        if daily_full and pending and pending.get("local") and now >= pending["after"]:
            # Fold a retry into the full scan. The queue still owns every delivery.
            kv_put(db, "webhook", None)
            pending = None
        if not pending and not daily_full and (ready := nightly.priority_rows(db)):
            pending = batch(ready)
            pending.update(local=True, claimed=pending["numbers"][:], batched=True, after=now, received=now)
            kv_put(db, "webhook", pending)
        if not pending and not daily_full:
            pending = ui_resume(db, now)
            if pending:
                kv_put(db, "webhook", pending)
        if pending and pending.get("uiOnly") and (
                mode() != "normal" or nightly.priority_rows(db)
                or (now >= pending["after"] and (ui_busy(db) or not maintenance_time.desktop_idle()
                                                or pending["numbers"][0] not in verification_candidates(db)))):
            kv_put(db, "webhook", None)
            return None
        if pending and pending.get("batched") and now >= pending["after"]:
            if not pending.get("uiOnly") and not pending.get("security") and handle_branches(db, config, pending):
                kv_put(db, "webhook", dict(pending, completed=True))
                print("branch events handled locally", pending["numbers"], flush=True)
                return None
            if not enabled(config):
                return False
        elif pending:
            return None
        elif daily_full:
            summary, args = "凌晨汇总 · %d 条待处理" % len(kv_get(db, "nightQueue", {})), " full=true"
            if reason := due(db, now):
                summary += " · " + reason
        else:
            return None
        now = time.time()
        previous = kv_get(db, "dispatchStatus") or {}
        if now < previous.get("probeAfter", 0):
            return None
        try:
            count, last_start = asyncio.run(queue_snapshot(config["cli"], thread))
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            kv_put(db, "dispatchStatus", dict(state="unavailable", at=now, probeAfter=now + 60))
            return False
        if count:
            failed = previous.get("state") == "resumeFailed"
            since = previous.get("since", previous.get("at", now)) if failed or previous.get("state") in ("queued", "submitted") else now
            kv_put(db, "dispatchStatus", dict(state="resumeFailed" if failed else "queued",
                                              count=count, since=since, at=now, probeAfter=now + 60,
                                              wake=previous.get("wake"),
                                              resumeAfter=previous.get("resumeAfter", now + 60)))
            return None
        if defer_claim(db, previous, last_start, now):
            return None
        if pending:
            pending = reserve_wake(pending, now)
            kv_put(db, "webhook", pending)
            if pending.get("uiOnly"):
                number = pending["numbers"][0]
                kind = "PR" if "pull_request" in pending["events"][str(number)] else "Issue"
                summary = "继续界面验证 · " + post_link(number, kind)
            else:
                summary = event_summary(db, pending)
            args = " wake=" + pending["wake"]
        elif daily_full:
            kv_put(db, "dailyFullRetry", now + WAKE_RESERVATION)
        kv_put(db, "dispatchStatus", dict(state="sending", at=now,
                                         wake=pending.get("wake") if pending else None,
                                         failures=previous.get("failures", 0)))
        nightly.baseline(db, thread)
        message = PREFIX + summary + "  \n" + ENTRY + args
    env = {**os.environ, "EASYDICT_MAINTENANCE": "1", "EASYDICT_MAINTENANCE_TRIGGER": "webhook"}
    try:
        try:
            ensure_daemon(config["cli"])
        except (OSError, ValueError, KeyError, subprocess.TimeoutExpired):
            print("daemon unavailable, preserving local queue", flush=True)
        result = subprocess.run([config["cli"], "queue", "--thread", thread, "--message", message, "--resume"],
                                env=env, timeout=QUEUE_TIMEOUT, capture_output=True)
        success = result.returncode == 0
        resume_failed = b"could not resume" in result.stderr.lower()
    except (OSError, subprocess.TimeoutExpired):
        success = False
    with locked() as db:
        status = kv_get(db, "dispatchStatus") or {}
        if status.get("at") == now:
            status.update(state="submitted" if success else "failed",
                          failures=0 if success else status["failures"] + 1)
            if success:
                nightly.count(db, "uiWakes" if pending and pending.get("uiOnly") else "realWakes" if pending else "nightWakes")
            if success and resume_failed:
                status.update(state="resumeFailed", resumeAfter=time.time() + 60)
            kv_put(db, "dispatchStatus", status)
    print("queue failed" if not success else "queued, resume failed" if resume_failed else "queue submitted", flush=True)
    return success


def acknowledge(config, ids):
    if request(config, "ack", ids) != {"acked": ids}:
        raise ValueError("Unconfirmed batch")


def note_arrivals(db, rows):
    if not patrol_active(db) or not rows:
        return
    event = batch(rows)
    current = kv_get(db, "patrol")
    claimed = set(current.get("deliveries", []))
    arrivals = dict(current.get("arrivals", {}))
    arrivals.update({key: row["numbers"] for key, row in zip(event["ids"], rows)
                if key not in claimed and row["event"] not in SECURITY | {"ping", "check_suite", "push"}})
    if arrivals != current.get("arrivals", {}):
        kv_put(db, "patrol", dict(current, arrivals=arrivals))


def record_connection(db, now, boot, response):
    prior = kv_get(db, "relayHealth", {})
    previous = prior.get("at", now)
    current = kv_get(db, "patrol") or {}
    event = kv_get(db, "webhook") or {}
    # The listener and all patrol processes are local. Sleep alone cannot prove exit.
    interrupted = bool(boot and current and 0 < current.get("started", 0) < boot)
    reboot = bool(boot and previous < boot)
    if interrupted:
        kv_put(db, "interruptedPatrol", current)
        kv_put(db, "patrol", None)
    if interrupted or (reboot and not current):
        kv_put(db, "dailyFullRetry", 0)
        if event and not event.get("completed") and event.get("received", now) < boot:
            kv_put(db, "webhook", dict(event, after=now))
    gap = now - previous
    if gap >= 1800 or interrupted:
        old = kv_get(db, "recovery") or {}
        kv_put(db, "recovery", dict(at=now, since=min(previous, old.get("since", previous),
            current["started"] if interrupted else previous),
            full=bool(interrupted or gap >= 21600 or old.get("full"))))
    if gap >= 300:
        kv_put(db, "lastDisconnect", dict(seconds=gap, restored=now, backlog=response.get("backlog")))
    kv_put(db, "relayHealth", dict(at=now, boot=boot, version=response.get("version"),
                                   oldest=response.get("oldest"), backlog=response.get("backlog")))


def tick(config, boot):
    if not enabled(config):
        time.sleep(30)
        return
    with locked() as db:
        pending = kv_get(db, "webhook")
    if pending and pending.get("completed"):
        if not pending.get("local"):
            acknowledge(config, pending["ids"])
        with locked() as db:
            if kv_get(db, "webhook") == pending:
                if pending.get("local"):
                    nightly.finish(db, pending["ids"], pending["claimed"] + [0], pending.get("securityErrors"))
                if pending.get("wake"):
                    kv_put(db, "webhookVerified", dict(ids=pending["ids"], at=int(time.time())))
                kv_put(db, "webhook", None)
        print("ack", len(pending["ids"]), flush=True)
        return
    with locked() as db:
        receipt = kv_get(db, "relayAck")
    if receipt:
        acknowledge(config, receipt)
        with locked() as db:
            kv_put(db, "relayAck", None)
    response = request(config, "pull", {"schedule": 2})
    if isinstance(response, dict):
        rows = response["ready"]
        waiting = response["waiting"]
        if not isinstance(waiting, dict) or not all(k.isdecimal() and type(v) is int
                                                   for k, v in waiting.items()):
            raise ValueError("Invalid schedule")
        with locked() as db:
            record_connection(db, int(time.time()), boot, response)
            if enabled(config) and kv_get(db, "settling", {}) != waiting:
                kv_put(db, "settling", waiting)
        if not pending and not rows and waiting:
            time.sleep(5)
    else:
        rows = response  # older relay during rollback
    if pending and not pending.get("local"):
        # Legacy receipts still belong to the relay until their original wake completes.
        rows = [row for row in rows if row["id"] not in pending["ids"]]
        if not rows:
            time.sleep(5)
            return
    now = time.time()
    with locked() as db:
        if not enabled(config):
            return
        if rows:
            batch(rows)
            nightly.receive(db, rows, now)
    route_pending(config)


def routing_versions(db, numbers):
    return {n: db.execute("SELECT synced_at,version,json_extract(item_json,'$.commits') "
                          "FROM items WHERE number=?", (n,)).fetchone() for n in numbers}


def route_pending(config):
    if not enabled(config):
        return
    now = time.time()
    with locked() as db:
        rows = [r for r in kv_get(db, "routePending", {}).values() if r.get("retry", 0) <= now]
        if not rows:
            return
        security_rows = [r for r in rows if r["event"] in SECURITY]
        rows = (security_rows or rows)[:100]
        event = batch(rows)
        before = routing_versions(db, event["numbers"])
    items, failed = nightly.route_items(event["numbers"])
    try:
        security = nightly.urgent({r["event"] for r in rows})
    except (inbox.ApiError, OSError, subprocess.TimeoutExpired):
        security = True  # Unknown severity needs private reconciliation.
    with locked() as db:
        if enabled(config):
            # A concurrent sync may have newer labels or CI than our unlocked request.
            for n, version in routing_versions(db, items).items():
                if version != before[n]:
                    del items[n]
                    failed.add(n)
            fast = nightly.enqueue(db, rows, items, security, time.time(), failed)
            note_arrivals(db, [row for row in rows if fast.intersection(row["numbers"])])


def main():
    import re
    stamp = subprocess.run(["/usr/sbin/sysctl", "-n", "kern.boottime"], capture_output=True, text=True)
    found = re.search(r"sec\s*=\s*(\d+)", stamp.stdout)
    boot = int(found[1]) if found else None
    os.environ.update(EASYDICT_MAINTENANCE="1", EASYDICT_MAINTENANCE_TRIGGER="webhook")
    os.umask(0o077)
    with (ROOT / "listener.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        version = listener_version(Path(__file__).resolve().parent)
        confirmed = False
        while True:
            try:
                config = json.loads((ROOT / "relay.json").read_text())
                try:
                    route_pending(config)
                    tick(config, boot)
                finally:
                    check_delivery(config)
                    queued = dispatch(config)
                if not confirmed and queued is not False and enabled(config):
                    lock.seek(0)
                    lock.truncate()
                    json.dump(dict(pid=os.getpid(), version=version, at=int(time.time())), lock)
                    lock.flush()
                    confirmed = True
            except (OSError, ValueError, AttributeError, TypeError, KeyError, RuntimeError,
                    http.client.HTTPException, sqlite3.Error, subprocess.TimeoutExpired) as exc:
                print(f"retry {type(exc).__name__}: {exc}", flush=True)
                time.sleep(60)


if __name__ == "__main__":
    main()

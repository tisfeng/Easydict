"""Per-invocation maintenance authority. Never infer grants from GitHub or stored jobs."""
from contextlib import contextmanager
from contextvars import ContextVar
from datetime import datetime, timezone
from functools import lru_cache
import json
import os
from pathlib import Path
import subprocess
import uuid

from maintenance_time import trigger

_record = ContextVar("maintenance_record", default=None)
# Only named, user-directed operations. No wildcard, auto-merge or patrol grants.
OPERATIONS = {"threads", "comment", "quality-tag", "labels", "label", "unlabel", "close", "title", "intake",
              "development", "review", "update-branch", "repair", "conflict", "credits", "evidence", "decide", "group", "invite", "reviewers", "remind", "backup"}


def scope():
    """Deprecated per-operation scope; kept as an empty compatibility shim."""
    return set()


def set_scope(value):
    """Deprecated CLI --scope option; accepted as a no-op for caller compatibility."""
    return None


def directed(number, operation):
    return trigger() == "manual"


@lru_cache(maxsize=1)
def revision():
    root = Path(__file__).resolve().parent.parent
    result = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD:./"],
                            capture_output=True, text=True)
    if result.returncode == 0:
        return result.stdout.strip()
    return os.getenv("EASYDICT_MAINTENANCE_TREE", "unknown")


def note(**fields):
    record = _record.get()
    if record is not None:
        record.update(fields)


def decide(number, operation, hard, review, pause=None):
    manual = trigger() == "manual"
    reason = None
    if trigger() == "daily":
        reason = "report only"
    elif hard:
        reason = "no bot/manualHold"
    elif not manual:
        if review:
            reason = "manual review"
        elif pause:
            reason = pause
    decision = dict(number=number, operation=operation, directed=manual,
                    review=(review or {}).get("reason"), since=(review or {}).get("since"),
                    allowed=not reason, reason=reason)
    record = _record.get()
    if record is not None:
        if decision not in record["checks"]:
            record["checks"].append(decision)
    return reason


@contextmanager
def audit(db, operation, **fields):
    """Called under the existing maintenance lock, outside the operation transaction."""
    source = trigger()
    thread = os.getenv("CODEX_THREAD_ID")
    invocation = uuid.uuid4().hex
    entry = dict(id=invocation, at=datetime.now(timezone.utc).isoformat(), trigger=source,
                 task=os.getenv("EASYDICT_MAINTENANCE_TASK") or invocation,
                 parent=os.getenv("EASYDICT_MAINTENANCE_PARENT"), thread=thread,
                 origin=os.getenv("EASYDICT_MAINTENANCE_ORIGIN") or thread,
                 operation=operation, scope=sorted(scope()), tree=revision(), checks=[], **fields)
    token = _record.set(entry)
    try:
        with db:
            yield entry
        entry.setdefault("result", "completed")
    except Exception as exc:
        entry.update(result="failed", error=type(exc).__name__)
        if entry["checks"] and entry["checks"][-1]["reason"]:
            entry.update(result="blocked", reason=entry["checks"][-1]["reason"])
        raise
    finally:
        _record.reset(token)
        with db:
            db.execute("CREATE TABLE IF NOT EXISTS maintenance_log(id TEXT PRIMARY KEY, entry_json TEXT NOT NULL)")
            db.execute("INSERT INTO maintenance_log VALUES(?,?)", (invocation, json.dumps(entry)))


def history(db, number):
    if not db.execute("SELECT 1 FROM sqlite_master WHERE name='maintenance_log'").fetchone():
        return []
    return [json.loads(raw) for raw, in db.execute("""
        SELECT entry_json FROM maintenance_log WHERE ? IS NULL OR json_extract(entry_json,'$.number')=?
        OR EXISTS(SELECT 1 FROM json_each(entry_json,'$.checks') WHERE json_extract(value,'$.number')=?)
        OR EXISTS(SELECT 1 FROM json_each(entry_json,'$.numbers') WHERE value=?)
        ORDER BY rowid DESC LIMIT 50""", (number,) * 4)]

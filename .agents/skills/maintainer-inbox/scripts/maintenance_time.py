"""Time policy shared by the listener, patrol and maintenance UI entry."""
import os
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo


def mode(now=None):
    now = now or datetime.now(ZoneInfo("Asia/Shanghai"))
    end_hour = 19 if now.weekday() < 5 else 9
    return "normal" if 3 <= now.hour < end_hour else "quiet"


def trigger():
    source = os.getenv("EASYDICT_MAINTENANCE_TRIGGER")
    return source if source in ("manual", "scheduled", "webhook", "daily", "auto") else "unknown"


def manual_trigger():
    return trigger() == "manual"


def task_mode(now=None):
    # A user may take over a previously automated thread for a single manual task.
    if manual_trigger():
        return "normal"
    return mode(now)


def patrol_slot(now):
    """Codex may start a scheduled turn a few minutes before the hour."""
    local = datetime.fromtimestamp(now, ZoneInfo("Asia/Shanghai")) + timedelta(minutes=10)
    if local.hour < 3:
        local -= timedelta(days=1)
        hour = 15
    else:
        hour = 15 if local.hour >= 15 else 3
    return int(local.replace(hour=hour, minute=0, second=0, microsecond=0).timestamp())

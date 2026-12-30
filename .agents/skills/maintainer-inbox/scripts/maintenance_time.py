"""Time policy shared by the listener, patrol and maintenance UI entry."""
import os
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

SHANGHAI = ZoneInfo("Asia/Shanghai")


def shanghai_day(now=None):
    """Return YYYY-MM-DD in Asia/Shanghai for a timestamp, datetime, or current time."""
    if now is None:
        local = datetime.now(SHANGHAI)
    elif isinstance(now, (int, float)):
        local = datetime.fromtimestamp(now, SHANGHAI)
    else:
        local = now.astimezone(SHANGHAI) if now.tzinfo else now.replace(tzinfo=SHANGHAI)
    return local.date().isoformat()


def window(day):
    start = day.replace(hour=3, minute=0, second=0, microsecond=0)
    return start, start.replace(hour=19 if day.weekday() < 5 else 9)


def mode(now=None):
    now = now or datetime.now(SHANGHAI)
    start, end = window(now)
    return "normal" if start <= now < end else "quiet"


def first_full_window(since):
    queued = datetime.fromisoformat(since).astimezone(SHANGHAI)
    start, end = window(queued)
    return window(queued + timedelta(days=1)) if queued > start else (start, end)


def trigger():
    source = (os.getenv("EASYDICT_MAINTENANCE_TRIGGER") or "").strip()
    if not source:
        return "auto" if os.getenv("EASYDICT_MAINTENANCE") == "1" else "manual"
    return source if source in ("manual", "scheduled", "webhook", "daily", "auto") else "unknown"


def manual_trigger():
    return trigger() == "manual"


def task_mode(now=None):
    # Manual runs always operate in normal mode; automated runs respect quiet hours.
    if manual_trigger():
        return "normal"
    return mode(now)

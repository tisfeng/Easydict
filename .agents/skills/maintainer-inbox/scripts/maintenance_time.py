"""Time policy shared by the listener, patrol and maintenance UI entry."""
import os
import tempfile
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

SHANGHAI = ZoneInfo("Asia/Shanghai")
QUIET_FILE = Path.home() / "Library/Application Support/Easydict-Maintainer/ui-quiet"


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


def scheduled_mode(now=None):
    now = now or datetime.now(SHANGHAI)
    start, end = window(now)
    return "normal" if start <= now < end else "quiet"


def quiet_status(now=None):
    now = now or datetime.now(SHANGHAI)
    try:
        value = QUIET_FILE.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        value = None
    except (OSError, UnicodeError):
        value = "invalid"
    override = "off"
    if value == "on":
        override = "on"
    elif value is not None:
        try:
            if datetime.strptime(value, "%Y-%m-%d").date() >= now.date():
                override = "today"
        except ValueError:
            override = "invalid"
    schedule = scheduled_mode(now)
    return dict(override=override, schedule=schedule, mode=schedule if override == "off" else "quiet",
                through=value if override == "today" else None)


def mode(now=None):
    return quiet_status(now)["mode"]


def quiet_command(action):
    if action == "status":
        return quiet_status()
    if not manual_trigger() or action not in ("on", "today", "off"):
        raise ValueError("Only manual commands can change UI quiet mode")
    if action == "off":
        QUIET_FILE.unlink(missing_ok=True)
    else:
        QUIET_FILE.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=QUIET_FILE.parent, mode="w", delete=False) as tmp:
            tmp.write("on" if action == "on" else shanghai_day())
        os.replace(tmp.name, QUIET_FILE)
    return quiet_status()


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

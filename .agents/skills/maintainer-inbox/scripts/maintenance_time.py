"""Time policy shared by the listener, patrol and maintenance UI entry."""
import os
import plistlib
import tempfile
import subprocess
import re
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
    return start, start.replace(hour=9)


def scheduled_mode(now=None):
    now = now or datetime.now(SHANGHAI)
    start, end = window(now)
    return "normal" if start <= now < end else "quiet"


def quiet_status(now=None):
    now = now or datetime.now(SHANGHAI)
    if now.tzinfo:
        now = now.astimezone(SHANGHAI)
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
            last = datetime.strptime(value, "%Y-%m-%d").date()
            if last >= now.date():
                override = "today" if last == now.date() else "until"
        except ValueError:
            override = "invalid"
    schedule = scheduled_mode(now)
    return dict(override=override, schedule=schedule,
                mode="quiet" if override in ("on", "today", "until", "invalid") else schedule,
                through=value if override in ("today", "until") else None)


def mode(now=None):
    return quiet_status(now)["mode"]


def quiet_command(action, through=None):
    if (action == "until") != (through is not None):
        raise ValueError("Use quiet until YYYY-MM-DD for an inclusive end date")
    if action == "status":
        return quiet_status()
    if not manual_trigger() or action not in ("on", "today", "until", "off"):
        raise ValueError("Only manual commands can change UI quiet mode")
    if action == "off":
        QUIET_FILE.unlink(missing_ok=True)
    else:
        value = "on" if action == "on" else shanghai_day()
        if action == "until":
            last = datetime.strptime(through, "%Y-%m-%d").date().isoformat()
            if last < value:
                raise ValueError("End date must be today or later in Shanghai")
            value = last
        QUIET_FILE.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=QUIET_FILE.parent, mode="w", delete=False) as tmp:
            tmp.write(value)
        os.replace(tmp.name, QUIET_FILE)
    return quiet_status()


def desktop_idle():
    try:
        root = plistlib.loads(subprocess.check_output(["/usr/sbin/ioreg", "-n", "Root", "-d", "1", "-a"], timeout=5))
        if root.get("IOConsoleLocked") is not False or not any(
                session.get("kCGSSessionOnConsoleKey") and session.get("kCGSSessionUserIDKey") == os.getuid()
                for session in root.get("IOConsoleUsers", [])):
            return False
        data = subprocess.check_output(["/usr/sbin/ioreg", "-c", "IOHIDSystem", "-r", "-d", "1"], timeout=5)
    except (OSError, subprocess.SubprocessError, plistlib.InvalidFileException, AttributeError):
        return False
    match = re.search(rb'"HIDIdleTime"\s*=\s*(\d+)', data)
    return bool(match and int(match[1]) >= 300 * 10**9)


def first_full_window(since):
    queued = datetime.fromisoformat(since).astimezone(SHANGHAI)
    start, end = window(queued)
    if queued > start:
        start, end = window(queued + timedelta(days=1))
    status = quiet_status(start)
    if status["override"] in ("today", "until") and status["through"]:
        try:
            set_day = shanghai_day(QUIET_FILE.stat().st_mtime)
        except OSError:
            set_day = None
        if set_day and start.date().isoformat() >= set_day:
            resume = datetime.strptime(status["through"], "%Y-%m-%d").replace(tzinfo=SHANGHAI) + timedelta(days=1)
            if resume > start:
                start, end = window(resume)
    return start, end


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

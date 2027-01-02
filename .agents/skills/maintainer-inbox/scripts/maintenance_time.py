"""Time policy shared by the listener, patrol and maintenance UI entry."""
import json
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


def quiet_intervals():
    """Shanghai intervals [start, end). Only legacy files need the modification time."""
    try:
        with QUIET_FILE.open(encoding="utf-8") as stream:
            raw = stream.read().strip()
            if not raw.startswith("["):
                start = datetime.fromtimestamp(os.fstat(stream.fileno()).st_mtime, SHANGHAI)
                end = None if raw == "on" else midnight_after(raw)
                return [] if end and end <= start else [(start, end)]
    except FileNotFoundError:
        return []
    result = []
    for begin, finish in json.loads(raw):
        start = datetime.fromisoformat(begin)
        end = datetime.fromisoformat(finish) if finish is not None else None
        if not start.tzinfo or (end is not None and (not end.tzinfo or end <= start)):
            raise ValueError("Invalid quiet interval")
        result.append((start, end))
    return result


def midnight_after(day):
    return datetime.strptime(day, "%Y-%m-%d").replace(tzinfo=SHANGHAI) + timedelta(days=1)


def quiet_status(now=None):
    now = now or datetime.now(SHANGHAI)
    now = now.astimezone(SHANGHAI) if now.tzinfo else now.replace(tzinfo=SHANGHAI)
    override, through = "off", None
    try:
        for start, end in reversed(quiet_intervals()):
            if start <= now and (end is None or now < end):
                if end is None:
                    override = "on"
                else:
                    through = shanghai_day(end - timedelta(microseconds=1))
                    override = "today" if through == shanghai_day(now) else "until"
                break
    except (OSError, ValueError, TypeError, OverflowError):
        override = "invalid"
    schedule = scheduled_mode(now)
    return dict(override=override, schedule=schedule,
                mode=schedule if override == "off" else "quiet", through=through)


def mode(now=None):
    return quiet_status(now)["mode"]


def quiet_command(action, through=None):
    if (action == "until") != (through is not None):
        raise ValueError("Use quiet until YYYY-MM-DD for an inclusive end date")
    if action == "status":
        return quiet_status()
    if not manual_trigger() or action not in ("on", "today", "until", "off"):
        raise ValueError("Only manual commands can change UI quiet mode")
    now = datetime.now(SHANGHAI)
    end = midnight_after(through if action == "until" else shanghai_day(now)) if action in ("today", "until") else None
    if end and end <= now:
        raise ValueError("End date must be today or later in Shanghai")
    try:
        periods = quiet_intervals()
    except (ValueError, TypeError, OverflowError):
        periods = []  # A manual command can replace a malformed override.
    start = now
    if periods and (periods[-1][1] is None or periods[-1][1] >= now):
        start, _ = periods.pop()
    if action != "off":
        periods.append((start, end))
    elif start < now:
        periods.append((start, now))
    if not periods:
        QUIET_FILE.unlink(missing_ok=True)
    else:
        QUIET_FILE.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=QUIET_FILE.parent, mode="w", delete=False) as tmp:
            json.dump([(a.isoformat(), b.isoformat() if b else None) for a, b in periods], tmp)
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
    for begin, resume in quiet_intervals():
        if begin >= end:
            break
        if resume is None:
            return None, None
        if resume > start:
            start, end = window(resume)
            if resume > start:
                start, end = window(resume + timedelta(days=1))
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

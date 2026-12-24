"""Time policy shared by the listener, patrol and maintenance UI entry."""
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo


def mode(now=None):
    now = now or datetime.now(ZoneInfo("Asia/Shanghai"))
    end_hour = 19 if now.weekday() < 5 else 9
    return "normal" if 3 <= now.hour < end_hour else "quiet"


def patrol_slot(now):
    """Codex may start a scheduled turn a few minutes before the hour."""
    local = datetime.fromtimestamp(now, ZoneInfo("Asia/Shanghai")) + timedelta(minutes=10)
    if local.hour < 3:
        local -= timedelta(days=1)
        hour = 15
    else:
        hour = 15 if local.hour >= 15 else 3
    return int(local.replace(hour=hour, minute=0, second=0, microsecond=0).timestamp())

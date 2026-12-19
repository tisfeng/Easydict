"""Time policy shared by the listener, patrol and maintenance UI entry."""
from datetime import datetime
from zoneinfo import ZoneInfo


def mode(now=None):
    now = now or datetime.now(ZoneInfo("Asia/Shanghai"))
    end_hour = 19 if now.weekday() < 5 else 9
    return "normal" if 3 <= now.hour < end_hour else "quiet"

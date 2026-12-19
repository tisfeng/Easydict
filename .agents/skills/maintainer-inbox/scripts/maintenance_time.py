"""Time policy shared by the listener, patrol and maintenance UI entry."""
from datetime import datetime
from zoneinfo import ZoneInfo


def mode(now=None):
    now = now or datetime.now(ZoneInfo("Asia/Shanghai"))
    return "normal" if now.weekday() < 5 and 3 <= now.hour < 19 else "quiet"

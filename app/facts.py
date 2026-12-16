"""Live facts for the companion: the clock, and what the owner is working on.

Injected as a short system block on every turn, so it can answer "what time is
it" and "what am I working on today" without hedging. Kept tiny — this
goes into every request.
"""
from __future__ import annotations

import os
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

LOCAL_TZ = ZoneInfo(os.environ.get("LIVE_TALK_TZ", "UTC"))
_cache: tuple[float, str] = (0.0, "")


def _working_lines() -> str:
    """Pull the P0 line and the open loops from hot memory, without the markup."""
    global _cache
    val = os.environ.get("LIVE_TALK_CONTEXT_FILE", "")
    if not val:
        return ""
    working = Path(val).expanduser()
    try:
        mtime = working.stat().st_mtime
    except OSError:
        return ""
    if _cache[0] == mtime:
        return _cache[1]
    out: list[str] = []
    section = None
    for line in working.read_text().splitlines():
        s = line.strip()
        if s.startswith("## "):
            section = s[3:].lower()
            continue
        if section and section.startswith("p0") and s.startswith("- "):
            out.append("Current top priority: " + s[2:])
            break
    for line in working.read_text().splitlines():
        s = line.strip()
        if s.startswith("## ") and "open loops" in s.lower():
            section = "loops"
            continue
        if section == "loops" and s.startswith("- "):
            out.append("Open loop: " + s[2:])
        elif section == "loops" and s.startswith("## "):
            break
    text = "\n".join(out[:4])
    _cache = (mtime, text)
    return text


def facts() -> str:
    now = datetime.now(LOCAL_TZ)
    lines = [
        "Right now: "
        + now.strftime("%A %d %B %Y, %-I:%M %p")
        + " Central time (local timezone).",
        "Today is " + now.strftime("%Y-%m-%d") + ".",
    ]
    w = _working_lines()
    if w:
        lines.append(w)
    return "\n".join(lines)
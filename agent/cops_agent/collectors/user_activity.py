"""Login-profile user activity collector.

Operational session and per-user resource accounting for login nodes.

Privacy contract — this collector deliberately NEVER reports:
  keystrokes, terminal content, shell history, user files,
  environment-variable contents, or full process argv (which may carry
  secrets).  Only ``comm`` (executable name) and aggregate counters leave
  the node, identical to the existing sanitized process table.

Access requires the ``user.activity.read`` capability on the COPS side;
generic metrics permission is not enough (enforced by the COPS API layer —
the agent only exposes the endpoint on the login profile).
"""

import re
import time

from ..util import api, now_iso, run
from .system import _proc_table, USER_RE


def _sessions():
    """Active login sessions from `who -u` (bounded, no pty content)."""
    rc, out, _ = run(["who", "-u"], timeout=10)
    sessions = []
    now = time.time()
    for ln in out.splitlines():
        m = USER_RE.match(ln.strip())
        if not m:
            continue
        sessions.append({
            "user": m.group(1),
            "tty": m.group(2),
            "login": "%s %s" % (m.group(3), m.group(4)),
            "session_type": "remote" if m.group(5) else "local",
            "remote_from": m.group(5),
        })
    return sessions


def _recent_logins(limit=50):
    """Recent login/logout events from `last` — bounded count, no content."""
    rc, out, _ = run(["last", "-n", str(limit), "-w", "-R",
                      "-F", "--time-format", "iso"], timeout=15)
    events = []
    if rc != 0:
        return events
    for ln in out.splitlines():
        ln = ln.strip()
        if not ln or ln.startswith(("wtmp", "btmp", "reboot", "shutdown")):
            continue
        parts = ln.split()
        if len(parts) < 4:
            continue
        events.append({
            "user": parts[0],
            "tty": parts[1] if len(parts) > 1 else None,
            "from": parts[2] if len(parts) > 2 else None,
            "since": parts[3] if len(parts) > 3 else None,
            "until": " ".join(parts[4:]) if len(parts) > 4 else None,
        })
        if len(events) >= limit:
            break
    return events


def _auth_failures(limit=50):
    """Authentication failure counts per user from `lastb` when permitted.

    Read-only; reports counts and last occurrence only — never raw log text.
    Returns None when lastb is unavailable or unreadable (needs privilege).
    """
    rc, out, _ = run(["lastb", "-n", str(limit), "-w",
                      "--time-format", "iso"], timeout=15)
    if rc != 0:
        return None
    per = {}
    for ln in out.splitlines():
        parts = ln.split()
        if len(parts) < 4 or parts[0] in ("btmp",):
            continue
        u = parts[0]
        e = per.setdefault(u, {"user": u, "failures": 0, "last": None})
        e["failures"] += 1
        e["last"] = parts[3]
    return sorted(per.values(), key=lambda x: -x["failures"])


def collect_user_activity(cfg):
    """``GET /api/v1/agent/user-activity`` payload (login profile only)."""
    procs = _proc_table()
    per = {}
    for p in procs:
        u = per.setdefault(p["user"], {
            "user": p["user"], "uid": p["uid"], "processes": 0,
            "cpu_pct": 0.0, "mem_pct": 0.0, "rss_bytes": 0})
        u["processes"] += 1
        u["cpu_pct"] += p["cpu_pct"]
        u["mem_pct"] += p["mem_pct"]
        u["rss_bytes"] += p["rss_bytes"]
    users = sorted(per.values(), key=lambda x: -x["cpu_pct"])
    for u in users:
        u["cpu_pct"] = round(u["cpu_pct"], 1)
        u["mem_pct"] = round(u["mem_pct"], 2)
    sessions = _sessions()
    by_user_sessions = {}
    for s in sessions:
        e = by_user_sessions.setdefault(s["user"], 0)
        by_user_sessions[s["user"]] = e + 1
    return {
        "active_users": sorted(by_user_sessions.keys()),
        "sessions": sessions,
        "session_count": len(sessions),
        "users": users,
        "recent_logins": _recent_logins(),
        "auth_failures": _auth_failures(),
        "privacy": {
            "argv_collected": False,
            "terminal_content_collected": False,
            "shell_history_collected": False,
        },
        "collected_at": now_iso(),
    }


def api_user_activity(cfg):
    return api(True, collect_user_activity(cfg))

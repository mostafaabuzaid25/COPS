"""Shared helpers for COPS Target Agent collectors.

Kept deliberately dependency-free (stdlib only) so the agent runs on a
minimal EL8 python3.6 install exactly like the exporter it replaces.
"""

import base64
import json
import os
import subprocess
import time
from datetime import datetime, timezone


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def b64(s):
    return base64.b64encode(s.encode("utf-8", errors="replace")).decode("ascii")


def run(cmd, timeout, shell=False, input_text=None):
    """Run a bounded local command.  Returns (rc, stdout, stderr)."""
    try:
        data = input_text.encode("utf-8") if input_text is not None else None
        p = subprocess.run(cmd, shell=shell, input=data,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout)
        return (p.returncode,
                p.stdout.decode("utf-8", errors="replace"),
                p.stderr.decode("utf-8", errors="replace"))
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except Exception as e:
        return 255, "", str(e)


def have(cmd):
    """True when *cmd* exists on PATH."""
    for d in os.environ.get("PATH", "/usr/bin:/bin").split(":"):
        if os.path.isfile(os.path.join(d, cmd)):
            return True
    return False


def read_text(path, default=""):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return default


def read_first(path, default=""):
    return read_text(path, default).strip()


def to_int(x):
    try:
        return int(x)
    except (TypeError, ValueError):
        return None


def to_num(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


def sh_quote(s):
    return "'" + s.replace("'", "'\"'\"'") + "'"


def api(ok, data=None, status="", message=""):
    """Uniform COPS API envelope."""
    return {"ok": bool(ok), "data": data,
            "error": None if ok else {"status": status or "failed",
                                      "message": message or "request failed",
                                      "detail": None}}


def json_dumps(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)


def monotonic():
    return time.monotonic()

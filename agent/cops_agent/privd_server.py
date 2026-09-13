"""cops-privd — the COPS privileged operations broker.

Runs as root.  Listens ONLY on a protected Unix socket
(``/run/cops/privd.sock``).  No TCP, no HTTP, no SSH.

It accepts typed JSON requests, one per line:

    {"operation": "agent.update", "request_id": "upd-123"}
    {"operation": "host.reboot",  "request_id": "rb-7"}
    {"operation": "host.shutdown","request_id": "sd-9"}
    {"operation": "job.status",   "request_id": "upd-123"}

and replies with one JSON line.  It NEVER accepts a command, shell string,
argv, arbitrary systemctl unit, or arbitrary package name.  The operation
set below is fixed at compile time — adding a new privileged operation
requires a code change and review, never a new remote parameter.

Privilege boundary: the socket is created root:root mode 0660 — only root
can submit operations, and the agent unit runs as root.  (A legacy
``cops-agent`` group is still honored when it exists on upgraded nodes.)
"""

import json
import os
import pwd
import grp
import socket
import socketserver
import stat
import subprocess
import sys
import threading
import time

DEFAULT_SOCKET = "/run/cops/privd.sock"
# Job records must survive the service restarts that a successful
# agent.update itself triggers — under RuntimeDirectory (/run/cops) a
# restart wiped the table and every success later reported "unknown
# request_id".  /var/lib/cops-agent persists across restarts and reboots.
JOBS_DIR = "/var/lib/cops-agent/privd-jobs"
AGENT_GROUP = "cops-agent"
AGENT_PACKAGE = "cops-target-agent"
DEFAULT_REPO = "cops-agent"
JOB_TTL_S = 86400

# Fixed operation implementations — argv is fully static except for the
# update repo id, which comes only from the broker's own environment
# (COPS_PRIVD_REPO), never from the request.

# Staged agent-update script — written per request into JOBS_DIR and run as
# a transient systemd unit.  A synchronous `dnf update` inside a privd
# thread can never report success: the package's own scriptlets restart
# cops-privd mid-transaction, killing the thread before it records the
# outcome.  The staged unit runs in its own cgroup, so remove/install/
# restart of the agent and privd cannot take it down; the script writes the
# terminal job record itself.
STAGED_UPDATE_SCRIPT = r"""#!/bin/sh
# cops-agent-update — staged in-place reinstall of cops-target-agent.
#   $1 = request_id (job record name)   $2 = dnf repo id
# Sequence: refresh metadata -> stage the rpm locally -> remove -> install
# the staged file -> restore site config -> restart services.  Staging the
# package BEFORE the remove means the agentless window has no repo
# dependency, and a remove+install clears stale payloads an `update`
# would keep.
REQ="${1:?request_id}"; REPO="${2:-cops-agent}"
PKG=cops-target-agent
JOBS=/var/lib/cops-agent/privd-jobs
LOG="$JOBS/$REQ.log"
exec >>"$LOG" 2>&1
echo "=== staged update $REQ repo=$REPO $(date -u '+%Y-%m-%dT%H:%M:%SZ')"

mark() {
    # mark <state> <rc> [detail] — plain python3, no agent modules: the
    # package itself may be absent mid-transaction.
    python3 - "$REQ" "$1" "$2" "$3" <<'PYEOF'
import json, os, sys, time
req, state, rc, detail = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
job = {"request_id": req, "state": state, "detail": detail[-3000:],
       "rc": int(rc), "updated_at": time.time()}
p = "/var/lib/cops-agent/privd-jobs/" + req + ".json"
try:
    with open(p + ".tmp", "w") as f:
        f.write(json.dumps(job))
    os.replace(p + ".tmp", p)
except OSError:
    pass
PYEOF
}

if ! command -v /usr/bin/dnf >/dev/null 2>&1; then
    mark failed 2 "no dnf — tarball install; use the edge installer"
    exit 2
fi

DNF="/usr/bin/dnf --disablerepo=* --enablerepo=$REPO"
PKGDIR="$JOBS/$REQ.pkg"
mkdir -p "$PKGDIR"
rm -f "$PKGDIR"/*.rpm

mark running 0 "refreshing repo metadata"
$DNF --refresh makecache >/dev/null 2>&1 \
    || { mark failed 1 "repo $REPO unreachable"; exit 1; }

$DNF check-update "$PKG" >/dev/null 2>&1
cu=$?
if [ "$cu" -eq 0 ] && rpm -q "$PKG" >/dev/null 2>&1; then
    mark success 0 "already at latest available version"
    exit 0
fi

mark running 0 "staging package download"
$DNF install -y --downloadonly --downloaddir="$PKGDIR" "$PKG" \
    || { mark failed 1 "package download failed"; exit 1; }
RPM="$(ls "$PKGDIR"/$PKG-*.rpm 2>/dev/null | head -1)"
if [ -z "$RPM" ]; then
    if rpm -q "$PKG" >/dev/null 2>&1; then
        mark success 0 "already at latest available version"
        exit 0
    fi
    mark failed 1 "no staged rpm downloaded"
    exit 1
fi

# An rpm erase parks a modified %config as .rpmsave and the reinstall
# writes the package default — preserve the enrolled config ourselves.
[ -f /etc/cops-agent/agent.yml ] \
    && cp -a /etc/cops-agent/agent.yml "$JOBS/agent.yml.$REQ.bak"

mark running 0 "dnf remove $PKG"
/usr/bin/dnf remove -y "$PKG" || { mark failed 1 "dnf remove failed"; exit 1; }

mark running 0 "dnf install staged rpm"
if ! /usr/bin/dnf install -y "$RPM"; then
    # local-file install failed — last resort straight from the repo
    $DNF install -y "$PKG" \
        || { mark failed 1 "install failed; agent package REMOVED"; exit 1; }
fi
[ -f "$JOBS/agent.yml.$REQ.bak" ] \
    && cp -a "$JOBS/agent.yml.$REQ.bak" /etc/cops-agent/agent.yml

mark running 0 "restarting services"
systemctl daemon-reload >/dev/null 2>&1
systemctl enable cops-privd cops-agent >/dev/null 2>&1
if systemctl restart cops-privd cops-agent; then
    rm -rf "$PKGDIR"
    mark success 0 "remove+install complete; services restarted"
    exit 0
fi
mark failed 1 "installed but service restart failed"
exit 1
"""


def _stage_agent_update(request_id, env):
    """Stage agent.update as a detached transient systemd unit.

    The unit runs the remove+install+restart outside privd's cgroup, so
    the service restart the update performs cannot kill the job before
    its outcome is recorded.  The staged script writes the terminal job
    record to JOBS_DIR itself; privd only records that it launched.
    """
    repo = env.get("COPS_PRIVD_REPO", DEFAULT_REPO)
    safe = "".join(c for c in request_id if c.isalnum() or c in "-_.")
    # One staged update at a time: a recent "running" record means another
    # transient unit owns the package transaction — refuse rather than race.
    try:
        for name in os.listdir(JOBS_DIR):
            if not name.endswith(".json"):
                continue
            try:
                with open(os.path.join(JOBS_DIR, name),
                          encoding="utf-8") as f:
                    job = json.load(f)
            except (OSError, ValueError):
                continue
            if (job.get("state") == "running" and
                    job.get("request_id") != request_id and
                    time.time() - job.get("updated_at", 0) < 1800):
                _job_write(request_id, "failed",
                           "another update already in progress: %s"
                           % job.get("request_id"), rc=3)
                return
    except OSError:
        pass
    script = os.path.join(JOBS_DIR, safe + ".sh")
    with open(script, "w", encoding="utf-8") as f:
        f.write(STAGED_UPDATE_SCRIPT)
    os.chmod(script, 0o700)
    unit = "cops-agent-update-" + safe
    p = subprocess.run(["/usr/bin/systemd-run", "--unit=" + unit,
                        "--collect",
                        "--description=COPS staged agent update",
                        "/bin/sh", script, request_id, repo],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=30)
    if p.returncode != 0:
        raise RuntimeError("systemd-run failed: %s" %
                           p.stderr.decode("utf-8", "replace")[-300:])
    _job_write(request_id, "running",
               "staged as transient unit %s" % unit)


def _op_host_reboot(env):
    return ["/usr/bin/systemctl", "reboot"]


def _op_host_shutdown(env):
    return ["/usr/bin/systemctl", "poweroff"]


def _op_agent_set_profile(env, params):
    # Profile is validated against the agent's own allowlist before the op
    # is built — params never flow into argv unchecked.
    from .config import PROFILES
    profile = (params or {}).get("profile") or ""
    if profile not in list(PROFILES) + ["auto"]:
        raise ValueError("invalid profile %r" % profile)
    return [["/usr/bin/cops-agent", "setup", profile],
            ["/usr/bin/systemctl", "try-restart", "cops-agent.service"]]


# Operations that take a params dict from the request.
_OPS_WITH_PARAMS = {"agent.set_profile"}

OPERATIONS = {
    "agent.update": _stage_agent_update,
    "host.reboot": _op_host_reboot,
    "host.shutdown": _op_host_shutdown,
    "agent.set_profile": _op_agent_set_profile,
}

# Ops the broker stages itself (detached execution + self-recorded job
# state) rather than running synchronously in a broker thread.
_STAGED_OPS = {"agent.update"}

# Job metadata states (COPS maps these onto the update lifecycle).
JOB_STATES = ("queued", "running", "success", "failed")


def _job_path(request_id):
    safe = "".join(c for c in request_id if c.isalnum() or c in "-_.")
    return os.path.join(JOBS_DIR, safe + ".json")


def _job_write(request_id, state, detail="", rc=None):
    try:
        os.makedirs(JOBS_DIR, exist_ok=True)
        job = {"request_id": request_id, "state": state, "detail": detail,
               "rc": rc, "updated_at": time.time()}
        with open(_job_path(request_id), "w", encoding="utf-8") as f:
            json.dump(job, f)
    except OSError:
        pass


def job_status(request_id):
    try:
        with open(_job_path(request_id), "r", encoding="utf-8") as f:
            job = json.load(f)
        if time.time() - job.get("updated_at", 0) > JOB_TTL_S:
            return None
        return job
    except (OSError, ValueError):
        return None


def _run_operation(operation, request_id, params=None):
    builder = OPERATIONS.get(operation)
    if builder is None:
        _job_write(request_id, "failed", "unknown operation", rc=2)
        return
    if operation in _STAGED_OPS:
        try:
            builder(request_id, os.environ)
        except Exception as e:
            _job_write(request_id, "failed",
                       "staging failed: %s: %s" % (type(e).__name__, e),
                       rc=255)
        return
    try:
        argv = builder(os.environ, params) if operation in _OPS_WITH_PARAMS \
            else builder(os.environ)
    except Exception as e:
        _job_write(request_id, "failed",
                   "%s: %s" % (type(e).__name__, e), rc=2)
        return
    commands = argv if argv and isinstance(argv[0], list) else [argv]
    detail = " ; ".join(" ".join(a) for a in commands)
    _job_write(request_id, "running", detail)
    try:
        for cmd in commands:
            p = subprocess.run(cmd, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, timeout=1800)
            detail += "\n" + (p.stdout + p.stderr).decode(
                "utf-8", errors="replace")[-4000:]
            if p.returncode != 0:
                _job_write(request_id, "failed", detail[-4000:],
                           rc=p.returncode)
                return
        _job_write(request_id, "success", detail[-4000:], rc=0)
    except subprocess.TimeoutExpired:
        _job_write(request_id, "failed", "operation timed out", rc=124)
    except Exception as e:
        _job_write(request_id, "failed", "%s: %s" % (type(e).__name__, e),
                   rc=255)


class _Handler(socketserver.StreamRequestHandler):
    def handle(self):
        line = self.rfile.readline(1 << 16)
        try:
            req = json.loads(line.decode("utf-8"))
        except ValueError:
            self._reply({"ok": False, "error": "invalid json"})
            return
        if not isinstance(req, dict):
            self._reply({"ok": False, "error": "request must be an object"})
            return
        operation = req.get("operation")
        request_id = req.get("request_id") or ""
        if operation == "job.status":
            job = job_status(request_id)
            self._reply({"ok": job is not None,
                         "request_id": request_id,
                         "job": job,
                         "error": None if job else "unknown request_id"})
            return
        if operation not in OPERATIONS:
            self._reply({"ok": False, "request_id": request_id,
                         "error": "unsupported operation"})
            return
        if not isinstance(request_id, str) or not (0 < len(request_id) <= 128):
            self._reply({"ok": False, "error": "invalid request_id"})
            return
        _job_write(request_id, "queued")
        threading.Thread(target=_run_operation,
                         args=(operation, request_id,
                               req.get("params")), daemon=True).start()
        self._reply({"ok": True, "request_id": request_id,
                     "accepted": True, "operation": operation})

    def _reply(self, obj):
        self.wfile.write(json.dumps(obj).encode("utf-8") + b"\n")


class _Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def _secure_socket(path):
    try:
        gid = grp.getgrnam(AGENT_GROUP).gr_gid
    except KeyError:
        gid = 0
    try:
        os.chown(path, 0, gid)
    except OSError:
        pass
    os.chmod(path, 0o660)


def serve(socket_path=DEFAULT_SOCKET):
    os.makedirs(os.path.dirname(socket_path), exist_ok=True)
    os.makedirs(JOBS_DIR, exist_ok=True)
    if os.path.exists(socket_path):
        os.unlink(socket_path)
    server = _Server(socket_path, _Handler)
    _secure_socket(socket_path)
    sys.stderr.write("cops-privd listening on %s\n" % socket_path)
    server.serve_forever()


def main():
    import argparse
    parser = argparse.ArgumentParser(
        description="COPS privileged operations broker (root)")
    parser.add_argument("--socket", default=os.environ.get(
        "COPS_PRIVD_SOCKET", DEFAULT_SOCKET))
    parser.add_argument("--check", action="store_true",
                        help="verify configuration and exit")
    args = parser.parse_args()
    if args.check:
        print("operations: %s" % ", ".join(sorted(OPERATIONS)))
        return
    if os.geteuid() != 0:
        sys.stderr.write("cops-privd must run as root\n")
        sys.exit(77)
    serve(args.socket)


if __name__ == "__main__":
    main()

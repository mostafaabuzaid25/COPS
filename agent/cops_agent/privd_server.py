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


def _op_agent_update(env):
    repo = env.get("COPS_PRIVD_REPO", DEFAULT_REPO)
    # --refresh forces metadata re-fetch: node caches otherwise hide newly
    # published packages ("Nothing to do" while an update exists).
    return ["/usr/bin/dnf", "--disablerepo=*", "--enablerepo=%s" % repo,
            "--refresh", "update", "-y", AGENT_PACKAGE]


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
    "agent.update": _op_agent_update,
    "host.reboot": _op_host_reboot,
    "host.shutdown": _op_host_shutdown,
    "agent.set_profile": _op_agent_set_profile,
}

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

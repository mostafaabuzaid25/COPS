"""cops-updater job store + privileged operation executor.

A *job* is a JSON record in ``JOBS_DIR`` that survives every restart —
including the service restart an update performs on itself.  Unlike
cops-privd there are no in-memory job records and nothing under ``/run``.

Two execution styles, mirroring the operations:

  * Staged ops (agent.update, updater.update) launch a detached
    transient systemd unit that runs a fixed pip script: the service
    restart the install performs (on the agent or the updater itself)
    cannot kill the job before it records its outcome.

  * Immediate ops (host.reboot, host.shutdown) return "accepted" at
    once — the requester already knows success means "node went down".

All ops execute a fixed program path — no command strings cross the
API boundary.
"""

import json
import os
import re
import subprocess
import sys
import time

from . import JOBS_DIR


# Seconds an open update record may sit without its unit existing
# before it is reconciled as stale (G5 — PID/time-aware lock lease).
UPDATE_STALE_S = int(os.environ.get("COPS_UPDATE_STALE_S", "3600")
                     or 3600)


def job_path(request_id):
    rid = re.sub(r"[^A-Za-z0-9_.\-]", "_", request_id)
    return os.path.join(JOBS_DIR, rid + ".json")


def load_job(request_id):
    path = job_path(request_id)
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except OSError:
        return None


def save_job(request_id, **fields):
    os.makedirs(JOBS_DIR, exist_ok=True)
    rec = load_job(request_id) or {"request_id": request_id}
    rec.update(fields)
    rec["updated_at"] = time.time()
    tmp = job_path(request_id) + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(rec, f, indent=2)
    os.replace(tmp, job_path(request_id))
    return rec


def job_state(request_id):
    rec = load_job(request_id)
    if not rec:
        return None
    # Update detail from the staged script's progress marker when present.
    try:
        with open(job_path(request_id) + ".detail", "r",
                  encoding="utf-8") as f:
            detail = f.readline().strip()
        if detail:
            rec["detail"] = detail
    except OSError:
        pass
    # A killed unit never reaches the runner's mark — derive state from
    # the unit when the record is still open.  A unit that was never
    # loaded (LoadState=not-found) tells us nothing: the runner may just
    # not have started yet — leave the record open rather than guess.
    if rec.get("state") in ("queued", "running"):
        try:
            out = subprocess.run(
                ["systemctl", "show", "cops-update-%s.service" % request_id,
                 "-p", "LoadState", "-p", "ActiveState",
                 "-p", "ExecMainStatus"],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                timeout=10).stdout.decode("utf-8", "replace")
        except Exception:
            return rec
        vals = dict(kv.split("=", 1) for kv in out.split() if "=" in kv)
        if vals.get("LoadState") == "not-found":
            # A job whose transient unit was never loaded (or is already
            # gone) is stale once it outlives the lease — recover the
            # node-local update lock instead of reporting update_busy
            # forever (G5 stale-lock recovery).
            age = time.time() - float(rec.get("updated_at") or 0)
            if age > UPDATE_STALE_S:
                save_job(request_id, state="failed", rc=1,
                         detail="stale update record — unit never ran")
                rec = load_job(request_id)
            return rec
        if vals.get("ActiveState") in ("failed", "inactive") and \
                vals.get("ExecMainStatus") not in (None, ""):
            try:
                rc = int(vals.get("ExecMainStatus") or "1")
            except ValueError:
                rc = 1
            save_job(request_id, state="success" if rc == 0 else "failed",
                     rc=rc)
            rec = load_job(request_id)
    return rec


def _write_script(name, text):
    path = os.path.join(JOBS_DIR, name)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(path, 0o755)
    return path


# The staged update script.  Runs INSIDE its own transient unit, so a
# service restart (agent or updater) cannot kill it.  The unit is now a
# thin wrapper: all stage logic lives in cops_updater.stager (Python —
# wheel staging + hash/manifest verification + integrity-driven repair +
# import verification + rollback), which persists every transition into
# the job record so an interrupted run resumes instead of restarting
# blind.  pip is the only installer; the private index URL carries the
# repo key for auth.
#
# Usage: update.sh <request_id> <package> <desired_version> <server>
# CLEAN/PROFILE come from the per-job env file: a clean reprovision
# uninstalls the package and purges runtime state (agent_id survives)
# before the wheel goes on; PROFILE runs `cops-agent setup <profile>`
# after install so the node lands locked on the requested role.
_UPDATE_SCRIPT = r"""#!/bin/sh
REQ=$1; PKG=$2; VER=$3; SERVER=$4
JOBS=/var/lib/cops-updater/jobs
LOG=$JOBS/$REQ.log
REPO_KEY=""
EDGE_IP=""
PROFILE=""
CLEAN=""
# set -a: sourced assignments must be EXPORTED — EDGE_IP reaches the
# stager only through os.environ, so a plain `.` leaves it shell-local
# and the index host never gets the edge pin.
if [ -f $JOBS/$REQ.env ]; then
  set -a
  . $JOBS/$REQ.env
  set +a
fi
CLEAN_ARG=""
[ "$CLEAN" = "1" ] && CLEAN_ARG="--clean"
exec %s -m cops_updater.stager "$REQ" "$PKG" "$VER" "$SERVER" \
  --repo-key "$REPO_KEY" --jobs-dir "$JOBS" --profile "$PROFILE" \
  $CLEAN_ARG >> $LOG 2>&1
"""


# The staged self-removal script.  Runs INSIDE its own transient unit —
# stopping cops-agent/cops-updater mid-run cannot kill it.  Pure POSIX
# shell: it must keep running after the venv and state trees are deleted,
# so it is staged under /run (outside every path it removes), never in
# the jobs dir.  Deletes units + drop-ins + wants links, uninstalls both
# wheels through the venv pip, removes enrollment material, identity and
# runtime state, then removes the venv and itself.
#
# Usage: uninstall.sh <request_id> <venv_dir>
_UNINSTALL_SCRIPT = r"""#!/bin/sh
REQ=$1
VENV=$2
JOBS=/var/lib/cops-updater/jobs
mkdir -p "$JOBS"
printf '{"state":"uninstalling"}\n' > "$JOBS/$REQ.state" 2>/dev/null || :
for u in cops-agent cops-updater cops-exporter cops-privd; do
  systemctl disable --now "$u" >/dev/null 2>&1 || :
  rm -f "/etc/systemd/system/$u.service" \
        "/usr/lib/systemd/system/$u.service" \
        "/etc/systemd/system/multi-user.target.wants/$u.service"
  rm -rf "/etc/systemd/system/$u.service.d" \
         "/run/systemd/system/$u.service.d" \
         "/usr/lib/systemd/system/$u.service.d"
done
systemctl daemon-reload
if [ -n "$VENV" ] && [ -x "$VENV/bin/pip" ]; then
  "$VENV/bin/pip" uninstall -y cops-agent cops-updater >/dev/null 2>&1 || :
fi
# DNS-less /etc/hosts pins written by install.sh carry the tagged suffix.
sed -i '/ # cops-agent$/d' /etc/hosts 2>/dev/null || :
rm -rf /etc/cops-agent /var/lib/cops-agent
case "$VENV" in
  *_cops_agent*) rm -rf "$VENV" ;;
esac
rm -rf /var/lib/cops-updater
systemctl daemon-reload
rm -f "$0"
exit 0
"""


def stage_uninstall(request_id):
    """Stage a detached agent self-removal (``agent.uninstall``).

    The transient unit outlives the services it stops.  request_id is
    sanitized before it touches a path — the API validator checks length
    only, and this id becomes a script filename.  The venv is resolved
    from this interpreter's own location and passed as argv — the shell
    pattern guard in the script only removes ``*_cops_agent*`` roots, so
    a foreign interpreter location can never be deleted.
    """
    rid = re.sub(r"[^A-Za-z0-9_-]", "", str(request_id or ""))
    if not rid:
        return {"accepted": False, "error": "invalid request_id"}
    venv = os.path.dirname(os.path.dirname(os.path.abspath(
        sys.executable)))
    # Only hand the script a real per-host agent venv — a system
    # interpreter (/usr) must never reach the pip-uninstall/rm steps.
    if "_cops_agent" not in os.path.basename(venv):
        venv = ""
    save_job(rid, state="queued", op="agent.uninstall", stage="QUEUED",
             detail="staged agent self-removal")
    run_script = "/run/cops-uninstall-%s.sh" % rid
    try:
        with open(run_script, "w", encoding="utf-8") as f:
            f.write(_UNINSTALL_SCRIPT)
        os.chmod(run_script, 0o700)
    except OSError as e:
        save_job(rid, state="failed", detail="stage write failed")
        return {"accepted": False, "error": str(e)}
    rc = subprocess.call(
        ["systemd-run", "--unit", "cops-uninstall-%s" % rid,
         "--description", "COPS agent self-removal",
         "/bin/sh", run_script, rid, venv])
    if rc != 0:
        save_job(rid, state="failed", rc=rc,
                 detail="systemd-run rc=%d" % rc)
        return {"accepted": False,
                "error": "uninstall dispatch failed rc=%d" % rc}
    return {"accepted": True}


def _canon_profile(profile):
    """Validate + canonicalize a profile token for node-side setup.

    Returns (canonical, error).  Shape first (no arbitrary tokens cross
    into a shell argv), then the canonical vocabulary — retired
    classifications fold to ``auto`` exactly like the agent boundary.
    """
    profile = str(profile or "").strip()
    if not profile:
        return "", ""
    if not re.match(r"^[a-z0-9_\-]{1,32}$", profile):
        return "", "invalid profile"
    try:
        from cops_agent.config import PROFILES, PROFILE_ALIASES
        canon = PROFILE_ALIASES.get(profile, profile)
        if canon not in PROFILES and canon != "auto":
            return "", "unknown profile %r" % profile
        return canon, ""
    except ImportError:
        return profile, ""


def stage_update(request_id, package, desired_version, server, repo_key="",
                 edge_ip="", release_id="", wheel_sha256="",
                 parent_request_id="", clean=False, profile=""):
    """Stage a detached pip update for ``package`` (cops-agent|cops-updater).

    Always a clean ``pip install --upgrade`` — pip resolves the package
    atomically, no partial remove state.  The transient unit outlives
    the service restart it performs.  ``repo_key`` (a short-TTL key the
    management side mints per dispatch) is written to the job env file so
    the download works even on nodes whose pip-repo.conf/repo.key are
    missing — the update flow stays reproducible.  ``edge_ip`` (the
    install-proven management path) is staged the same way so the pip
    index is pinned to a reachable edge address.

    ``clean`` turns the job into a reprovision: the cops-agent package is
    uninstalled and runtime state purged (``agent_id`` — the identity
    binding — survives; ``/etc/cops-agent`` credentials/config survive)
    before the wheel is installed fresh.  ``profile`` runs
    ``cops-agent setup <profile>`` after install — how an operator
    profile assignment lands on the node (remove + reinstall clean).
    """
    if package not in ("cops-agent", "cops-updater"):
        return {"accepted": False, "error": "unknown package %r" % package}
    if (clean or profile) and package != "cops-agent":
        return {"accepted": False,
                "error": "clean/profile apply to cops-agent only"}
    if not server or "://" not in str(server):
        return {"accepted": False, "error": "no server configured"}
    ver = str(desired_version or "")
    # Exact version only — "latest" is resolved by the management side
    # before dispatch; the updater never interprets a floating version.
    if not re.match(r"^[A-Za-z0-9.\-+_]{1,64}$", ver) or ver == "latest":
        return {"accepted": False, "error": "invalid desired_version"}
    profile, perr = _canon_profile(profile)
    if perr:
        return {"accepted": False, "error": perr}
    if edge_ip and not re.match(r"^\d+\.\d+\.\d+\.\d+$", str(edge_ip)):
        edge_ip = ""
    if repo_key:
        if not re.match(r"^repo-[A-Za-z0-9\-]{4,80}$", repo_key):
            return {"accepted": False, "error": "invalid repo_key"}
    envp = os.path.join(JOBS_DIR, request_id + ".env")
    with open(envp, "w", encoding="utf-8") as f:
        f.write("REPO_KEY=%s\nEDGE_IP=%s\nCLEAN=%s\nPROFILE=%s\n" %
                (repo_key, edge_ip, "1" if clean else "", profile))
    os.chmod(envp, 0o600)
    # The transient unit runs under the SAME interpreter as this daemon —
    # the per-host venv python, which alone can see the venv's packages.
    script = _write_script("update.sh", _UPDATE_SCRIPT % sys.executable)
    save_job(request_id, state="queued", op=package + ".update",
             target=ver, stage="QUEUED",
             desired_version=ver, release_id=release_id or ver,
             wheel_sha256=wheel_sha256 or "",
             parent_request_id=parent_request_id or "",
             clean=bool(clean), profile=profile,
             detail=("staged %s to %s%s" %
                     ("reprovision" if clean else "update", ver,
                      (" profile=%s" % profile) if profile else "")))
    rc = subprocess.call(
        ["systemd-run", "--unit", "cops-update-%s" % request_id,
         "--description", "COPS %s %s -> %s" %
         ("reprovision" if clean else "update", package, ver),
         "/bin/sh", script, request_id, package, ver, server])
    if rc != 0:
        save_job(request_id, state="failed", rc=rc,
                 detail="systemd-run rc=%d" % rc)
        return {"accepted": False,
                "error": "update dispatch failed rc=%d" % rc}
    return {"accepted": True}


def _agent_bin():
    """Resolve the cops-agent console script (the running interpreter's
    bin dir = the per-host venv; legacy system locations as fallback)."""
    for cand in (os.path.join(os.path.dirname(sys.executable),
                              "cops-agent"),
                 "/usr/local/bin/cops-agent", "/usr/bin/cops-agent"):
        if os.path.isfile(cand):
            return cand
    return "cops-agent"


# ops: name -> (program argv, may_run_detached)
OPERATIONS = {
    "host.reboot": (["systemctl", "reboot"], True),
    "host.shutdown": (["systemctl", "poweroff"], True),
    "agent.set_profile": ([_agent_bin()], True),
}


def run_operation(operation, request_id, params=None):
    """Execute a fixed operation.  Returns the reply dict."""
    if operation in ("agent.update", "updater.update"):
        # Params arrive via the API caller; run_operation is the
        # non-staged fallback used for immediate ops.
        return {"ok": False, "error": "updates are staged; "
                "use stage_update()"}
    spec = OPERATIONS.get(operation)
    if not spec:
        return {"ok": False, "error": "unknown operation"}
    argv, detached = spec
    if operation == "agent.set_profile":
        # In-place fallback — the staged path (clean reprovision) is the
        # normal route; this remains for nodes where no package version
        # can be resolved for a reinstall.
        profile, perr = _canon_profile((params or {}).get("profile"))
        if perr or not profile:
            return {"ok": False, "error": perr or "invalid profile"}
        argv = argv + ["setup", profile]
    argv = [str(a) for a in argv]
    save_job(request_id, state="running", op=operation)
    if detached:
        rc = subprocess.call(
            ["systemd-run", "--unit", "cops-op-%s" % request_id] + argv)
        if rc == 0:
            save_job(request_id, state="running",
                     detail="detached (unit cops-op-%s)" % request_id)
            return {"ok": True, "detached": True}
        save_job(request_id, state="failed", rc=rc,
                 detail="dispatch rc=%d" % rc)
        return {"ok": False, "error": "dispatch failed rc=%d" % rc}
    try:
        proc = subprocess.run(argv, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=240)
    except subprocess.TimeoutExpired:
        save_job(request_id, state="failed", rc=124,
                 detail="timed out")
        return {"ok": False, "error": "operation timed out"}
    out = (proc.stdout or b"").decode("utf-8", "replace")[:2000]
    save_job(request_id, state="success" if proc.returncode == 0
             else "failed", rc=proc.returncode, detail=out)
    return {"ok": proc.returncode == 0, "rc": proc.returncode,
            "output": out}

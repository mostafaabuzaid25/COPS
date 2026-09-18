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
import time

from . import JOBS_DIR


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
                capture_output=True, text=True, timeout=10).stdout
        except Exception:
            return rec
        vals = dict(kv.split("=", 1) for kv in out.split() if "=" in kv)
        if vals.get("LoadState") == "not-found":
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
# service restart (agent or updater) cannot kill it.  pip is the only
# installer; the private index URL carries the repo key for auth and
# PIP_CERT pins the CA — no RPM/dnf anywhere in the path.
#
# Usage: staged-update.sh <request_id> <package> <desired_version> <server>
_UPDATE_SCRIPT = r"""#!/bin/sh
REQ=$1; PKG=$2; VER=$3; SERVER=$4
JOBS=/var/lib/cops-updater/jobs
LOG=$JOBS/$REQ.log
mark() { printf '{"request_id":"%s","state":"%s","rc":%s,"detail":"%s","updated_at":%s}\n' \
  "$REQ" "$2" "$3" "$4" "$(date +%s)" > $JOBS/$REQ.json.tmp \
  && mv -f $JOBS/$REQ.json.tmp $JOBS/$REQ.json; }
step() { echo "$1" > $JOBS/$REQ.json.detail; echo "cops-updater[$REQ] $1" >> $LOG; }
step "resolving $PKG $VER"
if [ "$VER" = "latest" ]; then SPEC="$PKG"; else SPEC="$PKG==$VER"; fi
# The recorded index URL (written at setup) is authoritative — it keeps
# working when agent.yml carries a stale server value.  Fall back to the
# server arg + repo.key.
CONF=/etc/cops-agent/pip-repo.conf
INDEX=$(sed -n 's/^index_url=//p' $CONF 2>/dev/null | head -1)
EDGE_IP=""; RARG=""
[ -f $JOBS/$REQ.env ] && . $JOBS/$REQ.env
[ -z "$EDGE_IP" ] && \
  EDGE_IP=$(sed -n 's/^edge_ip:[[:space:]]*//p' /etc/cops-agent/agent.yml 2>/dev/null | head -1)
if [ -z "$INDEX" ]; then
  # The dispatch may carry a short-TTL repo key (reproducible even when
  # pip-repo.conf/repo.key are absent); the staged env file holds it.
  KEY="$REPO_KEY"
  [ -z "$KEY" ] && KEY=$(tr -d '[:space:]' < /etc/cops-agent/repo.key 2>/dev/null)
  HOST=$(echo "$SERVER" | sed 's|^[a-z]*://||; s|/.*||')
  SCHEME=$(echo "$SERVER" | sed 's|://.*||'); [ -z "$SCHEME" ] && SCHEME=https
  INDEX="$SCHEME://cops:$KEY@$HOST/pypi/simple"
fi
# Proven-path pin: route the index + CA fetches through the install-proven
# edge address — the edge cert carries IP SANs, so pip verifies the
# literal and a stale/rotating DNS answer cannot strand the update.
if [ -n "$EDGE_IP" ]; then
  # Host:port come from the INDEX itself (pre-rewrite) so --resolve
  # covers exactly the endpoint pip will dial.
  EH=$(echo "$INDEX" | sed -E 's|^[a-z]*://([^@/]*@)?||; s|[:/].*||')
  EP=$(echo "$INDEX" | sed -nE 's|^[a-z]*://([^@/]*@)?[^:/]*:([0-9]+).*|\2|p')
  [ -z "$EP" ] && EP=443
  INDEX=$(echo "$INDEX" | sed -E "s|(//([^@/]*@)?)[^:/]*|\1$EDGE_IP|")
  RARG="--resolve $EH:$EP:$EDGE_IP"
  # The mgmt-CA curl dials SERVER — pin that host:port too when it
  # differs from the index endpoint.
  SH=$(echo "$SERVER" | sed 's|^[a-z]*://||; s|[:/].*||')
  SP=$(echo "$SERVER" | sed -n 's|.*:\([0-9][0-9]*\).*|\1|p')
  [ -z "$SP" ] && SP=443
  [ "$SH:$SP" != "$EH:$EP" ] && [ -n "$SH" ] && \
    RARG="$RARG --resolve $SH:$SP:$EDGE_IP"
fi
export PIP_CERT=/etc/cops-agent/ca.crt PIP_DISABLE_PIP_VERSION_CHECK=1
export PIP_INDEX_URL="$INDEX"
step "pip install --upgrade $SPEC"
# --force-reinstall: dev builds are republished under the SAME version,
# so "already satisfied" would leave stale code in place while the job
# reports success.  The wheel is tiny; reinstalling guarantees the node
# runs the published build.
python3 -m pip install --upgrade --force-reinstall "$SPEC" \
  >> $LOG 2>&1 || \
  { step "pip failed"; mark x failed 1 "pip install failed"; exit 1; }
step "verifying install"
MOD=$(echo "$PKG" | tr '-' '_')
python3 -c "import $MOD" >/dev/null 2>&1 || \
  { step "import check failed"; mark x failed 1 "package not importable"; exit 1; }
# Exact-version assert: a run reporting success while the old build stays
# installed is a false positive (untrusted/unreachable index -> resolver
# no-op).  pip show must equal the request or the job is failed.  RPM-style
# requests (1.1.0-0.devN) normalize to PEP440 (1.1.0.devN).
if [ "$VER" != "latest" ]; then
  GOT=$(python3 -m pip show "$PKG" 2>/dev/null | sed -n 's/^Version: //p')
  WANT=$(echo "$VER" | sed 's/-0\.dev/.dev/; s/-/_/g')
  GOT=$(echo "$GOT" | sed 's/-0\.dev/.dev/; s/-/_/g')
  [ "$GOT" = "$WANT" ] || \
    { step "version mismatch ($GOT != $WANT)"; mark x failed 1 \
      "installed version $GOT does not match requested $WANT"; exit 1; }
fi
# Trust migration: refresh the management CA before restarting so the new
# code trusts the current management anchor immediately.  The CA cert is
# public material over the agent-CA-verified channel — best-effort only.
if [ -f /etc/cops-agent/ca.crt ]; then
  curl -sf --cacert /etc/cops-agent/ca.crt --max-time 15 $RARG \
    "$SERVER/api/v1/agents/mgmt-ca" -o /etc/cops-agent/mgmt-ca.crt.new \
    && grep -q "BEGIN CERTIFICATE" /etc/cops-agent/mgmt-ca.crt.new \
    && mv /etc/cops-agent/mgmt-ca.crt.new /etc/cops-agent/mgmt-ca.crt \
    && chmod 644 /etc/cops-agent/mgmt-ca.crt \
    || { rm -f /etc/cops-agent/mgmt-ca.crt.new; \
         step "mgmt-ca refresh skipped"; }
fi
case "$PKG" in
  cops-agent)
    step "restarting cops-agent"
    systemctl restart cops-agent >> $LOG 2>&1 || \
      { step "agent restart failed"; mark x failed 1 "restart failed"; exit 1; }
    # Installation loop: confirm the agent is alive before finishing;
    # retry the restart once if it is still coming up.
    i=0; while [ $i -lt 12 ]; do
      sleep 5
      systemctl is-active --quiet cops-agent && break
      i=$((i+1))
      if [ $i -eq 6 ]; then step "agent still starting; retrying restart"; \
        systemctl restart cops-agent >> $LOG 2>&1; fi
    done
    systemctl is-active --quiet cops-agent || \
      { step "agent not active after update"; mark x failed 1 \
        "agent did not recover"; exit 1; }
    ;;
  cops-updater)
    step "restarting cops-updater"
    # systemctl restart returns after the unit is signalled; the new
    # updater process runs with the upgraded code.
    systemctl restart cops-updater >> $LOG 2>&1 || true
    ;;
esac
mark x success 0 "done"
step "done"
"""


def stage_update(request_id, package, desired_version, server, repo_key="",
                 edge_ip=""):
    """Stage a detached pip update for ``package`` (cops-agent|cops-updater).

    Always a clean ``pip install --upgrade`` — pip resolves the package
    atomically, no partial remove state.  The transient unit outlives
    the service restart it performs.  ``repo_key`` (a short-TTL key the
    management side mints per dispatch) is written to the job env file so
    the download works even on nodes whose pip-repo.conf/repo.key are
    missing — the update flow stays reproducible.  ``edge_ip`` (the
    install-proven management path) is staged the same way so the pip
    index is pinned to a reachable edge address.
    """
    if package not in ("cops-agent", "cops-updater"):
        return {"accepted": False, "error": "unknown package %r" % package}
    if not server or "://" not in str(server):
        return {"accepted": False, "error": "no server configured"}
    ver = str(desired_version or "")
    # Exact version only — "latest" is resolved by the management side
    # before dispatch; the updater never interprets a floating version.
    if not re.match(r"^[A-Za-z0-9.\-+_]{1,64}$", ver) or ver == "latest":
        return {"accepted": False, "error": "invalid desired_version"}
    if edge_ip and not re.match(r"^\d+\.\d+\.\d+\.\d+$", str(edge_ip)):
        edge_ip = ""
    if repo_key:
        if not re.match(r"^repo-[A-Za-z0-9\-]{4,80}$", repo_key):
            return {"accepted": False, "error": "invalid repo_key"}
    if repo_key or edge_ip:
        envp = os.path.join(JOBS_DIR, request_id + ".env")
        with open(envp, "w", encoding="utf-8") as f:
            f.write("REPO_KEY=%s\nEDGE_IP=%s\n" % (repo_key, edge_ip))
        os.chmod(envp, 0o600)
    script = _write_script("update.sh", _UPDATE_SCRIPT)
    save_job(request_id, state="queued", op=package + ".update",
             target=ver,
             detail="staged update to %s" % ver)
    rc = subprocess.call(
        ["systemd-run", "--unit", "cops-update-%s" % request_id,
         "--description", "COPS update %s -> %s" % (package, ver),
         "/bin/sh", script, request_id, package, ver, server])
    if rc != 0:
        save_job(request_id, state="failed", rc=rc,
                 detail="systemd-run rc=%d" % rc)
        return {"accepted": False,
                "error": "update dispatch failed rc=%d" % rc}
    return {"accepted": True}


def _agent_bin():
    """Resolve the cops-agent console script (/usr/local/bin on a root
    pip install, virtualenv bin otherwise, PATH last)."""
    for cand in ("/usr/local/bin/cops-agent", "/usr/bin/cops-agent"):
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
        profile = str((params or {}).get("profile") or "")
        if not re.match(r"^[a-z0-9\-]{1,32}$", profile):
            return {"ok": False, "error": "invalid profile"}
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
        proc = subprocess.run(argv, capture_output=True, text=True,
                              timeout=240)
    except subprocess.TimeoutExpired:
        save_job(request_id, state="failed", rc=124,
                 detail="timed out")
        return {"ok": False, "error": "operation timed out"}
    out = ((proc.stdout or "") + (proc.stderr or ""))[:2000]
    save_job(request_id, state="success" if proc.returncode == 0
             else "failed", rc=proc.returncode, detail=out)
    return {"ok": proc.returncode == 0, "rc": proc.returncode,
            "output": out}

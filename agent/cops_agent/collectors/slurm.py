"""Slurm collectors — moved verbatim from bin/cops-exporter.

Only useful on Slurm management/controller hosts; the ``slurm_controller``
profile gates these endpoints.  ``api_slurm_identity`` and
``api_slurm_identity_map`` are new: they expose *authoritative* Slurm-side
node identity (NodeName/NodeHostName/NodeAddr/cluster) so the COPS Identity
Resolver never has to transform names heuristically.
"""

import re
import socket

from ..util import api, have, now_iso, run, sh_quote, to_int as _int


def _slurm_available():
    return have("sinfo") and have("scontrol")


def _slurm_rows(cmd, timeout=45):
    rc, out, err = run(cmd, timeout=timeout)
    if rc != 0:
        return None, err.strip() or "command failed (rc=%d)" % rc
    return out, None


def api_slurm_health():
    if not _slurm_available():
        return api(False, status="unsupported",
                   message="slurm commands not present on this host")
    out, err = _slurm_rows(["sinfo", "-h", "-o", "%V"], timeout=15)
    if err:
        return api(False, status="backend_failure", message=err)
    return api(True, {"slurm_version": out.strip(), "state": "collected",
                      "cluster_name": _slurm_cluster_name(),
                      "collected_at": now_iso()})


def api_slurm_nodes():
    """Node state via sinfo -N plus scontrol detail — normalized rows."""
    if not _slurm_available():
        return api(False, status="unsupported", message="slurm not present")
    out, err = _slurm_rows(["sinfo", "-N", "-h",
                            "-o", "%N|%T|%c|%m|%e|%G|%f|%t|%E|%Z|%d|%w|%v|%C|%I|%O|%X|%Y|%z"],
                           timeout=60)
    if err:
        return api(False, status="backend_failure", message=err)
    nodes = []
    for line in out.splitlines():
        p = line.split("|")
        if len(p) < 2 or not p[0]:
            continue
        nodes.append({"node": p[0], "state": p[1],
                      "cpus": _int(p[2] if len(p) > 2 else ""),
                      "memory_mb": _int(p[3] if len(p) > 3 else "")})
    return api(True, {"nodes": nodes, "count": len(nodes)})


def api_slurm_jobs():
    if not _slurm_available():
        return api(False, status="unsupported", message="slurm not present")
    out, err = _slurm_rows(["squeue", "-h", "-a",
                            "-o", "%i|%u|%a|%j|%T|%M|%l|%L|%C|%P|%b|%o|%Z"],
                           timeout=60)
    if err:
        return api(False, status="backend_failure", message=err)
    jobs = []
    for line in out.splitlines():
        p = line.split("|")
        if len(p) < 14 or not p[0]:
            continue
        jobs.append({"job_id": p[0], "user": p[1], "account": p[2],
                     "name": p[3], "state": p[4], "elapsed": p[5],
                     "time_limit": p[6], "time_left": p[7],
                     "cpus": _int(p[8]), "partition": p[9],
                     "gres": p[10], "command": p[11],
                     "work_dir": p[12], "nodelist": p[13]})
    return api(True, {"jobs": jobs, "count": len(jobs)})


def api_slurm_partitions():
    if not _slurm_available():
        return api(False, status="unsupported", message="slurm not present")
    out, err = _slurm_rows(["sinfo", "-h", "-o", "%R|%a|%l|%D|%t|%c|%m|%N"],
                           timeout=60)
    if err:
        return api(False, status="backend_failure", message=err)
    parts = {}
    for line in out.splitlines():
        p = line.split("|")
        if len(p) < 6 or not p[0]:
            continue
        name = p[0]
        e = parts.setdefault(name, {"partition": name, "avail": p[1],
                                    "time_limit": p[2], "nodes": 0,
                                    "states": {}})
        e["nodes"] += _int(p[3]) or 0
        e["states"][p[4]] = e["states"].get(p[4], 0) + (_int(p[3]) or 0)
    return api(True, {"partitions": list(parts.values())})


def api_slurm_users():
    """Per-user allocation roll-up from squeue (no node telemetry yet — the
    backend merges /api/v1/utilization per node for observed usage)."""
    jobs_env = api_slurm_jobs()
    if not jobs_env["ok"]:
        return jobs_env
    by_user = {}
    for j in jobs_env["data"]["jobs"]:
        u = by_user.setdefault(j["user"], {
            "username": j["user"], "running_jobs": 0, "pending_jobs": 0,
            "other_jobs": 0, "allocated_cpus": 0})
        if j["state"] in ("RUNNING", "COMPLETING"):
            u["running_jobs"] += 1
            u["allocated_cpus"] += j["cpus"] or 0
        elif j["state"] == "PENDING":
            u["pending_jobs"] += 1
        else:
            u["other_jobs"] += 1
    return api(True, {"users": list(by_user.values()),
                      "note": "allocation-only; backend merges exporter "
                              "telemetry for utilization"})


def api_slurm_utilization():
    nodes_env = api_slurm_nodes()
    jobs_env = api_slurm_jobs()
    if not nodes_env["ok"]:
        return nodes_env
    if not jobs_env["ok"]:
        return jobs_env
    states = {}
    for n in nodes_env["data"]["nodes"]:
        states[n["state"]] = states.get(n["state"], 0) + 1
    jobs = jobs_env["data"]["jobs"]
    return api(True, {
        "node_count": nodes_env["data"]["count"],
        "node_states": states,
        "running_jobs": sum(1 for j in jobs if j["state"] == "RUNNING"),
        "pending_jobs": sum(1 for j in jobs if j["state"] == "PENDING"),
        "allocated_cpus": sum(j["cpus"] or 0 for j in jobs
                              if j["state"] in ("RUNNING", "COMPLETING")),
        "collected_at": now_iso()})


def _slurm_cluster_name():
    """Best-effort Slurm cluster name from scontrol or slurm.conf."""
    if have("scontrol"):
        rc, out, _ = run(["sh", "-c",
                          "scontrol show config 2>/dev/null | "
                          "grep -i '^ClusterName' | awk '{print $3}'"],
                         timeout=20)
        if rc == 0 and out.strip():
            return out.strip().splitlines()[0].strip()
    rc, out, _ = run(["sh", "-c",
                      "grep -rhm1 '^ClusterName' /etc/slurm/slurm.conf "
                      "/etc/slurm/slurm.conf.d/ 2>/dev/null | head -1 | "
                      "cut -d= -f2 | tr -d '[:space:]'"], timeout=10)
    if rc == 0 and out.strip():
        return out.strip()
    return ""


def api_slurm_cluster_name():
    if not _slurm_available():
        return api(False, status="unsupported", message="slurm not present")
    name = _slurm_cluster_name()
    if not name:
        return api(False, status="not_found",
                   message="Slurm cluster name not discoverable")
    return api(True, {"cluster_name": name})


_SLURM_USERNAME_RE = re.compile(r"^[a-zA-Z0-9._-]{1,64}\$?$")


def api_slurm_user_access(username):
    """Per-user Slurm accounting associations — which clusters, accounts,
    partitions and QOS a user may submit under — straight from sacctmgr.

    Answers only where slurmdbd is configured (controller/login nodes);
    everywhere else reports `unsupported` honestly rather than guessing.
    """
    username = (username or "").strip()
    if not _SLURM_USERNAME_RE.match(username):
        return api(False, status="invalid_request",
                   message="invalid username syntax")
    if not _slurm_available() or not have("sacctmgr"):
        return api(False, status="unsupported",
                   message="sacctmgr not present")
    out, err = _slurm_rows(
        ["sacctmgr", "-n", "-P", "list", "associations",
         "user=%s" % username,
         "format=cluster,account,partition,qos"], timeout=30)
    if err:
        low = err.lower()
        code = ("accounting_unavailable"
                if "accounting_storage" in low or "slurmdbd" in low
                else "backend_failure")
        return api(False, status=code, message=err)
    assocs = []
    for line in out.splitlines():
        p = line.split("|")
        if len(p) < 4 or not p[0]:
            continue
        assocs.append({"cluster": p[0], "account": p[1],
                       "partition": p[2] or None,
                       "qos": [q for q in p[3].split(",") if q] or []})
    return api(True, {"associations": assocs, "count": len(assocs)})


def api_slurm_accounting():
    if not _slurm_available() or not have("sacct"):
        return api(False, status="unsupported", message="sacct not present")
    out, err = _slurm_rows(["sacct", "-X", "-S", "now-1day", "-n", "-P",
                            "-o", "JobID,User,Account,State,Elapsed,AllocCPUS"],
                           timeout=60)
    if err:
        return api(False, status="backend_failure", message=err)
    rows = []
    for line in out.splitlines():
        p = line.split("|")
        if len(p) < 6:
            continue
        rows.append({"job_id": p[0], "user": p[1], "account": p[2],
                     "state": p[3], "elapsed": p[4],
                     "alloc_cpus": _int(p[5])})
    return api(True, {"records": rows, "count": len(rows)})


def api_slurm_drain(node, reason):
    return _slurm_node_state(node, "drain", reason)


def api_slurm_resume(node):
    return _slurm_node_state(node, "resume", "")


def _parse_scontrol_kv(text):
    """Parse `scontrol show ...` blocks into flat key/value dicts.

    Each line is a sequence of `key=value` tokens separated by spaces; values
    with unquoted spaces are not supported (the common COPS case).
    """
    out = {}
    for line in text.splitlines():
        for token in re.findall(r'([A-Za-z0-9_:/]+)=([^ ]+)', line):
            out[token[0]] = token[1]
    return out


def api_slurm_job(jobid):
    """Return `scontrol show job <jobid>` as a structured key/value record."""
    if not _slurm_available() or not have("scontrol"):
        return api(False, status="unsupported", message="slurm not present")
    rc, out, err = run(["scontrol", "show", "job", str(jobid)], timeout=30)
    if rc != 0:
        return api(False, status="backend_failure",
                   message=(err or "scontrol failed")[:200])
    parsed = _parse_scontrol_kv(out)
    if not parsed:
        return api(False, status="not_found",
                   message="job not found or unparseable")
    return api(True, {"job_id": str(jobid), "details": parsed})


def api_slurm_job_script(jobid):
    """Return the original sbatch script for a job via `scontrol write batch_script`."""
    if not _slurm_available() or not have("scontrol"):
        return api(False, status="unsupported", message="slurm not present")
    cmd = ('_cops_tmp=$(mktemp); '
           'scontrol write batch_script %s "$_cops_tmp" >/dev/null && '
           'cat "$_cops_tmp"; rm -f "$_cops_tmp"'
           % sh_quote(str(jobid)))
    rc, out, err = run(["sh", "-c", cmd], timeout=30)
    if rc != 0:
        return api(False, status="backend_failure",
                   message=(err or "scontrol failed")[:200])
    return api(True, {"job_id": str(jobid), "script": out})


def _slurm_node_state(node, action, reason):
    """Local scontrol update — runs on the Slurm management host only.
    Never called over SSH; the COPS backend authenticates and audits first."""
    if not _slurm_available():
        return api(False, status="unsupported", message="slurm not present")
    if not re.match(r"^[A-Za-z0-9._\-\[\],]{1,256}$", node or ""):
        return api(False, status="invalid_request", message="bad node name")
    if action == "drain":
        clean = re.sub(r"[\x00-\x1f`$&|;<>(){}\"'\\]", "", reason or "")
        clean = clean[:128] or "maintenance"
        argv = ["scontrol", "update", "NodeName=" + node,
                "State=DRAIN", "Reason=" + clean]
    else:
        argv = ["scontrol", "update", "NodeName=" + node, "State=UNDRAIN"]
    rc, out, err = run(argv, timeout=30)
    ok = rc == 0
    return api(ok, {"node": node, "action": action,
                    "output": (out or err).strip()},
               status="command_failed" if not ok else "",
               message=(err or out).strip() if not ok else "")


# --- authoritative Slurm identity (new — controller profile) -----------------

def _parse_scontrol_nodes(text):
    """Split `scontrol show nodes` output into per-node key/value records."""
    blocks = []
    current = []
    for line in text.splitlines():
        if line.startswith("NodeName=") and current:
            blocks.append("\n".join(current))
            current = [line]
        elif line.strip():
            current.append(line)
    if current:
        blocks.append("\n".join(current))
    nodes = []
    for block in blocks:
        kv = _parse_scontrol_kv(block)
        name = kv.get("NodeName")
        if not name:
            continue
        nodes.append({
            "node_name": name,
            "node_hostname": kv.get("NodeHostName") or None,
            "node_addr": kv.get("NodeAddr") or None,
            "state": kv.get("State") or None,
            "partitions": [p for p in (kv.get("Partitions") or "").split(",")
                           if p] or None,
            "cpus": _int(kv.get("CPUTot") or kv.get("CPUs") or ""),
            "memory_mb": _int(kv.get("RealMemory") or ""),
        })
    return nodes


def api_slurm_identity():
    """Authoritative local Slurm controller identity.

    Reported only when Slurm commands are present.  COPS treats this as the
    cluster's source of truth for cluster_name and controller identity.
    """
    if not _slurm_available():
        return api(False, status="unsupported", message="slurm not present")
    cluster = _slurm_cluster_name()
    version = ""
    out, err = _slurm_rows(["sinfo", "-h", "-o", "%V"], timeout=15)
    if not err:
        version = out.strip()
    primary = ""
    rc, out, _ = run(["sh", "-c",
                      "scontrol show config 2>/dev/null | "
                      "grep -i '^SlurmctldHost' | awk '{print $3}'"],
                     timeout=20)
    if rc == 0 and out.strip():
        primary = out.strip().splitlines()[0].strip()
    return api(True, {
        "cluster_name": cluster or None,
        "controller": primary or socket.gethostname(),
        "slurm_version": version or None,
        "collected_at": now_iso(),
    })


def api_slurm_identity_map():
    """Authoritative NodeName/NodeHostName/NodeAddr map for the cluster.

    This is the data that lets COPS correlate OS-level agents with Slurm
    nodes *without* ever transforming names.  ``scontrol show nodes`` is
    authoritative; empty fields stay null.
    """
    if not _slurm_available():
        return api(False, status="unsupported", message="slurm not present")
    out, err = _slurm_rows(["scontrol", "show", "nodes"], timeout=60)
    if err:
        return api(False, status="backend_failure", message=err)
    nodes = _parse_scontrol_nodes(out)
    return api(True, {
        "cluster_name": _slurm_cluster_name() or None,
        "controller": socket.gethostname(),
        "nodes": nodes,
        "count": len(nodes),
        "collected_at": now_iso(),
    })

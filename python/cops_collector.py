#!/usr/bin/env python3
"""COPS — Cluster Operations Platform & Services collector.

Runs from the frontend, dispatches SSH commands to the management node (IPMI)
and to cluster login nodes (SLURM), then writes normalized JSON into the
shared COPS data tree.
"""

import argparse
import json
import os
import re
import shlex
import subprocess
from datetime import datetime, timezone
from pathlib import Path

COPS_DIR = Path(os.environ.get("COPS_DATA_DIR", os.environ.get("COPS_DIR", "/etc/cops-hpc")))
NODES_DIR = COPS_DIR / "nodes"
CLUSTERS_DIR = COPS_DIR / "clusters"
SLURM_DIR = COPS_DIR / "slurm"
AGENTS_DIR = Path.home() / ".agent" / "cops-hpc"

_COPS_SSH_USER = os.environ.get("COPS_SSH_USER", os.environ.get("COPS_SSH_USER", "root"))
_COPS_SLURM_HEAD = os.environ.get("COPS_SLURM_HEAD_EXAMPLE", os.environ.get("COPS_SLURM_HEAD", "cluster-head"))
OOB_HOST = os.environ.get("COPS_MGMT", os.environ.get("COPS_OOB_HOST", "cops-mgmt"))
SLURM_USER = os.environ.get("COPS_SLURM_USER",
                            os.environ.get("COPS_SLURM_USER",
                                           f"{_COPS_SSH_USER}@{_COPS_SLURM_HEAD}"))
SSH_TIMEOUT = int(os.environ.get("COPS_SSH_TIMEOUT", "30"))


def _ssh_cmd(host, remote_cmd, timeout=SSH_TIMEOUT):
    """Return [ssh, ..., host, remote_cmd] as argument vector."""
    return [
        "ssh",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=10",
        "-o", "StrictHostKeyChecking=yes",
        host,
        remote_cmd,
    ]


def _run(argv, timeout=SSH_TIMEOUT):
    """Run command vector and return (rc, stdout, stderr)."""
    try:
        proc = subprocess.run(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout.strip(), proc.stderr.strip()
    except subprocess.TimeoutExpired:
        return -1, "", "ssh timeout"
    except Exception as e:
        return -1, "", str(e)


def collect_ipmi_node(node, bmc_ip, username, password):
    """Collect IPMI data for a single node via OOB host."""
    if not bmc_ip:
        return None
    cmd = (
        f"ipmitool -I lanplus -H {shlex.quote(bmc_ip)} "
        f"-U {shlex.quote(username)} -P {shlex.quote(password)} "
        f"chassis power status"
    )
    rc, out, err = _run(_ssh_cmd(OOB_HOST, cmd))
    ok = rc == 0 and re.search(r"Chassis Power", out, re.IGNORECASE) is not None
    data = {
        "device": node,
        "bmc_ip": bmc_ip,
        "bmc_user": username if ok else "",
        "bmc_check": "lanplus" if ok else "FAIL",
        "lanplus": "OK" if ok else "FAIL",
        "inband": "—",
        "user_fb": "—",
        "pass_fb": "—",
        "power_status": out if ok else "",
        "stderr": err if not ok else "",
        "updated_at": datetime.now(timezone.utc).isoformat(),
    }
    return data


def collect_ipmi_all(racks_csv, creds_file):
    """Read racks.csv and collect IPMI for every server/headnode."""
    import csv

    NODES_DIR.mkdir(parents=True, exist_ok=True)
    creds = {"username": "root", "password": ""}
    if Path(creds_file).exists():
        with open(creds_file) as f:
            creds.update(json.load(f))

    rows = []
    with open(racks_csv) as f:
        reader = csv.DictReader(f)
        rows = list(reader)

    for row in rows:
        kind = (row.get("kind") or "").lower()
        if kind not in ("server", "headnode"):
            continue
        node = row.get("device") or ""
        bmc_ip = row.get("bmc_ip") or ""
        if not node:
            continue
        data = collect_ipmi_node(
            node, bmc_ip, creds["username"], creds["password"]
        )
        if data is None:
            data = {
                "device": node,
                "bmc_ip": bmc_ip,
                "bmc_user": "",
                "bmc_check": "",
                "lanplus": "—",
                "inband": "—",
                "user_fb": "—",
                "pass_fb": "—",
                "updated_at": datetime.now(timezone.utc).isoformat(),
            }
        (NODES_DIR / f"{node}.json").write_text(json.dumps(data, indent=2))
        print(f"ipmi: {node} -> {data['bmc_check']}")


def collect_slurm(cluster_name="pioneer"):
    """Collect SLURM overview from the configured head user."""
    SLURM_DIR.mkdir(parents=True, exist_ok=True)
    AGENTS_DIR.mkdir(parents=True, exist_ok=True)

    commands = {
        "sinfo": "sinfo -N -o '%N|%T|%C|%O|%E'",
        "squeue": "squeue -o '%i|%u|%P|%T|%S|%R'",
        "partitions": "sinfo -o '%R|%a|%T|%C|%D'",
    }
    result = {}
    for key, cmd in commands.items():
        rc, out, err = _run(_ssh_cmd(SLURM_USER, cmd, timeout=120))
        result[key] = {
            "rc": rc,
            "out": out.splitlines() if rc == 0 else [],
            "err": err,
            "updated_at": datetime.now(timezone.utc).isoformat(),
        }

    payload = {"cluster": cluster_name, "data": result}
    out_path = SLURM_DIR / f"{cluster_name}.json"
    out_path.write_text(json.dumps(payload, indent=2))
    agent_path = AGENTS_DIR / f"slurm_{cluster_name}.json"
    agent_path.write_text(json.dumps(payload, indent=2))
    print(f"slurm: {cluster_name} -> {out_path}")


def main():
    parser = argparse.ArgumentParser(description="COPS data collector")
    parser.add_argument("--racks", default=os.environ.get("COPS_RACKS_FILE", "/opt/COPS/config/racks.csv"))
    parser.add_argument("--creds", default="/etc/cops-hpc/bmc_creds.json")
    parser.add_argument("--slurm", action="store_true", help="Collect SLURM data")
    parser.add_argument("--ipmi", action="store_true", help="Collect IPMI data")
    parser.add_argument("--cluster", default="pioneer")
    args = parser.parse_args()

    if args.ipmi or not (args.ipmi or args.slurm):
        collect_ipmi_all(args.racks, args.creds)
    if args.slurm:
        collect_slurm(args.cluster)


if __name__ == "__main__":
    main()

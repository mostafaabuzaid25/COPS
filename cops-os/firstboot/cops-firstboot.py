#!/usr/bin/env python3
"""cops-firstboot — converge the COPS OS host toward its allocation intent.

Runs on the Proxmox host after first boot. Reads the container allocation
intent (cops-os/containers/plan.py output) and ensures every mandatory
service container exists, is configured on the right bridges, has its
persistent volume, and is started. Publishes convergence state to
/var/lib/cops/firstboot-state.json — host-internal convergence truth.

Idempotent: re-runs converge; existing containers are started but never
reconfigured or recreated.
"""
import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

STATE_PATH = Path("/var/lib/cops/firstboot-state.json")
VOLUME_ROOT = Path("/var/lib/cops-volumes")


def volume_root(plan):
    # Prod puts persistent volumes on shared storage (labstore NFS) so a
    # CT set can converge on any node; lab keeps them local.
    return Path(plan.get("volume_root") or VOLUME_ROOT)
# deterministic lab addressing: 10.77.10.<ctid> on the app bridge,
# 10.77.20.<ctid> on the backend bridge (vmbr1/vmbr2 order per plan)
BRIDGE_PREFIX = {"vmbr1": "10.77.10", "vmbr2": "10.77.20", "vmbr3": "10.77.30"}


def sh(*args, check=True):
    r = subprocess.run(args, capture_output=True, text=True)
    if check and r.returncode != 0:
        raise RuntimeError(f"{' '.join(map(str, args))}: {r.stderr.strip()}")
    return r


def ct_status(ctid):
    r = sh("pct", "status", str(ctid), "--verbose", check=False)
    if r.returncode != 0 or "does not exist" in (r.stdout + r.stderr):
        return None
    return "running" if "status: running" in r.stdout else "stopped"


def write_state(services, overall):
    STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE_PATH.with_suffix(".tmp")
    tmp.write_text(json.dumps({
        "kind": "cops-os-firstboot-state",
        "state": overall,
        "updated": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "services": services,
    }, indent=2) + "\n")
    tmp.rename(STATE_PATH)


def net_args(svc):
    args = []
    for i, bridge in enumerate(sorted(svc["network"]["bridges"])):
        prefix = BRIDGE_PREFIX.get(bridge)
        ip = f"{prefix}.{svc['ctid']}/24" if prefix else "dhcp"
        gw = f",gw={prefix}.1" if prefix and i == 0 else ""
        args += [f"--net{i}", f"name=eth{i},bridge={bridge},ip={ip}{gw}"]
    return args


def converge(plan, template, storage):
    services = []
    for svc in plan["services"]:
        ctid = svc["ctid"]
        role = svc["service"]
        name = f"cops-{role}"
        optional = role == "ai"
        entry = {"ctid": ctid, "service": role, "name": name, "optional": optional}
        status = ct_status(ctid)
        if status is None:
            vol = volume_root(plan) / role
            vol.mkdir(parents=True, exist_ok=True)
            mount = next((m for m in svc["mounts"] if m["slot"] == "mp0"), None)
            res = svc["resources"]
            args = [
                "pct", "create", str(ctid), template,
                "--hostname", name, "--ostype", "debian",
                "--memory", str(res["memory_mib"]),
                "--cores", str(res["cores"]),
                "--rootfs", f"{storage}:{svc['rootfs']['size_gib']}",
                "--unprivileged", "1",
                "--features", "nesting=1",
                *net_args(svc),
            ]
            if mount:
                args += ["--mp0", f"{vol},mp={mount['path']}"]
            sh(*args)
            entry["action"] = "created"
            status = "stopped"
        if status != "running":
            sh("pct", "start", str(ctid))
            entry["action"] = entry.get("action", "") + "+started"
            status = "running"
        entry["status"] = status
        services.append(entry)
        overall = "PROVISIONING" if any(
            s["status"] != "running" and not s["optional"] for s in services
        ) else "READY"
        write_state(services, overall)
    return services


def main():
    ap = argparse.ArgumentParser(description="COPS OS first-boot converger")
    ap.add_argument("--plan", default="/etc/cops/plan.json")
    ap.add_argument("--template", default=None,
                    help="LXC template path (default: newest debian-13 in cache)")
    ap.add_argument("--storage", default="local-lvm")
    ap.add_argument("--check", action="store_true",
                    help="report state without changing anything")
    args = ap.parse_args()

    plan = json.loads(Path(args.plan).read_text())
    if plan.get("kind") != "allocation-intent":
        sys.exit("plan is not allocation-intent")

    if args.check:
        for svc in plan["services"]:
            print(f"{svc['ctid']:>4} {svc['service']:<10} {ct_status(svc['ctid']) or 'absent'}")
        return

    template = args.template
    if not template:
        cands = sorted(Path("/var/lib/vz/template/cache").glob("debian-13*"))
        if not cands:
            write_state([
                {"ctid": s["ctid"], "service": s["service"],
                 "name": f"cops-{s['service']}", "optional": s["service"] == "ai",
                 "status": "awaiting-template"}
                for s in plan["services"]
            ], "AWAITING_TEMPLATE")
            print("cops-firstboot: AWAITING_TEMPLATE — no LXC template cached; "
                  "will converge once one lands")
            return
        template = str(cands[-1])

    services = converge(plan, template, args.storage)
    failed = [s for s in services if s["status"] != "running" and not s["optional"]]
    overall = "READY" if not failed else "DEGRADED"
    write_state(services, overall)
    print(f"cops-firstboot: {overall} — {len(services)} services converged")
    sys.exit(0 if not failed else 1)


if __name__ == "__main__":
    main()

"""System telemetry collectors — moved verbatim from bin/cops-exporter.

Field names are contractual: R consumers (service_monitor.R, node_ui.R,
service_catalog.R, monitoring_service.R) read them directly.  Do not rename.
Each ``api_*`` returns the full ``{ok, data, error}`` envelope.
"""

import json
import os
import re
import socket
import time

from ..util import api, b64, have, now_iso, run, to_int

USER_RE = re.compile(r"([^\s:]+)\s+([^\s]+)\s+(\d{4}-\d{2}-\d{2})\s+"
                     r"(\d{2}:\d{2})(?:\s+\(([^)]*)\))?")


def api_health(cfg):
    return api(True, {
        "status": "ok",
        "service": "cops-agent",
        "version": cfg.version,
        "api_version": "v1",
        "profile": cfg.profile,
        "hostname": socket.gethostname(),
        "time": now_iso(),
        # compat keys — older dashboards read "service"/"version" only, but
        # keep the legacy name visible for human verification.
        "exporter_version": cfg.version,
    })


def api_snapshot(host="", node_profile="cpu"):
    """Full node record — identical payload to legacy GET / plus envelope."""
    from ..legacy import collect_node
    try:
        return api(True, collect_node(host, node_profile))
    except Exception as e:
        return api(False, status="backend_failure", message=str(e))


def api_system():
    rc, host, _ = run(["hostname"], timeout=5)
    rc, fqdn, _ = run(["hostname", "-f"], timeout=5)
    rc, osr, _ = run(["cat", "/etc/os-release"], timeout=5)
    rc, up, _ = run(["cat", "/proc/uptime"], timeout=5)
    osr_kv = {}
    for line in osr.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            osr_kv[k] = v.strip().strip('"')
    uptime_s = None
    try:
        uptime_s = float(up.split()[0])
    except Exception:
        pass
    rc, kern, _ = run(["uname", "-r"], timeout=5)
    return api(True, {"hostname": host.strip(), "fqdn": fqdn.strip(),
                      "os": osr_kv.get("PRETTY_NAME", ""),
                      "kernel": kern.strip(),
                      "uptime_seconds": uptime_s, "time": now_iso()})


def _read_proc_stat():
    stats = {}
    try:
        with open("/proc/stat") as f:
            for line in f:
                if not line.startswith("cpu"):
                    break
                parts = line.split()
                vals = [float(x) for x in parts[1:8]]
                idle = vals[3] + (vals[4] if len(vals) > 4 else 0.0)
                stats[parts[0]] = (idle, sum(vals))
    except Exception:
        pass
    return stats


def _cpu_util_delta(a, b):
    """Per-core + total CPU utilization between two /proc/stat reads.

    An invalid interval (total counter delta <= 0 — counter reset after a
    reboot, clock anomaly, or an empty second read) yields ``None`` for that
    core and for the total, never a fabricated 0%.
    """
    if not a:
        return {"per_core": []}
    out = {"per_core": []}
    for name in sorted(b, key=lambda n: (n != "cpu", n)):
        if name not in a:
            continue
        di = b[name][0] - a[name][0]
        dt = b[name][1] - a[name][1]
        pct = round(100.0 * (1.0 - di / dt), 1) if dt > 0 else None
        if name == "cpu":
            out["total"] = pct
        else:
            out["per_core"].append({"core": name, "pct": pct})
    return out


def _cpu_util_sample():
    a = _read_proc_stat()
    if not a:
        return {}
    time.sleep(0.2)
    b = _read_proc_stat()
    return _cpu_util_delta(a, b)


def _meminfo_used_pct(text):
    """Memory-used percent from /proc/meminfo text: 100*(1 - MemAvailable/MemTotal).

    Pure parser (unit-testable).  Returns ``None`` when MemTotal is missing
    or zero so callers distinguish "unreadable" from a genuine 0%.
    """
    mem = {}
    for line in text.splitlines():
        if ":" not in line:
            continue
        key, rest = line.split(":", 1)
        fields = rest.split()
        if fields and fields[0].isdigit():
            mem[key.strip()] = int(fields[0])
    total = mem.get("MemTotal", 0)
    avail = mem.get("MemAvailable", 0)
    if not total:
        return None
    return round(100.0 * (1.0 - avail / total), 1)


def _mem_used_pct():
    """Current memory-used percent from /proc/meminfo (None when unreadable)."""
    try:
        with open("/proc/meminfo") as f:
            return _meminfo_used_pct(f.read())
    except Exception:
        return None


def api_cpu():
    rc, out, _ = run(["nproc"], timeout=5)
    cores = int(out.strip()) if rc == 0 and out.strip().isdigit() else 0
    load = [None, None, None]
    try:
        with open("/proc/loadavg") as f:
            load = [float(x) for x in f.read().split()[:3]]
    except Exception:
        pass
    util = _cpu_util_sample()
    return api(True, {"cores": cores, "load1": load[0], "load5": load[1],
                      "load15": load[2],
                      "utilization_pct": util.get("total"),
                      "per_core_pct": util.get("per_core", [])})


def api_memory():
    mem = {}
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                parts = line.split(":")
                if len(parts) == 2:
                    v = parts[1].strip().split()
                    if v and v[0].isdigit():
                        mem[parts[0].strip()] = int(v[0]) * 1024
    except Exception:
        pass
    total = mem.get("MemTotal", 0)
    avail = mem.get("MemAvailable", 0)
    used = max(0, total - avail)
    return api(True, {"total_bytes": total, "available_bytes": avail,
                      "used_bytes": used,
                      "used_pct": round(100.0 * used / total, 1) if total else None,
                      "swap_total_bytes": mem.get("SwapTotal", 0),
                      "swap_free_bytes": mem.get("SwapFree", 0)})


def api_storage():
    rc, out, _ = run(["df", "-B1", "-x", "tmpfs", "-x", "devtmpfs",
                      "--output=target,size,used,avail,pcent,source"], timeout=15)
    mounts = []
    for line in out.splitlines()[1:]:
        p = line.split(None, 5)
        if len(p) < 6:
            continue
        try:
            mounts.append({"mount": p[0], "size_bytes": int(p[1]),
                           "used_bytes": int(p[2]), "avail_bytes": int(p[3]),
                           "used_pct": int(p[4].rstrip("%")), "device": p[5]})
        except (ValueError, IndexError):
            continue
    return api(True, {"mounts": mounts})


def api_network():
    ifaces = []
    base = "/sys/class/net"
    try:
        for name in sorted(os.listdir(base)):
            if name == "lo":
                continue
            e = {"name": name}
            for fname, key in (("address", "mac"), ("operstate", "state"),
                               ("speed", "speed_mbps"), ("mtu", "mtu")):
                try:
                    with open(os.path.join(base, name, fname)) as fh:
                        v = fh.read().strip()
                    e[key] = int(v) if v.lstrip("-").isdigit() else v
                except Exception:
                    e[key] = None
            ifaces.append(e)
    except Exception:
        pass
    rc, out, _ = run(["ip", "-j", "address"], timeout=10)
    if rc == 0 and out.strip():
        try:
            for link in json.loads(out):
                addrs = ["%s/%s" % (a.get("local"), a.get("prefixlen"))
                         for a in link.get("addr_info", []) if a.get("local")]
                for e in ifaces:
                    if e["name"] == link.get("ifname"):
                        e["addresses"] = addrs
        except Exception:
            pass
    return api(True, {"interfaces": ifaces})


def api_gpu():
    if not have("nvidia-smi"):
        return api(True, {"gpus": [], "note": "nvidia-smi not present"})
    fields = ("index,name,uuid,pci.bus_id,driver_version,temperature.gpu,"
              "utilization.gpu,utilization.memory,memory.total,memory.used,"
              "power.draw,power.limit,fan.speed,pstate")
    rc, out, err = run(["nvidia-smi", "--query-gpu=" + fields,
                        "--format=csv,noheader,nounits"], timeout=20)
    if rc != 0:
        return api(False, status="command_failed",
                   message=err.strip() or "nvidia-smi failed")

    def num(x):
        try:
            return float(x)
        except (ValueError, TypeError):
            return None

    gpus = []
    for line in out.splitlines():
        p = [x.strip() for x in line.split(",")]
        if len(p) < 14:
            continue
        gpus.append({
            "index": int(p[0]) if p[0].isdigit() else None, "name": p[1],
            "uuid": p[2], "pci_bus_id": p[3], "driver": p[4],
            "temperature_c": num(p[5]), "utilization_pct": num(p[6]),
            "memory_utilization_pct": num(p[7]),
            "memory_total_mb": num(p[8]), "memory_used_mb": num(p[9]),
            "power_w": num(p[10]), "power_limit_w": num(p[11]),
            "fan_pct": num(p[12]), "pstate": p[13]})
    return api(True, {"gpus": gpus})


def api_services(names=None):
    """Service list, or per-unit detail when `names` filters the set."""
    if not have("systemctl"):
        return api(False, status="unsupported", message="systemd not present")
    if names:
        services = []
        for name in names:
            detail = api_service_detail(name)
            if detail["ok"]:
                services.append(detail["data"])
            else:
                # Honest "not found": emit a record with the not-found load
                # state so the monitor normalizes NOT_INSTALLED.
                services.append({"name": name, "found": False,
                                 "load_state": "not-found",
                                 "active_state": "inactive",
                                 "sub_state": "dead", "enabled": False,
                                 "failed": False})
        return api(True, {"services": services, "count": len(services)})
    rc, out, err = run(["systemctl", "list-units", "--type=service", "--all",
                        "--no-pager", "--no-legend", "--plain",
                        "--output=json"], timeout=30)
    services = []
    if rc == 0 and out.strip().startswith("["):
        try:
            for u in json.loads(out):
                services.append({
                    "name": u.get("unit", ""), "load_state": u.get("load", ""),
                    "active_state": u.get("active", ""),
                    "sub_state": u.get("sub", ""),
                    "description": u.get("description", ""),
                    "failed": u.get("active") == "failed"})
        except Exception:
            pass
    if not services:
        rc, out, _ = run(["systemctl", "list-units", "--type=service", "--all",
                          "--no-pager", "--no-legend", "--plain"], timeout=30)
        for line in out.splitlines():
            p = line.split(None, 4)
            if len(p) >= 4 and p[0].endswith(".service"):
                services.append({"name": p[0], "load_state": p[1],
                                 "active_state": p[2], "sub_state": p[3],
                                 "description": p[4] if len(p) > 4 else "",
                                 "failed": p[2] == "failed"})
    return api(True, {"services": services, "count": len(services)})


def api_service_detail(name):
    if not re.match(r"^[A-Za-z0-9_.@-]{1,128}(\.service)?$", name):
        return api(False, status="invalid_request", message="bad service name")
    if not name.endswith(".service"):
        name += ".service"
    rc, out, err = run(["systemctl", "show", name, "--no-pager",
                        "-p", "LoadState,ActiveState,SubState,UnitFileState,"
                              "Result,NRestarts,ExecMainPID,"
                              "ActiveEnterTimestamp"],
                       timeout=15)
    if rc != 0:
        return api(False, status="not_found",
                   message=err.strip() or "service not found")
    kv = {}
    for line in out.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            kv[k] = v
    return api(True, {
        "name": name, "found": kv.get("LoadState") != "not-found",
        "load_state": kv.get("LoadState", ""),
        "active_state": kv.get("ActiveState", ""),
        "sub_state": kv.get("SubState", ""),
        "unit_file_state": kv.get("UnitFileState", ""),
        "result": kv.get("Result", ""),
        "enabled": kv.get("UnitFileState") in ("enabled", "enabled-runtime"),
        "failed": kv.get("ActiveState") == "failed",
        "restart_count": int(kv.get("NRestarts") or 0),
        "main_pid": int(kv.get("ExecMainPID") or 0),
        "active_since": kv.get("ActiveEnterTimestamp", "")})


def _proc_table():
    """One record per process: user,uid,pid,ppid,pcpu,pmem,rss,etimes,comm.
    Deliberately excludes argv — command lines can carry secrets."""
    rc, out, _ = run(["ps", "-eo", "user=,uid=,pid=,ppid=,pcpu=,pmem=,rss=,"
                      "etimes=,comm=", "--sort=-pcpu"], timeout=20)
    procs = []
    if rc != 0:
        return procs
    for line in out.splitlines():
        p = line.split()
        if len(p) < 9:
            continue
        try:
            procs.append({"user": p[0], "uid": int(p[1]), "pid": int(p[2]),
                          "ppid": int(p[3]), "cpu_pct": float(p[4]),
                          "mem_pct": float(p[5]), "rss_bytes": int(p[6]) * 1024,
                          "elapsed_s": int(p[7]), "comm": p[8]})
        except (ValueError, IndexError):
            continue
    return procs


def api_processes():
    return api(True, {"processes": _proc_table()})


def api_users():
    """Per-user aggregate of the local process table."""
    by_user = {}
    for p in _proc_table():
        u = by_user.setdefault(p["user"], {
            "username": p["user"], "uid": p["uid"], "processes": 0,
            "cpu_pct": 0.0, "rss_bytes": 0})
        u["processes"] += 1
        u["cpu_pct"] += p["cpu_pct"]
        u["rss_bytes"] += p["rss_bytes"]
    users = list(by_user.values())
    for u in users:
        u["cpu_pct"] = round(u["cpu_pct"], 1)
    users.sort(key=lambda x: -x["cpu_pct"])
    return api(True, {"users": users})


def api_utilization():
    cpu = api_cpu()["data"] or {}
    mem = api_memory()["data"] or {}
    gpu = api_gpu()["data"] or {"gpus": []}
    gutil = [g["utilization_pct"] for g in gpu["gpus"]
             if g.get("utilization_pct") is not None]
    gmem = [g["memory_utilization_pct"] for g in gpu["gpus"]
            if g.get("memory_utilization_pct") is not None]
    return api(True, {
        "cpu_utilization_pct": cpu.get("utilization_pct"),
        "load1": cpu.get("load1"),
        "memory_used_pct": mem.get("used_pct"),
        "gpu_count": len(gpu["gpus"]),
        "gpu_utilization_pct": round(sum(gutil) / len(gutil), 1) if gutil else None,
        "gpu_memory_utilization_pct": round(sum(gmem) / len(gmem), 1) if gmem else None,
        "collected_at": now_iso()})


def api_inventory():
    dmi = {}
    for f in ("sys_vendor", "product_name", "product_serial",
              "bios_version", "board_name", "board_serial"):
        try:
            with open("/sys/class/dmi/id/" + f) as fh:
                dmi[f] = fh.read().strip()
        except Exception:
            dmi[f] = ""
    cpu = api_cpu()["data"] or {}
    mem = api_memory()["data"] or {}
    gpu = api_gpu()["data"] or {"gpus": []}
    net = api_network()["data"] or {"interfaces": []}
    return api(True, {
        "dmi": dmi, "cpu_cores": cpu.get("cores"),
        "memory_total_bytes": mem.get("total_bytes"),
        "gpu_count": len(gpu["gpus"]),
        "gpu_models": sorted({g["name"] for g in gpu["gpus"] if g.get("name")}),
        "interface_count": len(net["interfaces"])})


def api_policy_violations(cfg):
    """Detect heavy non-system workloads on protected head/login nodes.

    Detection only — never kills or throttles anything.  Returns findings for
    the COPS backend to turn into incidents/notifications.
    """
    protected = cfg.protected or cfg.collector_enabled("user_activity")
    if not protected:
        return api(True, {"protected": False, "violations": [],
                          "note": "host not marked protected"})
    findings = []
    for p in _proc_table():
        if p["user"] in cfg.system_users or p["uid"] < 1000:
            continue
        if p["elapsed_s"] < cfg.head_min_sec:
            continue
        reasons = []
        if p["cpu_pct"] >= cfg.head_cpu_pct:
            reasons.append("cpu")
        if p["rss_bytes"] >= cfg.head_mem_gb * (1024 ** 3):
            reasons.append("memory")
        if not reasons:
            continue
        findings.append({
            "type": "head_node_heavy_workload",
            "severity": "critical",
            "node": socket.gethostname(),
            "username": p["user"], "uid": p["uid"], "pid": p["pid"],
            "process": p["comm"],  # comm only — argv may carry secrets
            "cpu_pct": p["cpu_pct"],
            "memory_bytes": p["rss_bytes"],
            "duration_seconds": p["elapsed_s"],
            "reasons": reasons,
            "detected_at": now_iso()})
    return api(True, {"protected": True, "violations": findings,
                      "thresholds": {
                          "cpu_pct": cfg.head_cpu_pct,
                          "memory_gb": cfg.head_mem_gb,
                          "min_age_s": cfg.head_min_sec}})


def api_sel():
    """Read-only in-band SEL dump — same output as the legacy pdsh command."""
    from ..legacy import SEL_COLLECT_SCRIPT
    if not have("ipmitool"):
        return api(False, status="unsupported",
                   message="ipmitool not present")
    rc, out, _ = run(["/bin/sh", "-c", SEL_COLLECT_SCRIPT], timeout=60)
    return api(True, {"raw": out, "rc": rc})


def api_sel_clear():
    """Token-gated in-band SEL clear with asynchronous-erase verification."""
    from ..legacy import SEL_CLEAR_SCRIPT
    if not have("ipmitool"):
        return api(False, status="unsupported",
                   message="ipmitool not present")
    rc, out, err = run(["/bin/sh", "-c", SEL_CLEAR_SCRIPT], timeout=90)
    ok = rc == 0
    return api(ok, {"raw": out, "rc": rc},
               status="command_failed" if not ok else "",
               message="" if ok else (err.strip() or "SEL clear failed"))

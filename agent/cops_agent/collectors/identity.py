"""Agent identity discovery collector.

Produces the ``GET /api/v1/agent/identity`` payload.  Everything here is
*discovered local fact* — the agent reports what it can prove and leaves
unknown fields null.  It never invents names and never decides which of its
interfaces is reachable from the COPS management host; that verification is
the management side's job (Identity Resolver).

Privacy: the raw machine-id never leaves the node — only its SHA-256 hash.
SSH host *public* key fingerprints are reported; private keys are never read.
"""

import glob
import hashlib
import json
import os
import re
import socket
import uuid

from ..util import have, now_iso, read_text, run, to_int


def _sha256_file(path):
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read().strip()).hexdigest()
    except OSError:
        return None


def _machine_id_hash():
    for path in ("/etc/machine-id", "/var/lib/dbus/machine-id"):
        h = _sha256_file(path)
        if h:
            return "sha256:" + h
    return None


def _dmi(field):
    v = read_text("/sys/class/dmi/id/" + field).strip()
    return v or None


def _updater_available(cfg):
    """Real updater liveness for capability reporting — the heartbeat
    must advertise agent.update only when cops-updater is actually
    answering on loopback."""
    try:
        from ..updater import updater_available
        return updater_available(cfg)
    except Exception:
        return False


def _agent_id(cfg):
    """Stable agent identity.

    Persisted at enrollment/first-run; falls back to a deterministic value
    derived from the machine-id hash when no state dir is writable so the
    agent still has *some* stable identity for correlation.
    """
    for path in (cfg.agent_id_file,):
        try:
            v = read_text(path).strip()
            if re.match(r"^agent-[0-9a-f]{8,64}$", v):
                return v
        except OSError:
            pass
    mid = _machine_id_hash()
    if mid:
        return "agent-" + mid.split(":", 1)[1][:12]
    try:
        os.makedirs(os.path.dirname(cfg.agent_id_file), exist_ok=True)
        new_id = "agent-" + uuid.uuid4().hex[:12]
        with open(cfg.agent_id_file, "w", encoding="utf-8") as f:
            f.write(new_id + "\n")
        os.chmod(cfg.agent_id_file, 0o600)
        return new_id
    except OSError:
        return "agent-unknown"


def _os_identity():
    hostname = socket.gethostname()
    rc, short, _ = run(["hostname", "-s"], timeout=5)
    if short.strip():
        hostname = short.strip()
    fqdn = ""
    rc, out, _ = run(["hostname", "-f"], timeout=5)
    if rc == 0 and out.strip():
        fqdn = out.strip()
    if not fqdn:
        try:
            fqdn = socket.getfqdn()
        except Exception:
            fqdn = ""
    kernel = ""
    rc, out, _ = run(["uname", "-r"], timeout=5)
    if rc == 0:
        kernel = out.strip()
    osr = {}
    for line in read_text("/etc/os-release").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            osr[k] = v.strip().strip('"')
    return {
        "hostname": hostname or None,
        "fqdn": fqdn or None,
        "kernel": kernel or None,
        "os_id": osr.get("ID"),
        "os_name": osr.get("PRETTY_NAME"),
        "os_version_id": osr.get("VERSION_ID"),
    }


def _network_identity():
    interfaces = []
    base = "/sys/class/net"
    try:
        names = sorted(os.listdir(base))
    except OSError:
        names = []
    addr_map = {}
    rc, out, _ = run(["ip", "-j", "address"], timeout=10)
    if rc == 0 and out.strip():
        try:
            for link in json.loads(out):
                addrs = []
                for a in link.get("addr_info", []):
                    if a.get("family") in ("inet", "inet6") and a.get("local"):
                        addrs.append({"address": a.get("local"),
                                      "prefixlen": a.get("prefixlen"),
                                      "scope": a.get("scope"),
                                      "family": a.get("family")})
                addr_map[link.get("ifname")] = addrs
        except (ValueError, AttributeError):
            pass
    for name in names:
        if name == "lo":
            continue
        p = os.path.join(base, name)

        def rf(f):
            return read_text(os.path.join(p, f)).strip()

        link = rf("operstate")
        interfaces.append({
            "name": name,
            "mac": rf("address") or None,
            "mtu": to_int(rf("mtu")),
            "speed_mbps": to_int(rf("speed")),
            "link": link.lower() in ("up", "unknown") if link else None,
            "state": link or None,
            "addresses": addr_map.get(name, []),
        })
    routes = []
    rc, out, _ = run(["ip", "-j", "route", "show", "default"], timeout=10)
    if rc == 0 and out.strip():
        try:
            for r in json.loads(out):
                routes.append({"via": r.get("gateway"), "dev": r.get("dev")})
        except (ValueError, AttributeError):
            pass
    return {"interfaces": interfaces, "default_routes": routes}


def _ssh_host_key_fingerprints():
    """Public host-key fingerprints only — private keys are never opened."""
    keys = []
    for pub in sorted(glob.glob("/etc/ssh/ssh_host_*_key.pub")):
        rc, out, _ = run(["ssh-keygen", "-lf", pub], timeout=10)
        if rc != 0 or not out.strip():
            # Fallback: derive type from filename, fingerprint unavailable.
            m = re.search(r"ssh_host_(\w+)_key\.pub$", pub)
            keys.append({"type": m.group(1) if m else None,
                         "fingerprint": None, "file": os.path.basename(pub)})
            continue
        # ssh-keygen -lf output: "<bits> <FINGERPRINT> <comment> (<TYPE>)"
        parts = out.split()
        fp = parts[1] if len(parts) > 1 else None
        m = re.search(r"\(([^)]+)\)\s*$", out)
        keys.append({"type": (m.group(1) if m else None) or
                     (re.search(r"ssh_host_(\w+)_key\.pub$", pub) or
                      [None, None])[1],
                     "fingerprint": fp, "file": os.path.basename(pub)})
    return keys


def _ssh_discovery():
    enabled = False
    port = None
    if have("systemctl"):
        for unit in ("sshd.service", "sshd.socket", "ssh.service"):
            rc, out, _ = run(["systemctl", "is-active", unit], timeout=8)
            if rc == 0 and out.strip() == "active":
                enabled = True
                break
    if not enabled and have("sshd"):
        enabled = os.path.isfile("/etc/ssh/sshd_config")
    # Discover the listening port — sshd_config first, then ss fallback.
    for cfg in ("/etc/ssh/sshd_config",):
        for line in read_text(cfg).splitlines():
            line = line.strip()
            if line[:1] == "#":
                continue
            m = re.match(r"(?i)^port\s+(\d+)\s*$", line)
            if m:
                port = int(m.group(1))
                break
    if port is None and have("ss"):
        rc, out, _ = run(["sh", "-c",
                          "ss -lnt 2>/dev/null | awk 'NR>1 {print $4}' | "
                          "grep -oE '[0-9]+$' | sort -u | grep -x '22\\|[0-9]*'"],
                         timeout=10)
        for cand in out.split():
            if cand == "22":
                port = 22
                break
    if port is None and enabled:
        port = 22

    # Candidate endpoints the management host *may* be able to reach.  The
    # agent does not select — COPS validates reachability and persists the
    # verified choice as ssh_host.
    candidates = []
    fqdn = _os_identity()["fqdn"]
    if fqdn:
        candidates.append(fqdn)
    rc, out, _ = run(["hostname", "-I"], timeout=5)
    if rc == 0:
        for tok in out.split():
            if re.match(r"^\d+\.\d+\.\d+\.\d+$", tok):
                candidates.append(tok)
    seen = set()
    candidates = [c for c in candidates
                  if not (c in seen or seen.add(c))]
    return {
        "enabled": enabled,
        "port": port,
        "candidates": candidates,
        "host_keys": _ssh_host_key_fingerprints(),
    }


def _slurm_local_identity():
    """This node's own Slurm identity, discovered locally.

    Compute nodes typically cannot query the controller, so evidence order:
    ``slurmd -C`` (authoritative NodeName) -> slurm.conf NodeName matching
    hostname/addr -> detected-only.
    """
    detected = False
    node_name = None
    cluster_name = None
    if have("slurmd"):
        detected = True
        rc, out, _ = run(["slurmd", "-C"], timeout=15)
        if rc == 0:
            m = re.search(r"NodeName=([^\s]+)", out)
            if m:
                node_name = m.group(1)
    conf_paths = ["/etc/slurm/slurm.conf"] + glob.glob("/etc/slurm/*.conf")
    host = _os_identity()["hostname"] or ""
    for cfg_path in conf_paths:
        text = read_text(cfg_path)
        if not text:
            continue
        detected = True
        m = re.search(r"(?im)^\s*ClusterName\s*=\s*(\S+)", text)
        if m and not cluster_name:
            cluster_name = m.group(1)
        if node_name:
            continue
        for m in re.finditer(
                r"(?im)^\s*NodeName\s*=\s*([^\s#]+)([^\n]*)", text):
            rest = m.group(2)
            hn = re.search(r"NodeHostname\s*=\s*([^\s#]+)", rest)
            addr = re.search(r"NodeAddr\s*=\s*([^\s#]+)", rest)
            names = {m.group(1)}
            if hn:
                names.add(hn.group(1))
            if host and host in names:
                node_name = m.group(1)
                break
    if have("scontrol") and not cluster_name:
        from .slurm import _slurm_cluster_name
        cluster_name = _slurm_cluster_name() or None
    return {
        "detected": detected,
        "cluster_name": cluster_name,
        "node_name": node_name,
    }


def _virtualization():
    """Virtualization DISCOVERY record (pipeline B) — independent of the
    operational profile.

    `kind` distinguishes confirmed operation from capability:
      guest    — this node IS a VM (systemd-detect-virt / DMI marks)
      host     — a hypervisor provably runs here (libvirtd/virtqemud
                 active, or VM definitions exist under /etc/libvirt)
      physical — bare metal, no guest marks, no running hypervisor
      unknown  — detection evidence is unavailable

    Capability is reported separately (`hv_capable`) — CPU virt
    extensions or installed tools alone NEVER mark a node a host.
    `guests` lists libvirt domain names on confirmed hosts so the
    management side can correlate VM->host without a live call.
    """
    vtype = ""
    if have("systemd-detect-virt"):
        rc, out, _ = run(["systemd-detect-virt"], timeout=5)
        if rc == 0:
            vtype = out.strip() or "baremetal"
        elif rc == 1:
            vtype = "none"
    if vtype in ("", "none"):
        vtype = "baremetal" if vtype == "none" else vtype
    is_guest = bool(vtype) and vtype != "baremetal"
    guest_uuid = _dmi("product_uuid") if is_guest else None

    # Host facts — CONFIRMED operation only (daemon running or VM
    # definitions on disk); capability lives on hv_capable.
    libvirtd = virtqemud = False
    for unit in ("libvirtd", "virtqemud"):
        rc, out, _ = run(["systemctl", "is-active", unit], timeout=5)
        if rc == 0 and out.strip() in ("active", "activating"):
            if unit == "libvirtd":
                libvirtd = True
            else:
                virtqemud = True
    vm_definitions = 0
    qdir = "/etc/libvirt/qemu"
    try:
        vm_definitions = len(
            [n for n in os.listdir(qdir) if n.endswith(".xml")])
    except OSError:
        pass
    hv_capable = have("virsh") or os.path.isdir("/etc/libvirt")
    is_host = libvirtd or virtqemud or (hv_capable and vm_definitions > 0)
    guests = []
    if is_host and have("virsh"):
        rc, out, _ = run(["virsh", "list", "--all", "--name"], timeout=20)
        if rc == 0:
            guests = [n.strip() for n in out.splitlines() if n.strip()]

    if is_guest:
        kind = "guest"
    elif is_host:
        kind = "host"
    elif vtype == "baremetal":
        kind = "physical"
    else:
        kind = "unknown"
    return {
        "type": vtype or "unknown",
        "kind": kind,
        "guest_uuid": guest_uuid,
        "is_guest": is_guest,
        "hv_capable": hv_capable,
        "hv_active": bool(is_host),
        "libvirtd_active": libvirtd,
        "virtqemud_active": virtqemud,
        "vm_definitions": vm_definitions,
        "guests": guests,
    }


def collect_identity(cfg):
    """Full ``/api/v1/agent/identity`` payload."""
    net = _network_identity()
    ssh = _ssh_discovery()
    slurm = _slurm_local_identity()
    virt = _virtualization()
    routes = {}
    fqdn = (_os_identity()["fqdn"] or
            _os_identity()["hostname"] or "")
    if fqdn:
        routes["agent"] = "%s:%d" % (fqdn, cfg.port)
        if ssh.get("port"):
            routes["ssh"] = "%s:%d" % (fqdn, ssh["port"])
    if slurm.get("node_name"):
        routes["slurm"] = slurm["node_name"]
    return {
        "agent_id": _agent_id(cfg),
        "asset": {
            "machine_id_hash": _machine_id_hash(),
            "product_uuid": _dmi("product_uuid"),
            "serial": _dmi("product_serial") or _dmi("chassis_serial"),
            "board_serial": _dmi("board_serial"),
            "vendor": _dmi("sys_vendor"),
            "product": _dmi("product_name"),
        },
        "os": _os_identity(),
        "network": net,
        "ssh": ssh,
        "slurm": slurm,
        "virtualization": virt,
        "routes": routes,
        "agent": {
            "version": cfg.version,
            "api_version": "v1",
            "schema_version": "1",
            "profile": cfg.profile,
            "capabilities": cfg.capabilities(
                updater_available=_updater_available(cfg)),
        },
        "collected_at": now_iso(),
    }

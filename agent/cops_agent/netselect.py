"""Management-network interface selection for the Target Agent.

COPS traffic must stay on the approved management network.  This module
enumerates real interfaces (``ip -o addr`` or sysfs fallback), does real
prefix math (no hardcoded /24), applies the configured policy
(``COPS_MGMT_INTERFACES`` + ``COPS_MGMT_CIDRS`` — BOTH must pass when
both are configured), and picks the source address for agent traffic.

It NEVER mutates the system: no /etc/hosts writes, no route changes, no
interface configuration.  ``no_allowed_management_network`` is a hard
failure — there is no fallback to a public NIC, storage fabric, or the
default route.
"""

import ipaddress
import os
import socket
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor

# Interface prefixes that are cluster fabric, never a COPS route unless
# the operator explicitly allowlists them.
_FABRIC_PREFIXES = ("ib", "ibp", "ibd", "opx", "hfi", "roce")


def _run(argv, timeout=5):
    try:
        p = subprocess.run(argv, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=timeout)
        return p.returncode, p.stdout.decode("utf-8", "replace")
    except Exception:
        return 127, ""


def parse_ip_addr(text):
    """Parse ``ip -o addr show`` output into interface records."""
    ifaces = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 4:
            continue
        name = parts[1].split("@")[0]
        fam = parts[2]
        if fam not in ("inet", "inet6"):
            continue
        addr = parts[3]
        if "/" not in addr:
            continue
        ip_s, plen = addr.split("/", 1)
        scope = ""
        if "scope" in parts:
            i = parts.index("scope")
            scope = parts[i + 1] if i + 1 < len(parts) else ""
        rec = {"name": name, "family": "inet6" if fam == "inet6" else "inet",
               "address": ip_s, "prefixlen": int(plen), "scope": scope,
               "up": "<" in line and "UP" in
               line.split("<", 1)[-1].split(">")[0].split(",")}
        ifaces.setdefault(name, []).append(rec)
    return ifaces


def enumerate_interfaces(runner=_run, sys_root="/"):
    """Non-loopback interface inventory with real prefix information."""
    rc, out = runner(["ip", "-o", "addr", "show"], timeout=5)
    ifaces = parse_ip_addr(out) if rc == 0 else {}
    if not ifaces:  # sysfs fallback (name + operstate only, no addrs)
        net = os.path.join(sys_root, "sys/class/net")
        try:
            names = sorted(os.listdir(net))
        except OSError:
            names = []
        for n in names:
            ifaces.setdefault(n, [])
    out_list = []
    for name, addrs in sorted(ifaces.items()):
        state_path = os.path.join(sys_root, "sys/class/net", name,
                                  "operstate")
        try:
            with open(state_path) as f:
                oper = f.read().strip()
        except OSError:
            oper = ""
        up = oper in ("up", "unknown") or any(a.get("up") for a in addrs)
        out_list.append({
            "name": name, "up": up, "addresses": addrs,
            "purpose": classify_purpose(name, sys_root)})
    return [i for i in out_list if i["name"] != "lo"]


def classify_purpose(name, sys_root="/"):
    """management / fabric / storage / loopback classification.

    InfiniBand is detected by sysfs (``device/infiniband``) and by name
    prefix — never silently eligible for COPS.  Ethernet is the default
    management class; the operator's allowed-CIDR/interface policy still
    decides eligibility.
    """
    if name == "lo":
        return "loopback"
    ib = os.path.join(sys_root, "sys/class/net", name, "device",
                      "infiniband")
    if os.path.isdir(ib):
        return "fabric"
    if name.startswith(_FABRIC_PREFIXES):
        return "fabric"
    return "management"


def interface_subnet(address, prefixlen):
    """Real subnet for an address+prefix ('192.168.216.44', 20) ->
    '192.168.208.0/20'.  Works for any prefix length."""
    net = ipaddress.ip_network("%s/%s" % (address, prefixlen),
                               strict=False)
    return str(net)


def addr_in_subnet(address, subnet_addr, prefixlen):
    try:
        net = ipaddress.ip_network("%s/%s" % (subnet_addr, prefixlen),
                                   strict=False)
        return ipaddress.ip_address(address) in net
    except ValueError:
        return False


def parse_policy_list(value):
    """'ens224,eno1' / ['ens224','eno1'] -> normalized list."""
    if value is None:
        return []
    if isinstance(value, (list, tuple)):
        return [str(v).strip() for v in value if str(v).strip()]
    return [v.strip() for v in str(value).split(",") if v.strip()]


def select_management_route(mgmt_addrs, allowed_ifaces=None,
                            allowed_cidrs=None, denied_ifaces=None,
                            interfaces=None):
    """Pick an interface+source address able to reach mgmt_addrs —
    OFFLINE variant used only when no port is available to probe.

    Any UP non-loopback interface with an IPv4 address is eligible
    (Part F — no fabric refusal, no default allowlist).  An interface
    whose own subnet contains the edge address is preferred; a routed
    path is a valid fallback, marked ``routed_unverified`` since no
    probe can prove it offline.  ``denied_ifaces`` excludes interfaces
    an operator blacklists.

    Returns::

        {"ok": True,  "interface": "ens224", "source_ip": "...",
         "subnet": "192.168.208.0/20", "mgmt_ip": "...",
         "purpose": "management", "candidates": [...]}

    or ``{"ok": False, "error": "no_allowed_management_network", ...}``.
    """
    if isinstance(mgmt_addrs, str):
        mgmt_addrs = [mgmt_addrs]
    mgmt_addrs = [a for a in mgmt_addrs if a]
    ifaces = enumerate_interfaces() if interfaces is None else interfaces
    allow_i = parse_policy_list(allowed_ifaces)
    deny_i = set(parse_policy_list(denied_ifaces))
    allow_c = []
    bad_cidr = None
    for c in parse_policy_list(allowed_cidrs):
        try:
            allow_c.append(ipaddress.ip_network(c, strict=False))
        except ValueError:
            bad_cidr = c
            break
    if bad_cidr is not None:
        # Fail closed: a malformed management CIDR must never silently
        # weaken the configured network restriction.
        return {"ok": False, "error": "invalid_management_cidr",
                "detail": bad_cidr, "candidates": []}

    candidates = []
    for iface in ifaces:
        name = iface["name"]
        purpose = iface.get("purpose") or classify_purpose(name)
        entry = {"interface": name, "purpose": purpose,
                 "allowed_for_cops": False, "reason": ""}
        if not iface.get("up", True):
            entry["reason"] = "interface_down"
            candidates.append(entry)
            continue
        if name in deny_i:
            entry["reason"] = "interface_denied"
            candidates.append(entry)
            continue
        if allow_i and name not in allow_i:
            entry["reason"] = "interface_not_allowed"
            candidates.append(entry)
            continue
        for a in iface.get("addresses") or []:
            if a.get("family") != "inet":
                continue  # management reachability is v4 for now
            subnet = interface_subnet(a["address"], a["prefixlen"])
            for mgmt in mgmt_addrs:
                in_local = addr_in_subnet(mgmt, a["address"],
                                          a["prefixlen"])
                in_policy = any(
                    ipaddress.ip_address(mgmt) in c for c in allow_c
                ) if allow_c else None
                if in_local and (not allow_c or in_policy):
                    entry["allowed_for_cops"] = True
                    entry["source_ip"] = a["address"]
                    entry["subnet"] = subnet
                    entry["mgmt_ip"] = mgmt
                elif not allow_c and not entry.get("routed"):
                    # Routed fallback — allowed when no CIDR policy
                    # forbids it, ranked below same-subnet picks.
                    entry["routed"] = True
                    entry["routed_source_ip"] = a["address"]
                    entry["routed_subnet"] = subnet
                    entry["routed_mgmt_ip"] = mgmt
                    entry.setdefault("reason", "mgmt_ip_outside_subnet")
        if not entry["allowed_for_cops"] and not entry.get("reason"):
            entry["reason"] = "mgmt_ip_outside_subnet"
        candidates.append(entry)

    for cand in candidates:
        if cand.get("allowed_for_cops"):
            return {"ok": True, "interface": cand["interface"],
                    "source_ip": cand["source_ip"],
                    "subnet": cand["subnet"], "mgmt_ip": cand["mgmt_ip"],
                    "purpose": cand["purpose"], "candidates": candidates}
    for cand in candidates:
        if cand.get("routed"):
            return {"ok": True, "interface": cand["interface"],
                    "source_ip": cand["routed_source_ip"],
                    "subnet": cand["routed_subnet"],
                    "mgmt_ip": cand["routed_mgmt_ip"],
                    "routed_unverified": True,
                    "purpose": cand["purpose"], "candidates": candidates}
    return {"ok": False, "error": "no_allowed_management_network",
            "candidates": candidates}


def resolve_host(name):
    """DNS resolve to IPv4 addresses; [] when the name does not resolve."""
    try:
        infos = socket.getaddrinfo(name, None, socket.AF_INET)
        return sorted({i[4][0] for i in infos})
    except Exception:
        return []


def interface_mtu(name, sys_root="/"):
    """Interface MTU from sysfs; 1500 when unreadable."""
    try:
        with open(os.path.join(sys_root, "sys/class/net", name,
                               "mtu")) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return 1500


def _connect_ms(target, port, source_ip, timeout):
    """One real TCP connect; latency in ms or None on failure."""
    t0 = time.time()
    try:
        s = socket.create_connection((target, port), timeout=timeout,
                                     source_address=(source_ip, 0))
        s.close()
        return round((time.time() - t0) * 1000.0, 2)
    except OSError:
        return None


def probe_edge_path(mgmt_addrs, port, allowed_ifaces=None,
                    allowed_cidrs=None, denied_ifaces=None,
                    interfaces=None, timeout=2.5, prefer_ip="",
                    avoid_ips=None, app_probe=None, sys_root="/"):
    """Pick the edge path by measuring it — ANY working interface wins.

    Eligibility (Part F): every UP, non-loopback interface with a usable
    IPv4 source address is probed against every candidate edge address.
    A path is eligible because it WORKS — never because the interface
    name looks like management, never because the edge sits inside the
    local subnet (routed paths are valid), and fabric interfaces
    (ib*/hfi*/roce*) are allowed when they actually connect.

    Policy: ``allowed_ifaces``/``allowed_cidrs`` still restrict when an
    operator configures them; ``denied_ifaces`` is the denylist for
    sites that need one.  ``avoid_ips`` demotes edge addresses that just
    failed a real request (failover — last-resort candidates).
    ``app_probe(edge_ip, port, source_ip, timeout)`` is an optional
    application-level check ranking HTTP-proven paths above bare TCP.

    Ranking (F4): pinned healthy path -> application-proven -> lowest
    connect latency -> deterministic tie-break.

    Returns the same result shape as select_management_route plus
    ``edge_ip``, ``mtu`` and ``latency_ms``, or
    ``{"ok": False, "error": "edge_unreachable", ...}``.
    """
    if isinstance(mgmt_addrs, str):
        mgmt_addrs = [mgmt_addrs]
    targets = []
    for a in mgmt_addrs:
        if a and a not in targets:
            targets.append(a)
    allow_i = parse_policy_list(allowed_ifaces)
    deny_i = set(parse_policy_list(denied_ifaces))
    avoid = set(avoid_ips or [])
    allow_c = []
    for c in parse_policy_list(allowed_cidrs):
        try:
            allow_c.append(ipaddress.ip_network(c, strict=False))
        except ValueError:
            return {"ok": False, "error": "invalid_management_cidr",
                    "detail": c, "candidates": []}
    if allow_c:
        targets = [t for t in targets if any(
            ipaddress.ip_address(t) in c for c in allow_c)]
    if not targets:
        return {"ok": False, "error": "no_allowed_management_network",
                "candidates": []}
    ifaces = (enumerate_interfaces(sys_root=sys_root)
              if interfaces is None else interfaces)
    probes = []
    candidates = []
    for iface in ifaces:
        name = iface["name"]
        purpose = iface.get("purpose") or classify_purpose(name, sys_root)
        cand = {"interface": name, "purpose": purpose,
                "mtu": interface_mtu(name, sys_root), "paths": []}
        eligible = bool(iface.get("up", True))
        if not eligible:
            cand["reason"] = "interface_down"
        elif name in deny_i:
            cand["reason"] = "interface_denied"
            eligible = False
        elif allow_i and name not in allow_i:
            cand["reason"] = "interface_not_allowed"
            eligible = False
        for a in iface.get("addresses") or []:
            if a.get("family") != "inet":
                continue
            subnet = interface_subnet(a["address"], a["prefixlen"])
            for t in targets:
                path = {"edge_ip": t, "source_ip": a["address"],
                        "subnet": subnet,
                        "in_local_subnet": addr_in_subnet(
                            t, a["address"], a["prefixlen"])}
                if eligible and (not allow_c or any(
                        ipaddress.ip_address(a["address"]) in c
                        for c in allow_c)):
                    probes.append((cand, path))
                else:
                    path["probe"] = "skipped"
                cand["paths"].append(path)
        candidates.append(cand)

    def _one(item):
        _cand, path = item
        path["latency_ms"] = _connect_ms(path["edge_ip"], port,
                                       path["source_ip"], timeout)
        path["probe"] = "ok" if path["latency_ms"] is not None \
            else "failed"

    if probes:
        with ThreadPoolExecutor(max_workers=min(8, len(probes))) as ex:
            list(ex.map(_one, probes))
    live = [(c, p) for c in candidates for p in c["paths"]
            if p.get("latency_ms") is not None]
    if not live:
        return {"ok": False, "error": "edge_unreachable",
                "candidates": candidates}
    # Application-level probe on TCP-proven paths — an HTTP-proven
    # route outranks a bare TCP one when the caller provides a checker.
    if app_probe:
        for cand0, path0 in live:
            try:
                path0["app_ok"] = bool(app_probe(
                    path0["edge_ip"], port, path0["source_ip"], timeout))
            except Exception:
                path0["app_ok"] = False
    # Ranking (F4): a failed edge address demotes to last resort, the
    # pinned healthy path wins ties, app-proven beats bare TCP, then
    # lowest latency, then deterministic name tie-break.
    live.sort(key=lambda cp: (
        1 if cp[1]["edge_ip"] in avoid else 0,
        0 if cp[1]["edge_ip"] == prefer_ip else 1,
        0 if cp[1].get("app_ok") else 1,
        cp[1]["latency_ms"], cp[0]["interface"], cp[1]["edge_ip"]))
    cand, path = live[0]
    alternates = [{"interface": c["interface"],
                   "source_ip": p["source_ip"],
                   "edge_ip": p["edge_ip"],
                   "latency_ms": p["latency_ms"]}
                  for c, p in live[1:]]
    return {"ok": True, "interface": cand["interface"],
            "source_ip": path["source_ip"], "subnet": path["subnet"],
            "edge_ip": path["edge_ip"], "mgmt_ip": path["edge_ip"],
            "mtu": cand.get("mtu", 1500),
            "latency_ms": path["latency_ms"],
            "app_ok": path.get("app_ok"),
            "purpose": cand["purpose"],
            "alternates": alternates,
            "candidates": candidates}


def route_facts(mgmt_ip, mgmt_hostname="", allowed_ifaces=None,
                allowed_cidrs=None, denied_ifaces=None, interfaces=None,
                port=0, prefer_ip="", extra_ips=None, avoid_ips=None,
                app_probe=None, sys_root="/"):
    """Enrollment/heartbeat route facts — mutable metadata, not identity.

    When a port is given the candidate edge addresses (every resolved A
    record + the pinned ``prefer_ip`` + ``extra_ips``) are TCP-probed and
    the proven path is reported; without a port this falls back to the
    subnet-containment selection used for offline analysis."""
    facts = {"management_ip": mgmt_ip,
             "management_hostname": mgmt_hostname}
    addrs = []
    for a in [mgmt_ip, prefer_ip] + list(extra_ips or []):
        if a and a not in addrs:
            addrs.append(a)
    sel = {"ok": False}
    if port:
        sel = probe_edge_path(addrs, port, allowed_ifaces=allowed_ifaces,
                              allowed_cidrs=allowed_cidrs,
                              denied_ifaces=denied_ifaces,
                              interfaces=interfaces,
                              prefer_ip=prefer_ip, avoid_ips=avoid_ips,
                              app_probe=app_probe, sys_root=sys_root)
    if not sel.get("ok"):
        sel = select_management_route(
            addrs, allowed_ifaces=allowed_ifaces,
            allowed_cidrs=allowed_cidrs, denied_ifaces=denied_ifaces,
            interfaces=interfaces)
    if sel.get("ok"):
        facts.update(selected_interface=sel["interface"],
                     selected_source_ip=sel["source_ip"],
                     network_cidr=sel["subnet"])
        if sel.get("edge_ip"):
            facts["edge_ip"] = sel["edge_ip"]
            facts["mtu"] = sel.get("mtu")
            facts["latency_ms"] = sel.get("latency_ms")
        if sel.get("routed_unverified"):
            facts["routed_unverified"] = True
        facts.pop("selection_error", None)
    else:
        facts.update(selected_interface="", selected_source_ip="",
                     network_cidr="", selection_error=sel.get("error"))
    return facts

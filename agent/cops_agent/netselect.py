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
import subprocess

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
                            allowed_cidrs=None, interfaces=None):
    """Pick the interface+source address allowed to reach mgmt_addrs.

    ``mgmt_addrs``: management IP(s) the agent must reach (list or str).
    ``allowed_ifaces``/``allowed_cidrs``: operator policy — when BOTH are
    configured BOTH must be satisfied (interface name in the allowlist AND
    the interface subnet in the allowed CIDR set).  When neither is
    configured, any interface whose own subnet contains a management
    address is eligible — the actual local prefix defines 'same network'.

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
        # Fabric (InfiniBand & co.) is never a default COPS route — only
        # an explicit interface allowlist can promote it.
        if purpose == "fabric" and name not in allow_i:
            entry["reason"] = "fabric_interface"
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
            sub = {"address": a["address"], "subnet": subnet}
            for mgmt in mgmt_addrs:
                in_local = addr_in_subnet(mgmt, a["address"],
                                          a["prefixlen"])
                in_policy = any(
                    ipaddress.ip_address(mgmt) in c for c in allow_c
                ) if allow_c else None
                sub["mgmt_ip"] = mgmt
                sub["in_local_subnet"] = in_local
                sub["in_allowed_cidr"] = in_policy
                # BOTH configured constraints must be respected: the
                # interface's own real subnet must contain the
                # management address, AND when an allowed-CIDR policy
                # exists the destination must sit inside it.  There is
                # no routed-network promotion — an interface whose own
                # subnet lacks the address never claims it.
                if in_local and (not allow_c or in_policy):
                    entry["allowed_for_cops"] = True
                    entry["source_ip"] = a["address"]
                    entry["subnet"] = subnet
                    entry["mgmt_ip"] = mgmt
                elif not entry.get("reason"):
                    entry["reason"] = "mgmt_ip_outside_subnet"
        if not entry["allowed_for_cops"] and not entry.get("reason"):
            entry["reason"] = "mgmt_ip_outside_subnet"
        candidates.append(entry)

    for cand in candidates:
        if cand.get("allowed_for_cops"):
            return {"ok": True, "interface": cand["interface"],
                    "source_ip": cand["source_ip"],
                    "subnet": cand["subnet"], "mgmt_ip": cand["mgmt_ip"],
                    "purpose": cand["purpose"], "candidates": candidates}
    return {"ok": False, "error": "no_allowed_management_network",
            "candidates": candidates}


def resolve_host(name):
    """DNS resolve to IPv4 addresses; [] when the name does not resolve."""
    import socket
    try:
        infos = socket.getaddrinfo(name, None, socket.AF_INET)
        return sorted({i[4][0] for i in infos})
    except Exception:
        return []


def route_facts(mgmt_ip, mgmt_hostname="", allowed_ifaces=None,
                allowed_cidrs=None, interfaces=None):
    """Enrollment/heartbeat route facts — mutable metadata, not identity."""
    sel = select_management_route(
        [mgmt_ip] if mgmt_ip else [], allowed_ifaces=allowed_ifaces,
        allowed_cidrs=allowed_cidrs, interfaces=interfaces)
    facts = {"management_ip": mgmt_ip,
             "management_hostname": mgmt_hostname}
    if sel.get("ok"):
        facts.update(selected_interface=sel["interface"],
                     selected_source_ip=sel["source_ip"],
                     network_cidr=sel["subnet"])
    else:
        facts.update(selected_interface="", selected_source_ip="",
                     network_cidr="", selection_error=sel.get("error"))
    return facts

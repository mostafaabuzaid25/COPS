"""Local BMC address detection for identity reporting.

The canonical Agent<->inventory reconciliation key is the BMC IP.
Detection uses the node's own in-band IPMI channel only —
``ipmitool -I open lan print`` — never a network probe, never a
hostname-derived guess.  The result is cached on disk (state_dir/
bmc-ip.json) so heartbeats do not shell out every cycle; the cache
refreshes hourly and on failure.

In-band detection is the identity/credential-discovery lane only —
power/SEL/thermal BMC data still come from the management-side
FreeIPMI OOB collector exclusively.  An absent in-band device (VMs,
BMC-less hardware) reports empty honestly rather than fabricating a
value.

Reported fields: ``bmc_ip``, ``bmc_ip_source``, ``bmc_ip_detected_at``.
"""

import ipaddress
import json
import os
import time

from .util import have, now_iso, run

# BMC IP rarely moves; re-detect hourly.  A failed detection retries
# sooner (60s) so a transient ipmitool hiccup does not pin identity.
CACHE_OK_TTL = 3600
CACHE_FAIL_TTL = 60


def _valid_bmc_ip(value):
    """Canonical string for a usable BMC identity, or None."""
    value = (value or "").strip()
    if not value:
        return None
    try:
        ip = ipaddress.ip_address(value)
    except ValueError:
        return None
    if ip.is_unspecified or ip.is_loopback or ip.is_multicast:
        return None
    return str(ip)


def _lan_print(channel=None):
    argv = ["ipmitool", "-I", "open", "lan", "print"]
    if channel is not None:
        argv.append(str(channel))
    rc, out, err = run(argv, timeout=15)
    if rc != 0 or not out:
        return None, None
    ip = src = None
    for line in out.splitlines():
        if ":" not in line:
            continue
        key, _, val = line.partition(":")
        key = key.strip().lower()
        val = val.strip()
        if key == "ip address" and not ip:
            ip = val
        elif key == "ip address source" and not src:
            src = val
    return _valid_bmc_ip(ip), (src or "static")


def detect_bmc_ip(state_dir=None):
    """Return (bmc_ip, source, detected_at) — cached, in-band only.

    bmc_ip is None when the node has no detectable BMC address (VMs,
    BMC-less hardware) — the caller reports empty fields rather than a
    fabricated value.
    """
    cache = (os.path.join(state_dir, "bmc-ip.json")
             if state_dir else None)
    if cache:
        try:
            with open(cache, "r") as fh:
                rec = json.load(fh)
            ttl = CACHE_OK_TTL if rec.get("bmc_ip") else CACHE_FAIL_TTL
            if time.time() - float(rec.get("checked_at", 0)) < ttl:
                return (rec.get("bmc_ip"), rec.get("source", ""),
                        rec.get("detected_at", ""))
        except Exception:
            pass

    ip = src = None
    if have("ipmitool"):
        for chan in (None, 1, 8):   # default channel, then common 1/8
            ip, src = _lan_print(chan)
            if ip:
                break
    rec = {"bmc_ip": ip, "source": ("ipmi_inband:lan_print" if ip else ""),
           "detected_at": now_iso() if ip else "",
           "checked_at": time.time()}
    if cache:
        try:
            os.makedirs(os.path.dirname(cache), exist_ok=True)
            tmp = cache + ".tmp"
            with open(tmp, "w") as fh:
                json.dump(rec, fh)
            os.replace(tmp, cache)
        except Exception:
            pass
    return rec["bmc_ip"], rec["source"], rec["detected_at"]

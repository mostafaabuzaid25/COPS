"""Local BMC address detection for identity reporting.

The canonical Agent<->inventory reconciliation key is the BMC IP.
In-band IPMI is PURGED — the agent never runs ``ipmitool`` or any local
IPMI driver.  BMC binding metadata is supplied out-of-band: inventory
(racks.csv) and the management-side credential store are authoritative,
so detection reports empty values honestly unless a previously cached
result is still fresh (written by an older agent; it expires quickly).

Reported fields: ``bmc_ip``, ``bmc_ip_source``, ``bmc_ip_detected_at``.
"""

import ipaddress
import json
import os
import time

from .util import now_iso

# BMC IP rarely moves; re-detect hourly.  A failed detection retries
# sooner (60s).  No IPMI probe exists anymore — detection is cache-only.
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


def detect_bmc_ip(state_dir=None):
    """Return (bmc_ip, source, detected_at) — cache only, no IPMI.

    Always returns empty detection fields: in-band IPMI is purged, so a
    node has no local probe that can observe its BMC address.  A still-
    fresh cache entry written by an older agent is honored until it
    expires; nothing is re-probed.
    """
    cache = (os.path.join(state_dir, "bmc-ip.json")
             if state_dir else None)
    if cache:
        try:
            with open(cache) as fh:
                rec = json.load(fh)
            ttl = CACHE_OK_TTL if rec.get("bmc_ip") else CACHE_FAIL_TTL
            if time.time() - float(rec.get("checked_at", 0)) < ttl:
                return (rec.get("bmc_ip"), rec.get("source", ""),
                        rec.get("detected_at", ""))
        except Exception:
            pass

    rec = {"bmc_ip": None, "source": "",
           "detected_at": "", "checked_at": time.time()}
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

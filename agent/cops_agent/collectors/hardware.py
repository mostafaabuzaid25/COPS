"""In-band hardware acquisition for the COPS Target Agent.

COPS asks the agent for CAPABILITIES and DATA; this module is the ONLY
place provider details (Redfish JSON shapes, ipmitool invocations) live.

Provider order per capability:

    1. RedfishInbandProvider  — the local Redfish host interface
       (OS-accessible Redfish service, e.g. the iDRAC/iLO/XClarity USB
       NIC).  HTTPS on a link-local address by default.
    2. IpmiInbandProvider     — local in-band IPMI via
       ``ipmitool -I open`` (OpenIPMI device interface).

There is NO network IPMI in this path: ``-I lanplus``, ``-H <bmc-ip>``
and any other remote-BMC invocation are absent by design.  The existing
management-side BMC provider (Redfish HTTPS / LANplus on <COPS_MGMT>)
is the OOB path and is deliberately separate.

Every capability result carries provenance — ``provider``, ``transport``
and ``detail`` — so consumers can tell exactly which local mechanism
produced the data.
"""

import json
import os
import re
import ssl
import urllib.parse
import urllib.request

from ..util import api, have, now_iso, run, to_num

# Capabilities the hardware API can serve.  Each maps to one or more
# provider implementations below.
HARDWARE_CAPABILITIES = (
    "health", "inventory", "sensors", "thermal", "power",
    "firmware", "sel", "fru", "management")

# Link-local candidates for the Redfish Host Interface.  Vendors differ:
#   Dell iDRAC USB NIC ......... 169.254.0.17 (host sees .18)
#   HPE iLO host interface ..... 169.254.3.1
#   Lenovo XClarity host iface . 169.254.95.118
# An explicit COPS_REDFISH_INBAND_URL always wins over probing.
REDFISH_INBAND_CANDIDATES = (
    "169.254.0.17", "169.254.0.1", "169.254.3.1", "169.254.95.118")


def _is_link_local(host):
    return host.startswith("169.254.") or host.startswith("fe80:")


class HardwareProvider(object):
    """Provider contract: detect() then collect(capability)."""
    name = "provider"
    transport = "local"

    def detect(self):
        """-> (available: bool, detail: str)."""
        raise NotImplementedError

    def collect(self, capability):
        """-> (ok: bool, data: dict|None, detail: str)."""
        raise NotImplementedError


class IpmiInbandProvider(HardwareProvider):
    """Local in-band IPMI via the OpenIPMI device interface.

    ``ipmitool -I open`` talks to the on-board BMC through the kernel —
    no network BMC address, no LANplus, no credentials on argv.
    """
    name = "ipmi_inband"
    transport = "ipmi -I open"

    _CMDS = {
        "health":     (["mc", "info"], 20),
        "management": (["mc", "info"], 20),
        "power":      (["chassis", "power", "status"], 15),
        "sensors":    (["sdr", "elist"], 45),
        "thermal":    (["sdr", "type", "Temperature"], 45),
        "fru":        (["fru", "print"], 30),
        "sel":        (["sel", "elist", "last", "50"], 45),
    }

    def _ipmi(self, argv, timeout):
        rc, out, err = run(["ipmitool", "-I", "open"] + argv,
                           timeout=timeout)
        return rc, out, err

    def detect(self):
        if not have("ipmitool"):
            return False, "ipmitool not installed"
        rc, out, err = self._ipmi(["mc", "info"], 15)
        if rc != 0:
            return False, (err.strip() or
                           "in-band IPMI device not available")
        return True, "ipmitool -I open mc info ok"

    def collect(self, capability):
        spec = self._CMDS.get(capability)
        if spec is None:
            return False, None, "capability not supported by provider"
        argv, timeout = spec
        rc, out, err = self._ipmi(argv, timeout)
        if rc != 0:
            return False, None, (err.strip() or "ipmitool rc=%d" % rc)
        parser = getattr(self, "_parse_%s" % capability, None)
        data = parser(out) if parser else {"raw": out}
        data["raw"] = data.get("raw", out)
        return True, data, "ipmitool -I open %s" % " ".join(argv)

    # -- minimal normalizers (full parsing is a service-layer concern) ----
    def _parse_power(self, out):
        return {"state": out.strip().split()[-1].lower()
                if out.strip() else "unknown"}

    def _parse_health(self, out):
        fields = {}
        for ln in out.splitlines():
            k, _, v = ln.partition(":")
            if v.strip():
                fields[k.strip().lower().replace(" ", "_")] = v.strip()
        return {"bmc": fields}

    _parse_management = _parse_health
    _parse_fru = None  # raw passthrough


class RedfishInbandProvider(HardwareProvider):
    """Local Redfish service reachable from the OS (host interface).

    Discovery order: COPS_REDFISH_INBAND_URL, then the vendor link-local
    candidates probed over https then http.  TLS verification is disabled
    ONLY for link-local targets (self-signed vendor certs on a physical
    USB channel) and is reported in provenance as
    ``tls: link_local_unverified``; any non-link-local target verifies
    against the system trust store.
    """
    name = "redfish_inband"

    def __init__(self, environ=None):
        env = os.environ if environ is None else environ
        self._base = None          # e.g. https://169.254.0.17
        self._tls_verify = True
        self._paths = {}           # service-root link cache
        self._detail = ""
        self._explicit = env.get("COPS_REDFISH_INBAND_URL", "").strip()
        self._user = env.get("COPS_REDFISH_INBAND_USER", "").strip()
        self._password = env.get("COPS_REDFISH_INBAND_PASS", "").strip()

    # -- transport ---------------------------------------------------------

    def _ctx(self, host):
        if not _is_link_local(host):
            return ssl.create_default_context()
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx

    def _get(self, url, timeout=8):
        req = urllib.request.Request(url)
        if self._user:
            import base64
            cred = base64.b64encode(
                ("%s:%s" % (self._user, self._password)).encode()).decode()
            req.add_header("Authorization", "Basic " + cred)
        req.add_header("Accept", "application/json")
        host = urllib.parse.urlparse(url).hostname or ""
        kwargs = {"timeout": timeout}
        if url.startswith("https://"):
            kwargs["context"] = self._ctx(host)
        with urllib.request.urlopen(req, **kwargs) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def _try_base(self, base):
        try:
            data = self._get(base.rstrip("/") + "/redfish/v1", timeout=3)
        except Exception:
            return None
        if isinstance(data, dict) and data.get("Systems"):
            return data
        return None

    def _discover(self):
        if self._explicit:
            for cand in (self._explicit,):
                base = cand if "://" in cand else "https://" + cand
                data = self._try_base(base)
                if data is not None:
                    return base, data
            return None, None
        for host in REDFISH_INBAND_CANDIDATES:
            for scheme in ("https", "http"):
                base = "%s://%s" % (scheme, host)
                data = self._try_base(base)
                if data is not None:
                    return base, data
        return None, None

    def detect(self):
        base, root = self._discover()
        if base is None:
            return False, "no local Redfish service-root response"
        self._base = base
        self._paths = dict(root)
        host = urllib.parse.urlparse(base).hostname or ""
        self._tls_verify = not _is_link_local(host)
        self.transport = "%s redfish" % urllib.parse.urlparse(base).scheme
        self._detail = "%s via %s" % (
            root.get("Name") or root.get("Id") or "redfish", base)
        return True, self._detail

    # -- link helpers -------------------------------------------------------

    def _link(self, *keys):
        """Walk service-root keys to a member link ('@odata.id')."""
        cur = self._paths
        for k in keys:
            cur = (cur or {}).get(k)
            if cur is None:
                return None
            if isinstance(cur, dict) and "@odata.id" in cur:
                cur = cur["@odata.id"]
        return cur if isinstance(cur, str) else None

    def _follow(self, link):
        """GET a service-document link, relative to the base URL."""
        if not link:
            return None
        if not link.startswith("http"):
            link = self._base + link
        try:
            return self._get(link)
        except Exception:
            return None

    def _member(self, *keys):
        return self._follow(self._link(*keys))

    def _first_member(self, *keys):
        """Fetch the first member document of a service-root collection."""
        coll = self._member(*keys)
        for m in (coll or {}).get("Members") or []:
            doc = self._follow(m.get("@odata.id"))
            if doc is not None:
                return doc
        return None

    def _submember(self, doc, key):
        """Fetch doc['key']['@odata.id'] — a sub-collection/document link."""
        if not isinstance(doc, dict):
            return None
        link = (doc.get(key) or {}).get("@odata.id")
        return self._follow(link)

    # -- capabilities -------------------------------------------------------

    def collect(self, capability):
        fn = getattr(self, "_cap_%s" % capability, None)
        if fn is None:
            return False, None, "capability not supported by provider"
        try:
            ok, data, detail = fn()
        except Exception as e:
            return False, None, "redfish error: %s" % e
        return ok, data, detail

    def _cap_health(self):
        sysd = self._first_member("Systems")
        mgr = self._first_member("Managers")
        out = {}
        if sysd:
            st = sysd.get("Status") or {}
            out["system"] = {"health": st.get("Health"),
                             "state": st.get("State"),
                             "power_state": sysd.get("PowerState")}
        if mgr:
            st = mgr.get("Status") or {}
            out["bmc"] = {"health": st.get("Health"),
                          "state": st.get("State"),
                          "manager_type": mgr.get("ManagerType"),
                          "firmware": mgr.get("FirmwareVersion")}
        if not out:
            return False, None, "no Systems/Managers members"
        return True, out, self._detail

    def _cap_inventory(self):
        sysd = self._first_member("Systems")
        if not sysd:
            return False, None, "no Systems member"
        procs = []
        coll = self._submember(sysd, "Processors")
        for m in (coll or {}).get("Members") or []:
            p = self._follow(m.get("@odata.id"))
            if p:
                procs.append({"model": p.get("Model"),
                              "cores": p.get("TotalCores"),
                              "health": (p.get("Status") or {})
                              .get("Health")})
        mem = self._submember(sysd, "Memory")
        out = {
            "manufacturer": sysd.get("Manufacturer"),
            "model": sysd.get("Model"),
            "serial": sysd.get("SerialNumber"),
            "bios_version": sysd.get("BiosVersion"),
            "cpu_count": (sysd.get("ProcessorSummary") or {})
            .get("Count"),
            "cpu_model": (sysd.get("ProcessorSummary") or {})
            .get("Model"),
            "memory_gib": (sysd.get("MemorySummary") or {})
            .get("TotalSystemMemoryGiB"),
            "processors": procs,
            "dimms": len((mem or {}).get("Members") or []),
        }
        return True, out, self._detail

    def _cap_sensors(self):
        ch = self._first_member("Chassis")
        if ch is None:
            return False, None, "no Chassis member"
        coll = self._submember(ch, "Sensors")
        readings = []
        for m in (coll or {}).get("Members") or []:
            s = self._follow(m.get("@odata.id"))
            if not s:
                continue
            readings.append({
                "name": s.get("Name") or s.get("Id"),
                "reading": s.get("Reading"),
                "units": s.get("ReadingUnits"),
                "health": (s.get("Status") or {}).get("Health")})
        return True, {"sensors": readings}, self._detail

    def _cap_thermal(self):
        ch = self._first_member("Chassis")
        if ch is None:
            return False, None, "no Chassis member"
        t = self._submember(ch, "Thermal")
        if t is None:
            # Modern schema: temperatures live under Sensors.
            return self._cap_sensors()
        return True, {
            "temperatures": [
                {"name": x.get("Name"), "celsius": x.get("ReadingCelsius"),
                 "health": (x.get("Status") or {}).get("Health")}
                for x in t.get("Temperatures") or []],
            "fans": [
                {"name": x.get("Name"),
                 "reading": x.get("Reading"),
                 "units": x.get("ReadingUnits"),
                 "health": (x.get("Status") or {}).get("Health")}
                for x in t.get("Fans") or []]}, self._detail

    def _cap_power(self):
        sysd = self._first_member("Systems")
        ch = self._first_member("Chassis")
        out = {}
        if sysd:
            out["power_state"] = sysd.get("PowerState")
        if ch:
            p = self._submember(ch, "Power")
            if p:
                ctrl = (p.get("PowerControl") or [{}])[0]
                out["consumed_watts"] = ctrl.get("PowerConsumedWatts")
                out["capacity_watts"] = ctrl.get("PowerCapacityWatts")
                out["supplies"] = [
                    {"name": s.get("Name"),
                     "health": (s.get("Status") or {}).get("Health"),
                     "state": (s.get("Status") or {}).get("State"),
                     "watts": s.get("PowerOutputWatts")}
                    for s in p.get("PowerSupplies") or []]
        if not out:
            return False, None, "no Systems/Chassis members"
        return True, out, self._detail

    def _cap_firmware(self):
        coll = self._member("UpdateService", "FirmwareInventory")
        if coll is None:
            return False, None, "no FirmwareInventory"
        items = []
        for m in coll.get("Members") or []:
            fw = self._follow(m.get("@odata.id"))
            if not fw:
                continue
            items.append({"name": fw.get("Name") or fw.get("Id"),
                          "version": fw.get("Version"),
                          "updateable": fw.get("Updateable")})
        return True, {"firmware": items}, self._detail

    def _cap_sel(self):
        for scope in ("Systems", "Managers"):
            parent = self._first_member(scope)
            if not parent:
                continue
            coll = self._submember(parent, "LogServices")
            for m in (coll or {}).get("Members") or []:
                svc = self._follow(m.get("@odata.id"))
                if not svc:
                    continue
                entries = self._submember(svc, "Entries")
                if not entries:
                    continue
                rows = [
                    {"id": e.get("Id"), "created": e.get("Created"),
                     "severity": e.get("Severity"),
                     "message": e.get("Message")}
                    for e in entries.get("Members") or []]
                return True, {"sel": rows}, self._detail
        return False, None, "no SEL LogService entries"

    def _cap_fru(self):
        ch = self._first_member("Chassis")
        if ch is None:
            return False, None, "no Chassis member"
        return True, {
            "manufacturer": ch.get("Manufacturer"),
            "model": ch.get("Model"),
            "serial": ch.get("SerialNumber"),
            "part_number": ch.get("PartNumber"),
            "chassis_type": ch.get("ChassisType")}, self._detail

    def _cap_management(self):
        mgr = self._first_member("Managers")
        if not mgr:
            return False, None, "no Managers member"
        net = mgr.get("EthernetInterfaces") or {}
        return True, {
            "bmc": {"type": mgr.get("ManagerType"),
                    "firmware": mgr.get("FirmwareVersion"),
                    "model": mgr.get("Model"),
                    "health": (mgr.get("Status") or {}).get("Health"),
                    "interfaces_link": net.get("@odata.id")}}, self._detail


class HardwareCollector(object):
    """Runs the provider chain per capability and records provenance."""

    def __init__(self, cfg=None, providers=None, environ=None):
        self.cfg = cfg
        env = os.environ if environ is None else environ
        self._providers = providers if providers is not None else [
            RedfishInbandProvider(environ=env),
            IpmiInbandProvider(),
        ]
        self._detected = {}      # provider name -> (ok, detail)
        self._cache = {"at": 0.0, "result": None}
        self.ttl = float(env.get("COPS_HARDWARE_TTL", "30") or 30)

    def _detect(self, provider):
        if provider.name not in self._detected:
            try:
                self._detected[provider.name] = provider.detect()
            except Exception as e:
                self._detected[provider.name] = (False, "detect: %s" % e)
        return self._detected[provider.name]

    def collect(self, capabilities=None, force=False):
        """Collect each capability through the provider chain.

        Returns {capabilities: {cap: {...}}, generated_at,
        providers: [{name, transport, detected, detail}]}.
        """
        import time
        caps = list(capabilities or HARDWARE_CAPABILITIES)
        if (not force and capabilities is None
                and self._cache["result"] is not None
                and time.time() - self._cache["at"] < self.ttl):
            return self._cache["result"]

        result_caps = {}
        providers_meta = []
        for prov in self._providers:
            ok, detail = self._detect(prov)
            providers_meta.append({
                "name": prov.name,
                "transport": prov.transport,
                "detected": ok,
                "detail": detail})
            if not ok:
                continue
            for cap in caps:
                if cap in result_caps and result_caps[cap]["ok"]:
                    continue
                try:
                    c_ok, data, cdetail = prov.collect(cap)
                except Exception as e:
                    c_ok, data, cdetail = False, None, "collect: %s" % e
                if c_ok:
                    result_caps[cap] = {
                        "ok": True,
                        "source": prov.name,
                        "data": data,
                        "provenance": {
                            "provider": prov.name,
                            "transport": prov.transport,
                            "detail": cdetail}}
                else:
                    result_caps.setdefault(cap, {
                        "ok": False,
                        "source": None,
                        "data": None,
                        "error": cdetail or "no provider succeeded"})

        for cap in caps:
            result_caps.setdefault(cap, {
                "ok": False, "source": None, "data": None,
                "error": "no in-band provider available"})

        out = {"generated_at": now_iso(),
               "capabilities": result_caps,
               "providers": providers_meta}
        if capabilities is None:
            self._cache = {"at": time.time(), "result": out}
        return out

    def api(self, capability=None, force=False):
        """Envelope wrapper for the HTTP endpoints."""
        caps = [capability] if capability else None
        result = self.collect(caps, force=force)
        if capability:
            entry = result["capabilities"].get(capability) or {
                "ok": False, "error": "capability unavailable"}
            return api(bool(entry["ok"]), entry)
        any_ok = any(c.get("ok")
                     for c in result["capabilities"].values())
        return api(any_ok, result,
                   status="" if any_ok else "unsupported",
                   message="" if any_ok else
                   "no in-band hardware provider available")


def api_hardware(cfg, capability=None, refresh=False, collector=None):
    """Module-level entry used by the HTTP route."""
    col = collector or HardwareCollector(cfg)
    return col.api(capability=capability, force=refresh)

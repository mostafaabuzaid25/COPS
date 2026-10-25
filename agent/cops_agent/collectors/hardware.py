"""OS-native hardware acquisition for the COPS Target Agent.

COPS asks the agent for CAPABILITIES and DATA; this module is the ONLY
place provider details live.

Provider order per capability:

    1. OsNativeProvider     — /proc, /sys, hwmon for facts the OS already
       knows (system inventory, temperatures, sensor readings).

There is NO IPMI path anywhere in this agent — no in-band ``ipmitool``
invocation, no network BMC transport, no ``-H <bmc-ip>`` client of any
kind.  BMC sensor, SEL, FRU, chassis and power data are collected
out-of-band by the management-side FreeIPMI collector over remote IPMI
LAN; the agent's contract is OS and workload telemetry only.

Every capability result carries provenance — ``provider``, ``transport``
and ``detail`` — so consumers can tell exactly which local mechanism
produced the data.
"""

import glob
import os

from ..util import api, now_iso, to_num

# Capabilities the hardware API can serve.  Each maps to one or more
# provider implementations below.
HARDWARE_CAPABILITIES = (
    "health", "inventory", "sensors", "thermal", "power",
    "firmware", "sel", "fru", "management")

# Normalized provider availability states (also used for per-capability
# failures).  These are the ONLY transport-availability states the agent
# reports — there is no out-of-band fallback they could escalate to.
STATE_AVAILABLE = "available"
STATE_NOT_SUPPORTED = "not_supported"
STATE_DEVICE_MISSING = "device_missing"
STATE_PERMISSION_DENIED = "permission_denied"
STATE_TOOL_MISSING = "tool_missing"
STATE_TIMEOUT = "timeout"
STATE_COMMAND_FAILED = "command_failed"


class HardwareProvider(object):
    """Provider contract: detect() then collect(capability)."""
    name = "provider"
    transport = "local"

    def detect(self):
        """-> (state: str, detail: str)."""
        raise NotImplementedError

    def collect(self, capability):
        """-> (ok: bool, data: dict|None, detail: str)."""
        raise NotImplementedError


class OsNativeProvider(HardwareProvider):
    """OS-native sources: /proc, /sys, hwmon.

    Preferred for facts the running OS knows best — system inventory and
    Linux-exposed temperatures.  Always "available" while the agent runs;
    individual capabilities may still be unsupported on hosts without
    hwmon or DMI data.
    """
    name = "os_native"
    transport = "procfs/sysfs"

    _CMDS = ("inventory", "sensors", "thermal")

    def detect(self):
        return STATE_AVAILABLE, "os-native sources mounted"

    def collect(self, capability):
        if capability == "inventory":
            return self._cap_inventory()
        if capability == "sensors":
            return self._cap_hwmon(all_sensors=True)
        if capability == "thermal":
            return self._cap_hwmon(all_sensors=False)
        return False, None, "capability not supported by provider"

    # -- /sys/class/dmi/id + /proc ------------------------------------------
    @staticmethod
    def _dmi(field):
        try:
            with open("/sys/class/dmi/id/%s" % field) as fh:
                return fh.read().strip() or None
        except OSError:
            return None

    def _cap_inventory(self):
        out = {
            "manufacturer": self._dmi("sys_vendor"),
            "model": self._dmi("product_name"),
            "serial": self._dmi("product_serial"),
            "product_uuid": self._dmi("product_uuid"),
            "bios_version": self._dmi("bios_version"),
            "bios_date": self._dmi("bios_date"),
            "board_vendor": self._dmi("board_vendor"),
            "board_name": self._dmi("board_name"),
            "board_serial": self._dmi("board_serial"),
            "chassis_type": self._dmi("chassis_type"),
        }
        try:
            with open("/proc/cpuinfo") as fh:
                models = [ln.split(":", 1)[1].strip() for ln in fh
                          if ln.startswith("model name")]
            out["cpu_count"] = len(models) or None
            out["cpu_model"] = models[0] if models else None
        except OSError:
            pass
        try:
            with open("/proc/meminfo") as fh:
                for ln in fh:
                    if ln.startswith("MemTotal:"):
                        out["memory_gib"] = round(
                            to_num(ln.split()[1]) / 1048576.0, 2)
                        break
        except OSError:
            pass
        if not any(v is not None for k, v in out.items()
                   if k not in ("cpu_count", "cpu_model", "memory_gib")) \
                and out.get("cpu_count") is None:
            return False, None, "no DMI or /proc inventory data"
        return True, out, "dmi/procfs"

    # -- hwmon ----------------------------------------------------------------
    def _hwmon_readings(self):
        """Yield (chip, label, kind, value) for hwmon inputs."""
        for chip_dir in glob.glob("/sys/class/hwmon/hwmon*"):
            chip = chip_dir.rsplit("/", 1)[-1]
            try:
                with open(os.path.join(chip_dir, "name")) as fh:
                    chip = fh.read().strip() or chip
            except OSError:
                pass
            for path in glob.glob(os.path.join(chip_dir, "*_input")):
                base = os.path.basename(path)[:-len("_input")]
                kind = base.rstrip("0123456789")
                try:
                    with open(path) as fh:
                        raw = fh.read().strip()
                except OSError:
                    continue
                label = base
                try:
                    with open(os.path.join(
                            chip_dir, "%s_label" % base)) as fh:
                        label = fh.read().strip() or label
                except OSError:
                    pass
                val = to_num(raw)
                if val is None:
                    continue
                if kind == "temp":
                    val = val / 1000.0
                elif kind == "fan":
                    pass  # rpm
                elif kind in ("in", "power", "curr"):
                    val = val / 1000.0 if kind != "power" else \
                        val / 1000000.0
                yield chip, label, kind, val

    def _cap_hwmon(self, all_sensors):
        temps = []
        sensors = []
        for chip, label, kind, val in self._hwmon_readings():
            entry = {"name": "%s/%s" % (chip, label), "chip": chip,
                     "kind": kind, "reading": val}
            if all_sensors:
                entry["units"] = {"temp": "degrees C", "fan": "rpm",
                                  "in": "V", "power": "W",
                                  "curr": "A"}.get(kind, kind)
                sensors.append(entry)
            elif kind == "temp":
                temps.append({"name": entry["name"],
                              "celsius": val})
        if all_sensors:
            if not sensors:
                return False, None, "no hwmon sensors exposed"
            return True, {"sensors": sensors}, "hwmon"
        if not temps:
            return False, None, "no hwmon temperature inputs"
        return True, {"temperatures": temps}, "hwmon"


class HardwareCollector(object):
    """Runs the provider chain per capability and records provenance."""

    def __init__(self, cfg=None, providers=None, environ=None):
        self.cfg = cfg
        env = os.environ if environ is None else environ
        self._providers = providers if providers is not None else [
            OsNativeProvider(),
        ]
        self._detected = {}      # provider name -> (state, detail)
        self._cache = {"at": 0.0, "result": None}
        self.ttl = float(env.get("COPS_HARDWARE_TTL", "30") or 30)

    def _detect(self, provider):
        if provider.name not in self._detected:
            try:
                self._detected[provider.name] = provider.detect()
            except Exception as e:
                self._detected[provider.name] = \
                    (STATE_COMMAND_FAILED, "detect: %s" % e)
        return self._detected[provider.name]

    def collect(self, capabilities=None, force=False):
        """Collect each capability through the provider chain.

        Returns {capabilities: {cap: {...}}, generated_at,
        providers: [{name, transport, state, detail}]}.  BMC-only
        capabilities (power, sel, fru, firmware, health, management)
        report ``state: not_supported`` — they are served by the
        management-side FreeIPMI collector, not this agent.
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
            state, detail = self._detect(prov)
            detected = state == STATE_AVAILABLE
            providers_meta.append({
                "name": prov.name,
                "transport": prov.transport,
                "state": state,
                "detected": detected,
                "detail": detail})
            if not detected:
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
                "state": STATE_NOT_SUPPORTED,
                "error": "BMC collection is out-of-band — not served by the agent"})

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
                   "no OS-native hardware provider available")


def api_hardware(cfg, capability=None, refresh=False, collector=None):
    """Module-level entry used by the HTTP route."""
    col = collector or HardwareCollector(cfg)
    return col.api(capability=capability, force=refresh)

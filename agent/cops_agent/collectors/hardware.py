"""In-band hardware acquisition for the COPS Target Agent.

COPS asks the agent for CAPABILITIES and DATA; this module is the ONLY
place provider details (OS-native sources, ipmitool invocations) live.

Provider order per capability:

    1. OsNativeProvider     — /proc, /sys, hwmon for facts the OS already
       knows (system inventory, temperatures, sensor readings).
    2. IpmiInbandProvider   — local in-band IPMI via
       ``ipmitool -I open`` (OpenIPMI device interface).

There is NO network BMC transport anywhere in this path — no
``-I lanplus``, no ``-H <bmc-ip>``, no out-of-band client of any kind.
A future dedicated COPS OOB provider (``CopsOobProvider``) can extend the
provider list without changing consumers; nothing of the sort exists
today.

Provider availability is reported with normalized states:

    AVAILABLE, NOT_SUPPORTED, DEVICE_MISSING, PERMISSION_DENIED,
    TOOL_MISSING, TIMEOUT, COMMAND_FAILED

so the management layer can distinguish "ipmitool not installed" from
"no /dev/ipmi device" from "permission denied" without parsing stderr.

Every capability result carries provenance — ``provider``, ``transport``
and ``detail`` — so consumers can tell exactly which local mechanism
produced the data.
"""

import glob
import os
import stat

from ..util import api, have, now_iso, run, to_num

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

_IPMITOOL_TIMEOUT_RC = 124


def _classify_ipmi_failure(rc, err):
    """Map an ipmitool -I open failure to a normalized state."""
    text = (err or "").lower()
    if rc == _IPMITOOL_TIMEOUT_RC or "timed out" in text or \
            "timeout" in text:
        return STATE_TIMEOUT
    if "permission denied" in text or "could not open" in text and \
            "permission" in text:
        return STATE_PERMISSION_DENIED
    if "no such device" in text or "could not open device" in text or \
            "no device" in text or "cannot open" in text:
        return STATE_DEVICE_MISSING
    if "not supported" in text or "not implemented" in text:
        return STATE_NOT_SUPPORTED
    return STATE_COMMAND_FAILED


def _ipmi_device_state():
    """Classify the local OpenIPMI device nodes before invoking ipmitool.

    Returns (state, detail).  ``state`` is STATE_AVAILABLE when at least
    one usable /dev/ipmi* node exists.
    """
    devices = []
    for path in glob.glob("/dev/ipmi*"):
        try:
            if stat.S_ISCHR(os.stat(path).st_mode):
                devices.append(path)
        except OSError:
            continue
    if not devices:
        return STATE_DEVICE_MISSING, "no /dev/ipmi* device nodes"
    for dev in devices:
        if os.access(dev, os.R_OK | os.W_OK):
            return STATE_AVAILABLE, "usable device %s" % dev
    return STATE_PERMISSION_DENIED, \
        "no readable/writable /dev/ipmi* device"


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
        return run(["ipmitool", "-I", "open"] + argv, timeout=timeout)

    def detect(self):
        if not have("ipmitool"):
            return STATE_TOOL_MISSING, "ipmitool not installed"
        state, detail = _ipmi_device_state()
        if state != STATE_AVAILABLE:
            return state, detail
        rc, out, err = self._ipmi(["mc", "info"], 15)
        if rc != 0:
            return _classify_ipmi_failure(rc, err), \
                (err.strip() or "in-band IPMI device not available")
        return STATE_AVAILABLE, "ipmitool -I open mc info ok"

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


# Chassis power actions the agent will execute in-band.  "on" is listed
# for completeness — while the agent is alive the host is already powered,
# so it is a verified no-op, never a path to power up an off host (the
# agent cannot be reached then; no OOB provider exists).
POWER_ACTIONS = ("on", "off", "cycle", "reset")


def ipmi_chassis_power(action):
    """Execute ``ipmitool -I open chassis power <action>`` locally.

    Returns (ok, data, detail).  ``action`` is validated against
    POWER_ACTIONS before any command runs; this helper is the only place
    power actions are executed so callers cannot inject arbitrary argv.
    """
    action = (action or "").strip().lower()
    if action not in POWER_ACTIONS:
        return False, {"state": STATE_NOT_SUPPORTED}, \
            "power action '%s' not supported" % (action or "?")
    if not have("ipmitool"):
        return False, {"state": STATE_TOOL_MISSING}, \
            "ipmitool not installed"
    state, detail = _ipmi_device_state()
    if state != STATE_AVAILABLE:
        return False, {"state": state}, detail
    rc, out, err = run(["ipmitool", "-I", "open",
                        "chassis", "power", action], timeout=20)
    if rc != 0:
        state = _classify_ipmi_failure(rc, err)
        return False, {"state": state, "rc": rc}, \
            (err.strip() or out.strip() or "ipmitool rc=%d" % rc)
    return True, {"state": "ok", "action": action, "raw": out}, \
        "chassis power %s" % action


class HardwareCollector(object):
    """Runs the provider chain per capability and records provenance."""

    def __init__(self, cfg=None, providers=None, environ=None):
        self.cfg = cfg
        env = os.environ if environ is None else environ
        self._providers = providers if providers is not None else [
            OsNativeProvider(),
            IpmiInbandProvider(),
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
        providers: [{name, transport, state, detail}]}.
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

#!/usr/bin/env python3
"""Tests for the agent-side OS-native hardware provider chain.

Covers: provider ordering, per-capability provenance, normalized
availability states, profile gating, and — critically — proof that the
hardware path contains ZERO IPMI of any kind (in-band open-driver and
network transports are all retired: BMC sensor/SEL/FRU/power live in the
management-side FreeIPMI out-of-band collector) and ZERO Redfish.
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "agent"))

from cops_agent.collectors import hardware as hw
from cops_agent import config as cfg_mod


class FakeProvider(hw.HardwareProvider):
    def __init__(self, name, available=True, caps=None, fail_caps=()):
        self.name = name
        self.transport = "fake"
        self._avail = available
        self._caps = caps or {}
        self._fail = set(fail_caps)
        self.calls = []

    def detect(self):
        if self._avail:
            return hw.STATE_AVAILABLE, "fake-%s" % self.name
        return hw.STATE_COMMAND_FAILED, "fake-%s dead" % self.name

    def collect(self, capability):
        self.calls.append(capability)
        if capability in self._fail:
            return False, None, "fake failure"
        data = self._caps.get(capability)
        if data is None:
            return False, None, "unsupported"
        return True, data, "fake detail"


class CollectorChainTest(unittest.TestCase):
    def test_os_native_first_then_ipmi_fallback(self):
        osn = FakeProvider("os_native", caps={
            "inventory": {"model": "X"}, "thermal": {"temperatures": []}})
        ipmi = FakeProvider("secondary_stub", caps={
            "sel": {"raw": "sel rows"}, "power": {"state": "on"},
            "inventory": {"model": "Y"}})
        col = hw.HardwareCollector(providers=[osn, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["inventory", "power", "sel"])
        # os_native wins inventory; IPMI covers what os_native lacks
        self.assertEqual(out["capabilities"]["inventory"]["source"],
                         "os_native")
        self.assertEqual(out["capabilities"]["power"]["source"],
                         "secondary_stub")
        self.assertEqual(out["capabilities"]["sel"]["source"],
                         "secondary_stub")
        self.assertEqual(
            out["capabilities"]["sel"]["provenance"]["transport"], "fake")

    def test_detect_failure_skips_provider(self):
        dead = FakeProvider("os_native", available=False,
                            caps={"health": {}})
        ipmi = FakeProvider("secondary_stub", caps={"health": {"bmc": {}}})
        col = hw.HardwareCollector(providers=[dead, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["health"])
        self.assertEqual(out["capabilities"]["health"]["source"],
                         "secondary_stub")
        self.assertEqual(dead.calls, [])
        meta = {p["name"]: p for p in out["providers"]}
        self.assertEqual(meta["os_native"]["state"],
                         hw.STATE_COMMAND_FAILED)
        self.assertFalse(meta["os_native"]["detected"])

    def test_collect_failure_falls_through_to_next_provider(self):
        osn = FakeProvider("os_native",
                           caps={"sensors": {"sensors": []}},
                           fail_caps=("sensors",))
        ipmi = FakeProvider("secondary_stub",
                            caps={"sensors": {"raw": "sdr"}})
        col = hw.HardwareCollector(providers=[osn, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["sensors"])
        self.assertEqual(out["capabilities"]["sensors"]["source"],
                         "secondary_stub")

    def test_no_providers_reports_unsupported(self):
        col = hw.HardwareCollector(
            providers=[FakeProvider("a", available=False),
                       FakeProvider("b", available=False)],
            environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["health"])
        cap = out["capabilities"]["health"]
        self.assertFalse(cap["ok"])
        self.assertEqual(cap["state"], hw.STATE_NOT_SUPPORTED)

    def test_provenance_fields_present(self):
        col = hw.HardwareCollector(
            providers=[FakeProvider("secondary_stub",
                                    caps={"fru": {"serial": "X"}})],
            environ={"COPS_HARDWARE_TTL": "0"})
        cap = col.collect(["fru"])["capabilities"]["fru"]
        prov = cap["provenance"]
        self.assertEqual(prov["provider"], "secondary_stub")
        self.assertIn("transport", prov)
        self.assertIn("detail", prov)

    def test_cache_ttl(self):
        prov = FakeProvider("secondary_stub", caps={"health": {}})
        col = hw.HardwareCollector(providers=[prov],
                                   environ={"COPS_HARDWARE_TTL": "3600"})
        col.collect()
        first = len(prov.calls)
        self.assertEqual(first, len(hw.HARDWARE_CAPABILITIES))
        col.collect()
        self.assertEqual(len(prov.calls), first)  # cache hit, no re-collect

    def test_default_provider_chain_is_os_native_only(self):
        col = hw.HardwareCollector(environ={"COPS_HARDWARE_TTL": "0"})
        names = [p.name for p in col._providers]
        self.assertEqual(names, ["os_native"])
        self.assertNotIn("secondary_stub", names)
        self.assertNotIn("redfish_inband", names)

    def test_ipmi_symbols_retired(self):
        for sym in ("IpmiInbandProvider", "ipmi_chassis_power",
                    "_ipmi_device_state", "RedfishInbandProvider"):
            self.assertFalse(hasattr(hw, sym), sym)


class OsNativeTest(unittest.TestCase):
    def test_inventory_from_dmi(self):
        prov = hw.OsNativeProvider()
        dmi = {"sys_vendor": "Dell Inc.", "product_name": "R650",
               "product_serial": "ABC123", "product_uuid": "uuid-1",
               "bios_version": "1.2.3"}
        orig = hw.OsNativeProvider._dmi
        hw.OsNativeProvider._dmi = staticmethod(
            lambda f: dmi.get(f))
        try:
            ok, data, detail = prov.collect("inventory")
        finally:
            hw.OsNativeProvider._dmi = orig
        self.assertTrue(ok)
        self.assertEqual(data["manufacturer"], "Dell Inc.")
        self.assertEqual(data["serial"], "ABC123")
        self.assertEqual(data["product_uuid"], "uuid-1")
        self.assertEqual(detail, "dmi/procfs")

    def test_thermal_from_hwmon(self):
        prov = hw.OsNativeProvider()
        orig = hw.OsNativeProvider._hwmon_readings
        hw.OsNativeProvider._hwmon_readings = lambda self=None: iter([
            ("coretemp", "Package id 0", "temp", 45000.0),
            ("nct6775", "fan1", "fan", 1200.0)])
        try:
            ok, data, _ = prov.collect("thermal")
            ok2, sdata, _ = prov.collect("sensors")
        finally:
            hw.OsNativeProvider._hwmon_readings = orig
        self.assertTrue(ok)
        self.assertEqual(data["temperatures"][0]["celsius"], 45000.0)
        self.assertTrue(ok2)
        kinds = {s["kind"] for s in sdata["sensors"]}
        self.assertIn("fan", kinds)

    def test_hwmon_empty_reports_unsupported(self):
        prov = hw.OsNativeProvider()
        orig = hw.OsNativeProvider._hwmon_readings
        hw.OsNativeProvider._hwmon_readings = lambda self=None: iter([])
        try:
            ok, _, detail = prov.collect("thermal")
        finally:
            hw.OsNativeProvider._hwmon_readings = orig
        self.assertFalse(ok)


class ZeroIpmiProofTest(unittest.TestCase):
    """Acceptance: the agent hardware path must contain ZERO IPMI of any
    kind — in-band open-driver and every network transport are retired;
    BMC-facing data is collected out-of-band by the management-side
    FreeIPMI collector.  Scans module source; docstrings are exempt."""

    def test_no_network_tokens_in_code_literals(self):
        import ast
        src = os.path.join(os.path.dirname(hw.__file__), "hardware.py")
        with open(src) as f:
            tree = ast.parse(f.read())
        doc_ids = set()
        for node in ast.walk(tree):
            body = getattr(node, "body", None)
            if isinstance(body, list) and body and \
                    isinstance(body[0], ast.Expr) and \
                    isinstance(getattr(body[0], "value", None), ast.Str):
                doc_ids.add(id(body[0].value))
        banned = ("lanplus", "lan_plus", "redfish", '"-h"', "'-h'", "-h ",
                  "ipmitool", "open driver", "-i open", '"/dev/ipmi"',
                  "'/dev/ipmi'")
        for node in ast.walk(tree):
            if isinstance(node, ast.Str) and id(node) not in doc_ids:
                low = node.s.lower()
                for tok in banned:
                    self.assertNotIn(
                        tok, low,
                        "banned transport token %r in literal %r"
                        % (tok, node.s))

    def test_no_ipmi_anywhere(self):
        src = os.path.join(os.path.dirname(hw.__file__), "hardware.py")
        with open(src) as f:
            lines = f.read().splitlines()
        # Blank out comments and triple-quoted docstring lines — they
        # document the retirement.  What remains must contain no IPMI.
        out = []
        in_doc = False
        for line in lines:
            n = line.count('"""')
            if in_doc:
                if n >= 1:
                    in_doc = False
                continue
            if n >= 2:
                continue  # single-line docstring
            if n == 1:
                in_doc = True
                continue
            if line.lstrip().startswith("#"):
                continue
            out.append(line)
        code = "\n".join(out)
        self.assertNotIn("ipmitool", code)
        self.assertNotIn("/dev/ipmi", code)
        self.assertNotIn("ipmi_si", code)

    def test_no_retired_transport_symbols(self):
        self.assertFalse(hasattr(hw, "RedfishInbandProvider"))
        self.assertFalse(hasattr(hw, "REDFISH_INBAND_CANDIDATES"))
        self.assertFalse(hasattr(hw, "IpmiInbandProvider"))
        self.assertFalse(hasattr(hw, "ipmi_chassis_power"))
        src = os.path.join(os.path.dirname(hw.__file__), "hardware.py")
        with open(src) as f:
            text = f.read()
        self.assertNotIn("urllib", text)
        self.assertNotIn("ssl.", text)
        self.assertNotIn("COPS_REDFISH", text)

    def test_module_docstring_documents_os_native_only(self):
        self.assertIn("NO IPMI path", hw.__doc__)
        self.assertIn("out-of-band", hw.__doc__)


class ProfileGatingTest(unittest.TestCase):
    def test_hardware_endpoints_gated_by_collector(self):
        cfg = cfg_mod.AgentConfig.__new__(cfg_mod.AgentConfig)
        cfg.profile = "cpu"
        self.assertTrue(cfg.endpoint_enabled("/api/v1/hardware"))
        # `auto` (unresolved — e.g. a VM guest pending detection) runs
        # the generic collector floor: os-native hardware stays (it
        # degrades honestly on guests).
        cfg.profile = "auto"
        self.assertTrue(cfg.endpoint_enabled("/api/v1/hardware"))

    def test_capabilities_advertise_hardware(self):
        cfg = cfg_mod.AgentConfig.__new__(cfg_mod.AgentConfig)
        cfg.profile = "cpu"
        caps = cfg.capabilities()
        self.assertIn("hardware.read", caps)
        self.assertNotIn("hardware.sel", caps)
        cfg.profile = "auto"
        # hardware capability stays (honest-degrade collector) on the
        # unresolved generic floor too.
        self.assertIn("hardware.read", cfg.capabilities())


if __name__ == "__main__":
    unittest.main()

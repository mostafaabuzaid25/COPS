#!/usr/bin/env python3
"""Tests for the in-band hardware provider chain.

Covers: provider ordering (OS-native first, in-band IPMI second),
per-capability provenance, normalized availability states, the
in-band chassis power action, profile gating, and — critically —
proof that the hardware path contains ZERO network IPMI, LANPLUS,
and ZERO Redfish (retired transports).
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
        ipmi = FakeProvider("ipmi_inband", caps={
            "sel": {"raw": "sel rows"}, "power": {"state": "on"},
            "inventory": {"model": "Y"}})
        col = hw.HardwareCollector(providers=[osn, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["inventory", "power", "sel"])
        # os_native wins inventory; IPMI covers what os_native lacks
        self.assertEqual(out["capabilities"]["inventory"]["source"],
                         "os_native")
        self.assertEqual(out["capabilities"]["power"]["source"],
                         "ipmi_inband")
        self.assertEqual(out["capabilities"]["sel"]["source"],
                         "ipmi_inband")
        self.assertEqual(
            out["capabilities"]["sel"]["provenance"]["transport"], "fake")

    def test_detect_failure_skips_provider(self):
        dead = FakeProvider("os_native", available=False,
                            caps={"health": {}})
        ipmi = FakeProvider("ipmi_inband", caps={"health": {"bmc": {}}})
        col = hw.HardwareCollector(providers=[dead, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["health"])
        self.assertEqual(out["capabilities"]["health"]["source"],
                         "ipmi_inband")
        self.assertEqual(dead.calls, [])
        meta = {p["name"]: p for p in out["providers"]}
        self.assertEqual(meta["os_native"]["state"],
                         hw.STATE_COMMAND_FAILED)
        self.assertFalse(meta["os_native"]["detected"])

    def test_collect_failure_falls_through_to_next_provider(self):
        osn = FakeProvider("os_native",
                           caps={"sensors": {"sensors": []}},
                           fail_caps=("sensors",))
        ipmi = FakeProvider("ipmi_inband",
                            caps={"sensors": {"raw": "sdr"}})
        col = hw.HardwareCollector(providers=[osn, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["sensors"])
        self.assertEqual(out["capabilities"]["sensors"]["source"],
                         "ipmi_inband")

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
            providers=[FakeProvider("ipmi_inband",
                                    caps={"fru": {"serial": "X"}})],
            environ={"COPS_HARDWARE_TTL": "0"})
        cap = col.collect(["fru"])["capabilities"]["fru"]
        prov = cap["provenance"]
        self.assertEqual(prov["provider"], "ipmi_inband")
        self.assertIn("transport", prov)
        self.assertIn("detail", prov)

    def test_cache_ttl(self):
        prov = FakeProvider("ipmi_inband", caps={"health": {}})
        col = hw.HardwareCollector(providers=[prov],
                                   environ={"COPS_HARDWARE_TTL": "3600"})
        col.collect()
        first = len(prov.calls)
        self.assertEqual(first, len(hw.HARDWARE_CAPABILITIES))
        col.collect()
        self.assertEqual(len(prov.calls), first)  # cache hit, no re-collect

    def test_default_provider_chain_has_no_redfish(self):
        col = hw.HardwareCollector(environ={"COPS_HARDWARE_TTL": "0"})
        names = [p.name for p in col._providers]
        self.assertEqual(names, ["os_native", "ipmi_inband"])
        self.assertNotIn("redfish_inband", names)


class IpmiInbandTest(unittest.TestCase):
    def test_commands_use_open_interface_only(self):
        prov = hw.IpmiInbandProvider()
        calls = []

        def fake_run(cmd, timeout, **kw):
            calls.append(cmd)
            return 0, "Power is on", ""

        orig_run, orig_have = hw.run, hw.have
        orig_devstate = hw._ipmi_device_state
        hw.run = fake_run
        hw.have = lambda c: True
        hw._ipmi_device_state = lambda: (hw.STATE_AVAILABLE, "dev ok")
        try:
            state, _ = prov.detect()
            self.assertEqual(state, hw.STATE_AVAILABLE)
            for cap in prov._CMDS:
                prov.collect(cap)
        finally:
            hw.run, hw.have = orig_run, orig_have
            hw._ipmi_device_state = orig_devstate
        for cmd in calls:
            self.assertIn("-I", cmd)
            idx = cmd.index("-I")
            self.assertEqual(cmd[idx + 1], "open")
            # hard ban: no remote interface flags anywhere
            for banned in ("lanplus", "lan", "-h", "-u", "-p"):
                self.assertNotIn(banned, [c.lower() for c in cmd])
                self.assertNotIn(banned, cmd)

    def test_detect_without_ipmitool(self):
        orig = hw.have
        hw.have = lambda c: False
        try:
            state, detail = hw.IpmiInbandProvider().detect()
        finally:
            hw.have = orig
        self.assertEqual(state, hw.STATE_TOOL_MISSING)

    def test_detect_without_device(self):
        orig_have, orig_devstate = hw.have, hw._ipmi_device_state
        hw.have = lambda c: True
        hw._ipmi_device_state = lambda: (hw.STATE_DEVICE_MISSING,
                                         "no /dev/ipmi*")
        try:
            state, _ = hw.IpmiInbandProvider().detect()
        finally:
            hw.have, hw._ipmi_device_state = orig_have, orig_devstate
        self.assertEqual(state, hw.STATE_DEVICE_MISSING)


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


class ChassisPowerActionTest(unittest.TestCase):
    def test_action_allowlist(self):
        ok, data, _ = hw.ipmi_chassis_power("reboot")
        self.assertFalse(ok)
        self.assertEqual(data["state"], hw.STATE_NOT_SUPPORTED)
        ok, data, _ = hw.ipmi_chassis_power("")
        self.assertFalse(ok)
        self.assertEqual(data["state"], hw.STATE_NOT_SUPPORTED)
        ok, data, _ = hw.ipmi_chassis_power("status; rm -rf /")
        self.assertFalse(ok)
        self.assertEqual(data["state"], hw.STATE_NOT_SUPPORTED)

    def test_tool_missing(self):
        orig = hw.have
        hw.have = lambda c: False
        try:
            ok, data, detail = hw.ipmi_chassis_power("off")
        finally:
            hw.have = orig
        self.assertFalse(ok)
        self.assertEqual(data["state"], hw.STATE_TOOL_MISSING)

    def test_device_missing(self):
        orig_have, orig_dev = hw.have, hw._ipmi_device_state
        hw.have = lambda c: True
        hw._ipmi_device_state = lambda: (hw.STATE_DEVICE_MISSING, "gone")
        try:
            ok, data, _ = hw.ipmi_chassis_power("off")
        finally:
            hw.have, hw._ipmi_device_state = orig_have, orig_dev
        self.assertFalse(ok)
        self.assertEqual(data["state"], hw.STATE_DEVICE_MISSING)

    def test_power_off_invokes_open_interface(self):
        calls = []

        def fake_run(cmd, timeout, **kw):
            calls.append(cmd)
            return 0, "Chassis Power Control: Down/Off", ""

        orig_run, orig_have, orig_dev = hw.run, hw.have, hw._ipmi_device_state
        hw.run = fake_run
        hw.have = lambda c: True
        hw._ipmi_device_state = lambda: (hw.STATE_AVAILABLE, "dev ok")
        try:
            ok, data, detail = hw.ipmi_chassis_power("off")
        finally:
            hw.run, hw.have, hw._ipmi_device_state = \
                orig_run, orig_have, orig_dev
        self.assertTrue(ok)
        self.assertEqual(calls[0][:4], ["ipmitool", "-I", "open", "chassis"])
        self.assertEqual(calls[0][-1], "off")

    def test_failure_state_classified(self):
        def fake_run(cmd, timeout, **kw):
            return 124, "", "timeout"

        orig_run, orig_have, orig_dev = hw.run, hw.have, hw._ipmi_device_state
        hw.run = fake_run
        hw.have = lambda c: True
        hw._ipmi_device_state = lambda: (hw.STATE_AVAILABLE, "dev ok")
        try:
            ok, data, _ = hw.ipmi_chassis_power("reset")
        finally:
            hw.run, hw.have, hw._ipmi_device_state = \
                orig_run, orig_have, orig_dev
        self.assertFalse(ok)
        self.assertEqual(data["state"], hw.STATE_TIMEOUT)


class ZeroNetworkTransportProofTest(unittest.TestCase):
    """Acceptance: the hardware path must never invoke network IPMI and
    must contain ZERO Redfish (retired).  Scans module source for banned
    constructs; docstrings are exempt because they document the ban."""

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
        banned = ("lanplus", "lan_plus", "redfish", '"-h"', "'-h'", "-h ")
        for node in ast.walk(tree):
            if isinstance(node, ast.Str) and id(node) not in doc_ids:
                low = node.s.lower()
                for tok in banned:
                    self.assertNotIn(
                        tok, low,
                        "banned transport token %r in literal %r"
                        % (tok, node.s))

    def test_no_network_bmc_address_usage(self):
        import re
        src = os.path.join(os.path.dirname(hw.__file__), "hardware.py")
        with open(src) as f:
            text = f.read()
        for m in re.finditer(r"ipmitool[^\n]*", text):
            line = m.group(0)
            self.assertNotIn("-H", line)
            self.assertNotIn("lanplus", line.lower())

    def test_no_retired_transport_symbols(self):
        self.assertFalse(hasattr(hw, "RedfishInbandProvider"))
        self.assertFalse(hasattr(hw, "REDFISH_INBAND_CANDIDATES"))
        src = os.path.join(os.path.dirname(hw.__file__), "hardware.py")
        with open(src) as f:
            text = f.read()
        self.assertNotIn("urllib", text)
        self.assertNotIn("ssl.", text)
        self.assertNotIn("COPS_REDFISH", text)

    def test_module_docstring_documents_in_band_only(self):
        self.assertIn("NO network BMC transport", hw.__doc__)
        self.assertIn("lanplus", hw.__doc__.lower())


class ProfileGatingTest(unittest.TestCase):
    def test_hardware_endpoints_gated_by_collector(self):
        cfg = cfg_mod.AgentConfig.__new__(cfg_mod.AgentConfig)
        cfg.profile = "compute"
        self.assertTrue(cfg.endpoint_enabled("/api/v1/hardware"))
        self.assertTrue(cfg.endpoint_enabled("/api/v1/hardware/power"))
        # vm-guest keeps the os-native hardware collector (it degrades
        # honestly on guests) but drops the in-band IPMI assumption —
        # the gated surface is SEL, not /api/v1/hardware.
        cfg.profile = "vm-guest"
        self.assertTrue(cfg.endpoint_enabled("/api/v1/hardware"))
        self.assertFalse(cfg.endpoint_enabled("/api/v1/sel"))

    def test_capabilities_advertise_hardware(self):
        cfg = cfg_mod.AgentConfig.__new__(cfg_mod.AgentConfig)
        cfg.profile = "compute"
        caps = cfg.capabilities()
        self.assertIn("hardware.read", caps)
        self.assertIn("hardware.sel", caps)
        cfg.profile = "vm-guest"
        # hardware capability stays (honest-degrade collector); the ipmi
        # SEL capabilities are what vm-guest drops.
        self.assertIn("hardware.read", cfg.capabilities())
        self.assertNotIn("sel.read", cfg.capabilities())


if __name__ == "__main__":
    unittest.main()

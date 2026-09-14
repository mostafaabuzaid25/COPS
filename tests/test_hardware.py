#!/usr/bin/env python3
"""Tests for the in-band hardware provider chain (Phase 2).

Covers: provider ordering (Redfish first), per-capability provenance,
IPMI fallback, profile gating, and — critically — proof that the new
Target Agent hardware path contains ZERO network IPMI / LANPLUS.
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
        return self._avail, "fake-%s" % self.name

    def collect(self, capability):
        self.calls.append(capability)
        if capability in self._fail:
            return False, None, "fake failure"
        data = self._caps.get(capability)
        if data is None:
            return False, None, "unsupported"
        return True, data, "fake detail"


class CollectorChainTest(unittest.TestCase):
    def test_redfish_first_then_ipmi_fallback(self):
        red = FakeProvider("redfish_inband", caps={
            "health": {"system": {"health": "OK"}},
            "power": {"power_state": "On"}})
        ipmi = FakeProvider("ipmi_inband", caps={
            "sel": {"raw": "sel rows"}, "power": {"state": "on"}})
        col = hw.HardwareCollector(providers=[red, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["health", "power", "sel"])
        self.assertEqual(out["capabilities"]["health"]["source"],
                         "redfish_inband")
        self.assertEqual(out["capabilities"]["power"]["source"],
                         "redfish_inband")
        # sel only exists on ipmi -> fallback provider used
        self.assertEqual(out["capabilities"]["sel"]["source"],
                         "ipmi_inband")
        self.assertEqual(
            out["capabilities"]["sel"]["provenance"]["transport"], "fake")

    def test_detect_failure_skips_provider(self):
        dead = FakeProvider("redfish_inband", available=False,
                            caps={"health": {}})
        ipmi = FakeProvider("ipmi_inband", caps={"health": {"bmc": {}}})
        col = hw.HardwareCollector(providers=[dead, ipmi],
                                   environ={"COPS_HARDWARE_TTL": "0"})
        out = col.collect(["health"])
        self.assertEqual(out["capabilities"]["health"]["source"],
                         "ipmi_inband")
        self.assertEqual(dead.calls, [])

    def test_collect_failure_falls_through_to_next_provider(self):
        red = FakeProvider("redfish_inband",
                           caps={"sensors": {"sensors": []}},
                           fail_caps=("sensors",))
        ipmi = FakeProvider("ipmi_inband",
                            caps={"sensors": {"raw": "sdr"}})
        col = hw.HardwareCollector(providers=[red, ipmi],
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
        self.assertFalse(out["capabilities"]["health"]["ok"])

    def test_provenance_fields_present(self):
        col = hw.HardwareCollector(
            providers=[FakeProvider("redfish_inband",
                                    caps={"fru": {"serial": "X"}})],
            environ={"COPS_HARDWARE_TTL": "0"})
        cap = col.collect(["fru"])["capabilities"]["fru"]
        prov = cap["provenance"]
        self.assertEqual(prov["provider"], "redfish_inband")
        self.assertIn("transport", prov)
        self.assertIn("detail", prov)

    def test_cache_ttl(self):
        prov = FakeProvider("redfish_inband", caps={"health": {}})
        col = hw.HardwareCollector(providers=[prov],
                                   environ={"COPS_HARDWARE_TTL": "3600"})
        col.collect()
        first = len(prov.calls)
        self.assertEqual(first, len(hw.HARDWARE_CAPABILITIES))
        col.collect()
        self.assertEqual(len(prov.calls), first)  # cache hit, no re-collect


class IpmiInbandTest(unittest.TestCase):
    def test_commands_use_open_interface_only(self):
        prov = hw.IpmiInbandProvider()
        calls = []

        def fake_run(cmd, timeout, **kw):
            calls.append(cmd)
            return 0, "Power is on", ""

        orig_run, orig_have = hw.run, hw.have
        hw.run = fake_run
        hw.have = lambda c: True
        try:
            self.assertTrue(prov.detect()[0])
            for cap in prov._CMDS:
                prov.collect(cap)
        finally:
            hw.run, hw.have = orig_run, orig_have
        for cmd in calls:
            self.assertIn("-I", cmd)
            idx = cmd.index("-I")
            self.assertEqual(cmd[idx + 1], "open")
            # hard ban: no remote interface flags anywhere
            for banned in ("lanplus", "lan", "-H", "-U", "-P"):
                self.assertNotIn(banned, [c.lower() for c in cmd])
                self.assertNotIn(banned, cmd)

    def test_detect_without_ipmitool(self):
        orig = hw.have
        hw.have = lambda c: False
        try:
            ok, detail = hw.IpmiInbandProvider().detect()
        finally:
            hw.have = orig
        self.assertFalse(ok)


class RedfishInbandTest(unittest.TestCase):
    def _provider(self, tree, base="https://169.254.0.17"):
        p = hw.RedfishInbandProvider(environ={})
        p._base = base
        p._paths = tree
        p._detail = "test"
        self._tree = tree
        # _get(url) -> look up url path in fake tree
        docs = {}

        def index(node):
            if isinstance(node, dict):
                link = node.get("@odata.id")
                if link:
                    docs[base + link] = node
                for v in node.values():
                    index(v)
            elif isinstance(node, list):
                for v in node:
                    index(v)

        index(tree)

        def fake_get(url, timeout=8):
            if url == base + "/redfish/v1":
                return tree
            return docs[url]

        p._get = fake_get
        return p

    def test_service_tree_walk(self):
        tree = {
            "Id": "root", "Name": "Redfish",
            "Systems": {"@odata.id": "/redfish/v1/Systems"},
            "Chassis": {"@odata.id": "/redfish/v1/Chassis"},
            "Managers": {"@odata.id": "/redfish/v1/Managers"},
            "/redfish/v1/Systems": {
                "@odata.id": "/redfish/v1/Systems",
                "Members": [{"@odata.id": "/redfish/v1/Systems/1"}]},
            "/redfish/v1/Systems/1": {
                "@odata.id": "/redfish/v1/Systems/1",
                "PowerState": "On",
                "Status": {"Health": "OK", "State": "Enabled"},
                "Manufacturer": "Dell", "Model": "R650",
                "SerialNumber": "ABC123",
                "ProcessorSummary": {"Count": 2, "Model": "Xeon"},
                "MemorySummary": {"TotalSystemMemoryGiB": 512},
                "Processors": {"@odata.id": "/redfish/v1/Systems/1/Proc"},
                "Memory": {"@odata.id": "/redfish/v1/Systems/1/Mem"},
                "/redfish/v1/Systems/1/Proc": {
                    "@odata.id": "/redfish/v1/Systems/1/Proc",
                    "Members": []},
                "/redfish/v1/Systems/1/Mem": {
                    "@odata.id": "/redfish/v1/Systems/1/Mem",
                    "Members": [{"@odata.id": "/dimm1"},
                                {"@odata.id": "/dimm2"}]}},
            "/redfish/v1/Managers": {
                "@odata.id": "/redfish/v1/Managers",
                "Members": [{"@odata.id": "/redfish/v1/Managers/1"}]},
            "/redfish/v1/Managers/1": {
                "@odata.id": "/redfish/v1/Managers/1",
                "ManagerType": "BMC", "FirmwareVersion": "6.10",
                "Status": {"Health": "OK"},
                "EthernetInterfaces": {"@odata.id": "/eth"}},
        }
        p = self._provider(tree)
        ok, data, _ = p.collect("health")
        self.assertTrue(ok)
        self.assertEqual(data["system"]["health"], "OK")
        self.assertEqual(data["bmc"]["firmware"], "6.10")
        ok, inv, _ = p.collect("inventory")
        self.assertTrue(ok)
        self.assertEqual(inv["serial"], "ABC123")
        self.assertEqual(inv["dimms"], 2)
        ok, pw, _ = p.collect("power")
        self.assertTrue(ok)
        self.assertEqual(pw["power_state"], "On")
        ok, mgmt, _ = p.collect("management")
        self.assertTrue(ok)
        self.assertEqual(mgmt["bmc"]["type"], "BMC")

    def test_link_local_tls_context_unverified(self):
        p = hw.RedfishInbandProvider(environ={})
        ctx = p._ctx("169.254.0.17")
        self.assertEqual(ctx.verify_mode, __import__("ssl").CERT_NONE)
        self.assertFalse(ctx.check_hostname)

    def test_explicit_url_wins(self):
        p = hw.RedfishInbandProvider(
            environ={"COPS_REDFISH_INBAND_URL": "https://10.0.0.9"})
        seen = []

        def fake_try(base):
            seen.append(base)
            return {"Systems": {"@odata.id": "/x"}}

        p._try_base = fake_try
        base, root = p._discover()
        self.assertEqual(base, "https://10.0.0.9")
        self.assertEqual(seen, ["https://10.0.0.9"])


class ZeroLanplusProofTest(unittest.TestCase):
    """The acceptance test: the new hardware path must never invoke
    network IPMI.  Scans the module source for banned constructs."""

    def test_no_lanplus_anywhere_in_module(self):
        """Every string literal in code (docstrings exempt — they document
        the ban) must be free of network-IPMI constructs."""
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
        banned = ("lanplus", "lan_plus", '"-h"', "'-h'", "-h ")
        for node in ast.walk(tree):
            if isinstance(node, ast.Str) and id(node) not in doc_ids:
                low = node.s.lower()
                for tok in banned:
                    self.assertNotIn(
                        tok, low,
                        "banned network-IPMI token %r in literal %r"
                        % (tok, node.s))

    def test_no_network_bmc_address_usage(self):
        import re
        src = os.path.join(os.path.dirname(hw.__file__), "hardware.py")
        with open(src) as f:
            text = f.read()
        # only '-I open' invocations allowed; no -H host args to ipmitool
        for m in re.finditer(r"ipmitool[^\n]*", text):
            line = m.group(0)
            self.assertNotIn("-H", line)
            self.assertNotIn("lanplus", line.lower())

    def test_module_docstring_documents_in_band_only(self):
        self.assertIn("NO network IPMI", hw.__doc__)
        self.assertIn("lanplus", hw.__doc__.lower())


class ProfileGatingTest(unittest.TestCase):
    def test_hardware_endpoints_gated_by_collector(self):
        cfg = cfg_mod.AgentConfig.__new__(cfg_mod.AgentConfig)
        cfg.profile = "compute"
        self.assertTrue(cfg.endpoint_enabled("/api/v1/hardware"))
        self.assertTrue(cfg.endpoint_enabled("/api/v1/hardware/power"))
        cfg.profile = "vm-guest"  # no hardware collector
        self.assertFalse(cfg.endpoint_enabled("/api/v1/hardware"))
        self.assertFalse(cfg.endpoint_enabled("/api/v1/hardware/sel"))

    def test_capabilities_advertise_hardware(self):
        cfg = cfg_mod.AgentConfig.__new__(cfg_mod.AgentConfig)
        cfg.profile = "compute"
        caps = cfg.capabilities()
        self.assertIn("hardware.read", caps)
        self.assertIn("hardware.sel", caps)
        cfg.profile = "vm-guest"
        self.assertNotIn("hardware.read", cfg.capabilities())


if __name__ == "__main__":
    unittest.main()

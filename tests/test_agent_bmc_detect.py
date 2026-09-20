#!/usr/bin/env python3
"""Agent BMC-IP detection tests — in-band ipmitool parsing + cache.

Run: python3 tests/test_agent_bmc_detect.py
No privileged operation is ever executed — ipmitool is stubbed.
"""

import json
import os
import sys
import tempfile
import time
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import bmc_detect  # noqa: E402


LAN_PRINT = """\
Set in Progress         : Set Complete
Auth Type Support       : NONE MD2 MD5 PASSWORD
IP Address Source       : Static Address
IP Address              : 10.0.223.44
Subnet Mask             : 255.255.255.0
MAC Address             : aa:bb:cc:dd:ee:ff
"""

LAN_PRINT_DHCP = LAN_PRINT.replace("Static Address", "DHCP Address")
LAN_PRINT_ZERO = LAN_PRINT.replace("10.0.223.44", "0.0.0.0")
LAN_PRINT_BAD = LAN_PRINT.replace("10.0.223.44", "not-an-ip")


class BmcDetectTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-bmc-")
        self._run = bmc_detect.run
        self._have = bmc_detect.have
        bmc_detect.have = lambda cmd: cmd == "ipmitool"

    def tearDown(self):
        bmc_detect.run = self._run
        bmc_detect.have = self._have

    def stub_run(self, out=None, rc=0):
        def _run(argv, timeout=None, **kw):
            self.assertEqual(argv[:4],
                             ["ipmitool", "-I", "open", "lan"])
            return rc, out or "", ""
        bmc_detect.run = _run

    def test_lan_print_parses_ip_and_source(self):
        self.stub_run(LAN_PRINT)
        ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "10.0.223.44")
        self.assertIn("ipmi_inband", src)
        self.assertTrue(at)

    def test_dhcp_source_still_reports(self):
        self.stub_run(LAN_PRINT_DHCP)
        ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "10.0.223.44")

    def test_no_ipmitool_reports_empty(self):
        bmc_detect.have = lambda cmd: False
        ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertIsNone(ip)
        self.assertEqual(src, "")
        self.assertEqual(at, "")

    def test_zero_and_garbage_ips_rejected(self):
        self.stub_run(LAN_PRINT_ZERO)
        ip, _, _ = bmc_detect.detect_bmc_ip(self.dir)
        self.assertIsNone(ip)
        self.stub_run(LAN_PRINT_BAD)
        ip, _, _ = bmc_detect.detect_bmc_ip(self.dir)
        self.assertIsNone(ip)

    def test_failure_retries_sooner_than_success(self):
        # A failed detection must not pin identity for an hour.
        calls = []
        def _run(argv, timeout=None, **kw):
            calls.append(argv)
            return 1, "", "no device"
        bmc_detect.run = _run
        bmc_detect.detect_bmc_ip(self.dir)
        n = len(calls)
        bmc_detect.detect_bmc_ip(self.dir)  # within fail TTL -> cached
        self.assertEqual(len(calls), n)
        # Age the cache past the failure TTL and it re-probes.
        cache = os.path.join(self.dir, "bmc-ip.json")
        with open(cache) as fh:
            rec = json.load(fh)
        rec["checked_at"] = time.time() - bmc_detect.CACHE_FAIL_TTL - 1
        with open(cache, "w") as fh:
            json.dump(rec, fh)
        bmc_detect.detect_bmc_ip(self.dir)
        self.assertGreater(len(calls), n)

    def test_success_caches_for_ok_ttl(self):
        calls = []
        def _run(argv, timeout=None, **kw):
            calls.append(argv)
            return 0, LAN_PRINT, ""
        bmc_detect.run = _run
        bmc_detect.detect_bmc_ip(self.dir)
        n = len(calls)
        bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(len(calls), n, "cached hit must not re-probe")


if __name__ == "__main__":
    unittest.main(verbosity=2)

#!/usr/bin/env python3
"""Agent BMC-IP detection tests — cached in-band ``lan print`` only.

Run: python3 tests/test_agent_bmc_detect.py
Detection probes the node's own in-band IPMI channel (``ipmitool -I open
lan print``) — never a network probe or hostname guess — and caches the
result so heartbeats do not shell out every cycle.
"""

import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import bmc_detect  # noqa: E402

LAN_PRINT = """\
Set in Progress         : Set Complete
Auth Type Support       : NONE MD2 MD5 PASSWORD
IP Address Source       : Static Address
IP Address              : 192.168.191.77
Subnet Mask             : 255.255.255.0
MAC Address             : aa:bb:cc:dd:ee:ff
"""


class BmcDetectTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-bmc-")
        self.cache = os.path.join(self.dir, "bmc-ip.json")

    def _patch_probe(self, rc=0, out=LAN_PRINT, have_ipmitool=True):
        """Patch the exec helpers; returns (ctx, run_mock) — patch.multiple
        only yields auto-created mocks, so the reference is kept directly."""
        run_mock = mock.Mock(return_value=(rc, out, ""))
        ctx = mock.patch.multiple(
            bmc_detect,
            have=mock.Mock(return_value=have_ipmitool),
            run=run_mock)
        return ctx, run_mock

    def test_no_ipmitool_reports_empty(self):
        ctx, _ = self._patch_probe(have_ipmitool=False)
        with ctx:
            ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertIsNone(ip)
        self.assertEqual(src, "")
        self.assertEqual(at, "")

    def test_lan_print_detects_ip(self):
        ctx, run_mock = self._patch_probe()
        with ctx:
            ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "192.168.191.77")
        self.assertEqual(src, "ipmi_inband:lan_print")
        self.assertTrue(at)
        run_mock.assert_called_once_with(
            ["ipmitool", "-I", "open", "lan", "print"], timeout=15)

    def test_invalid_ip_is_rejected(self):
        for bad in ("0.0.0.0", "127.0.0.1", "not-an-ip", ""):
            if os.path.exists(self.cache):
                os.unlink(self.cache)
            out = LAN_PRINT.replace("192.168.191.77", bad or " ")
            ctx, _ = self._patch_probe(out=out)
            with ctx:
                ip, _, _ = bmc_detect.detect_bmc_ip(self.dir)
            self.assertIsNone(ip, bad)

    def test_probe_failure_reports_empty_and_writes_fail_cache(self):
        ctx, _ = self._patch_probe(rc=1, out="")
        with ctx:
            ip, src, _ = bmc_detect.detect_bmc_ip(self.dir)
        self.assertIsNone(ip)
        self.assertEqual(src, "")
        with open(self.cache) as fh:
            rec = json.load(fh)
        self.assertIsNone(rec["bmc_ip"])

    def test_fresh_cache_short_circuits_probe(self):
        rec = {"bmc_ip": "10.0.223.44", "source": "ipmi_inband:lan_print",
               "detected_at": "2026-01-01T00:00:00Z",
               "checked_at": time.time()}
        with open(self.cache, "w") as fh:
            json.dump(rec, fh)
        ctx, run_mock = self._patch_probe()
        with ctx:
            ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "10.0.223.44")
        self.assertIn("ipmi_inband", src)
        run_mock.assert_not_called()

    def test_expired_success_cache_reprobes(self):
        rec = {"bmc_ip": "10.0.223.44", "source": "ipmi_inband:lan_print",
               "detected_at": "2026-01-01T00:00:00Z",
               "checked_at": time.time() - bmc_detect.CACHE_OK_TTL - 1}
        with open(self.cache, "w") as fh:
            json.dump(rec, fh)
        ctx, run_mock = self._patch_probe()
        with ctx:
            ip, _, _ = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "192.168.191.77")
        run_mock.assert_called()

    def test_failure_retries_sooner_than_success(self):
        ctx, _ = self._patch_probe(have_ipmitool=False)
        with ctx:
            bmc_detect.detect_bmc_ip(self.dir)
        with open(self.cache) as fh:
            rec = json.load(fh)
        self.assertIsNone(rec["bmc_ip"])
        # A fail-cache entry is fresh only for CACHE_FAIL_TTL — simulate
        # just past it: the next call must probe again.
        rec["checked_at"] = time.time() - bmc_detect.CACHE_FAIL_TTL - 1
        with open(self.cache, "w") as fh:
            json.dump(rec, fh)
        ctx, _ = self._patch_probe()
        with ctx:
            ip, _, _ = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "192.168.191.77")

    def test_channel_fallback_on_default_failure(self):
        calls = []

        def _run(argv, timeout=15):
            calls.append(argv)
            if len(argv) == 5:
                return 1, "", "err"
            return 0, LAN_PRINT, ""

        with mock.patch.multiple(
                bmc_detect, have=mock.Mock(return_value=True),
                run=mock.Mock(side_effect=_run)):
            ip, _, _ = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "192.168.191.77")
        self.assertEqual(calls[1][-1], "1")


if __name__ == "__main__":
    unittest.main(verbosity=2)

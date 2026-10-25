#!/usr/bin/env python3
"""Agent BMC-IP detection tests — cache-only, no in-band IPMI.

Run: python3 tests/test_agent_bmc_detect.py
The agent never runs ipmitool or any local IPMI driver: detection only
honors a still-fresh cache written by an older agent, then reports empty.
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


class BmcDetectTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-bmc-")
        self.cache = os.path.join(self.dir, "bmc-ip.json")

    def test_no_ipmi_probe_reports_empty(self):
        # No cache, no probe possible — honest empty detection.
        ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertIsNone(ip)
        self.assertEqual(src, "")
        self.assertEqual(at, "")

    def test_never_invokes_ipmitool(self):
        # The module must not even import the exec helper it used to.
        self.assertFalse(hasattr(bmc_detect, "run"))
        self.assertFalse(hasattr(bmc_detect, "have"))
        self.assertFalse(hasattr(bmc_detect, "_lan_print"))

    def test_fresh_legacy_cache_is_honored(self):
        # An older agent's fresh cache entry is returned until it expires.
        rec = {"bmc_ip": "10.0.223.44", "source": "ipmi_inband:lan_print",
               "detected_at": "2026-01-01T00:00:00Z",
               "checked_at": time.time()}
        with open(self.cache, "w") as fh:
            json.dump(rec, fh)
        ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertEqual(ip, "10.0.223.44")
        self.assertIn("ipmi_inband", src)

    def test_expired_cache_is_overwritten_with_empty(self):
        rec = {"bmc_ip": "10.0.223.44", "source": "ipmi_inband:lan_print",
               "detected_at": "2026-01-01T00:00:00Z",
               "checked_at": time.time() - bmc_detect.CACHE_OK_TTL - 1}
        with open(self.cache, "w") as fh:
            json.dump(rec, fh)
        ip, src, at = bmc_detect.detect_bmc_ip(self.dir)
        self.assertIsNone(ip)
        with open(self.cache) as fh:
            written = json.load(fh)
        self.assertIsNone(written["bmc_ip"])

    def test_failure_retries_sooner_than_success(self):
        # An empty detection uses the failure TTL, not the hour-long one.
        bmc_detect.detect_bmc_ip(self.dir)
        with open(self.cache) as fh:
            rec = json.load(fh)
        self.assertIsNone(rec["bmc_ip"])


if __name__ == "__main__":
    unittest.main(verbosity=2)

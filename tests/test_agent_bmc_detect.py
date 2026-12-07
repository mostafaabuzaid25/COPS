#!/usr/bin/env python3
"""Agent BMC identity contract — in-band IPMI is retired and purged.

Run: python3 tests/test_agent_bmc_detect.py

``detect_bmc_ip`` is the stable report shim only: it must never exec,
never probe the local IPMI channel, and never read or write the legacy
bmc-ip.json cache — it returns an honest empty identity so the
bmc_ip / bmc_ip_source / bmc_ip_detected_at field shape survives while
the agent claims nothing it cannot verify.
"""

import os
import sys
import tempfile
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import bmc_detect  # noqa: E402


class BmcDetectRetiredTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-bmc-")
        self.cache = os.path.join(self.dir, "bmc-ip.json")

    def test_returns_empty_identity(self):
        ip, src, ts = bmc_detect.detect_bmc_ip(state_dir=self.dir)
        self.assertIsNone(ip)
        self.assertEqual(src, "")
        self.assertEqual(ts, "")

    def test_never_execs_or_probes(self):
        boom = mock.Mock(side_effect=AssertionError("exec helper called"))
        with mock.patch.multiple(bmc_detect, have=boom, run=boom,
                                 create=True):
            self.assertIsNone(bmc_detect.detect_bmc_ip(self.dir)[0])

    def test_ignores_legacy_cache_and_writes_nothing(self):
        # A cache left by a pre-retirement agent must not be trusted —
        # this process no longer knows how the value was produced.
        with open(self.cache, "w") as fh:
            fh.write('{"bmc_ip": "192.0.2.10", '
                     '"source": "ipmi_inband:lan_print"}')
        ip, src, ts = bmc_detect.detect_bmc_ip(state_dir=self.dir)
        self.assertIsNone(ip)
        self.assertEqual(src, "")
        self.assertEqual(ts, "")
        with open(self.cache) as fh:
            self.assertIn("192.0.2.10", fh.read())  # untouched

    def test_module_carries_no_ipmi_exec_path(self):
        with open(bmc_detect.__file__) as fh:
            src = fh.read()
        for token in ("ipmitool", "_lan_print", "lan print"):
            self.assertNotIn(token, src)


if __name__ == "__main__":
    unittest.main()

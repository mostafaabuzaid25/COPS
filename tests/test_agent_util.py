#!/usr/bin/env python3
"""Agent utilization contract tests — CPU delta, memory-used, warmup status.

Run: python3 tests/test_agent_util.py

Honest-status invariants under test:
  * an invalid /proc/stat interval (counter delta <= 0) yields None, never 0%;
  * the first collect_node() in a process is "warming_up", not a fabricated 0;
  * cpu_status is always one of ok / warming_up / error;
  * memory_used_pct is 100 * (1 - MemAvailable / MemTotal).
"""

import os
import sys
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import legacy  # noqa: E402
from cops_agent.collectors import system as sysmod  # noqa: E402

# Two consecutive /proc/stat reads: idle +50 over a +1000 total delta = 95%.
STAT_A = {"cpu": (100.0, 1000.0), "cpu0": (50.0, 500.0),
          "cpu1": (50.0, 500.0)}
STAT_B = {"cpu": (150.0, 2000.0), "cpu0": (60.0, 1000.0),
          "cpu1": (90.0, 1000.0)}
# Counter reset after a reboot — every delta is <= 0.
STAT_RESET = {"cpu": (90.0, 900.0), "cpu0": (40.0, 400.0),
              "cpu1": (50.0, 500.0)}

MEMINFO = """\
MemTotal:       16384000 kB
MemFree:         4096000 kB
MemAvailable:    8192000 kB
Buffers:          100000 kB
Cached:           200000 kB
SwapTotal:             0 kB
SwapFree:              0 kB
"""


class CpuDeltaTests(unittest.TestCase):
    def test_valid_delta(self):
        out = sysmod._cpu_util_delta(STAT_A, STAT_B)
        self.assertEqual(out["total"], 95.0)
        core = {c["core"]: c["pct"] for c in out["per_core"]}
        self.assertEqual(core["cpu0"], 98.0)
        self.assertEqual(core["cpu1"], 92.0)

    def test_invalid_interval_is_none_not_zero(self):
        out = sysmod._cpu_util_delta(STAT_B, STAT_RESET)
        self.assertIsNone(out["total"])
        for c in out["per_core"]:
            self.assertIsNone(c["pct"], c)

    def test_empty_first_read(self):
        self.assertEqual(sysmod._cpu_util_delta({}, STAT_A),
                         {"per_core": []})

    def test_genuine_zero_stays_zero(self):
        # Same counters twice — a REAL 0% measurement stays 0.0.
        idle = {"cpu": (200.0, 2000.0)}
        out = sysmod._cpu_util_delta(STAT_A, idle)
        # total delta +1000, idle delta +100 → 10% — and an exact-zero
        # interval is still reported as a number, not hidden.
        self.assertEqual(out["total"], 90.0)
        zero = sysmod._cpu_util_delta(
            {"cpu": (0.0, 1000.0)}, {"cpu": (1000.0, 2000.0)})
        self.assertEqual(zero["total"], 0.0)


class MeminfoTests(unittest.TestCase):
    def test_used_pct(self):
        self.assertEqual(sysmod._meminfo_used_pct(MEMINFO), 50.0)

    def test_missing_total(self):
        self.assertIsNone(sysmod._meminfo_used_pct("MemFree: 1 kB\n"))
        self.assertIsNone(sysmod._meminfo_used_pct(""))

    def test_full_utilization(self):
        self.assertEqual(sysmod._meminfo_used_pct(
            "MemTotal: 1000 kB\nMemAvailable: 0 kB\n"), 100.0)


class UtilizationBlockTests(unittest.TestCase):
    def setUp(self):
        legacy._PREV_PROC_STAT = None

    def _collect(self, stat):
        with mock.patch.object(sysmod, "_read_proc_stat",
                               return_value=stat), \
             mock.patch.object(sysmod, "_mem_used_pct",
                               return_value=42.5):
            return legacy._collect_utilization()

    def test_first_sample_warmup(self):
        util = self._collect(STAT_A)
        self.assertTrue(util["warmup"])
        self.assertEqual(util["cpu_status"], "warming_up")
        self.assertIsNone(util["cpu_utilization_pct"])
        self.assertEqual(util["memory_used_pct"], 42.5)
        self.assertTrue(util["sampled_at"])

    def test_second_sample_ok(self):
        self._collect(STAT_A)
        util = self._collect(STAT_B)
        self.assertFalse(util["warmup"])
        self.assertEqual(util["cpu_status"], "ok")
        self.assertEqual(util["cpu_utilization_pct"], 95.0)

    def test_counter_reset_is_error_not_zero(self):
        self._collect(STAT_B)
        util = self._collect(STAT_RESET)
        self.assertFalse(util["warmup"])
        self.assertEqual(util["cpu_status"], "error")
        self.assertIsNone(util["cpu_utilization_pct"])

    def test_empty_read_is_error(self):
        self._collect(STAT_A)
        util = self._collect({})
        self.assertEqual(util["cpu_status"], "error")
        # A failed read does not poison the baseline.
        util = self._collect(STAT_B)
        self.assertEqual(util["cpu_status"], "ok")
        self.assertEqual(util["cpu_utilization_pct"], 95.0)

    def test_collector_exception_is_error(self):
        with mock.patch.object(sysmod, "_read_proc_stat",
                               side_effect=RuntimeError("boom")):
            util = legacy._collect_utilization()
        self.assertEqual(util["cpu_status"], "error")
        self.assertIsNone(util["cpu_utilization_pct"])

    def test_status_vocabulary(self):
        util = self._collect(STAT_A)
        self.assertIn(util["cpu_status"], ("ok", "warming_up", "error"))


class CollectNodePayloadTests(unittest.TestCase):
    def setUp(self):
        legacy._PREV_PROC_STAT = None

    def _node(self, stat):
        fake_ipmi = {"power": "on", "power_status": 0}
        fake_ssh = {"status": 0, "stdout_b64": "", "stderr_b64": "",
                    "fallback": False}
        with mock.patch.object(legacy, "collect_ipmi",
                               return_value=dict(fake_ipmi)), \
             mock.patch.object(legacy, "collect_ssh",
                               return_value=dict(fake_ssh)), \
             mock.patch.object(legacy, "run",
                               return_value=(0, "node1.example\n", "")), \
             mock.patch.object(sysmod, "_read_proc_stat",
                               return_value=stat), \
             mock.patch.object(sysmod, "_mem_used_pct",
                               return_value=10.0):
            return legacy.collect_node("node1", "cpu")

    def test_payload_contract(self):
        rec = self._node(STAT_A)
        self.assertIn("utilization", rec)
        self.assertEqual(rec["cpu_status"], "warming_up")
        u = rec["utilization"]
        for key in ("cpu_utilization_pct", "memory_used_pct",
                    "sampled_at", "warmup", "cpu_status"):
            self.assertIn(key, u)
        self.assertTrue(u["warmup"])
        self.assertIsNone(u["cpu_utilization_pct"])

    def test_second_call_real_value(self):
        self._node(STAT_A)
        rec = self._node(STAT_B)
        self.assertEqual(rec["cpu_status"], "ok")
        self.assertEqual(rec["utilization"]["cpu_utilization_pct"], 95.0)
        self.assertEqual(rec["utilization"]["memory_used_pct"], 10.0)


if __name__ == "__main__":
    unittest.main(verbosity=2)

#!/usr/bin/env python3
"""Installer management-network selector tests — executes the REAL
Python selector heredoc embedded in packaging/agent-repo/install.sh
against fixture `ip`/`sysfs` inputs.

This is the regression suite for the live one-command failure:

    AttributeError: 'list' object has no attribute 'split'
    [cops-install] no repo key — mint one in Agent Management

Covers spec assertions 10 and 12:
  * raw-string/list variable separation (no AttributeError)
  * parsed interface/CIDR lists are correct
  * policy boolean: in_local AND in_policy AND interface_allowed AND
    interface_up AND not_disallowed_fabric
  * malformed CIDR fails closed: invalid_management_cidr
  * InfiniBand refused unless explicitly allowlisted

Run: python3 tests/test-install-netselect.py
"""

import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTALL = os.path.join(REPO, "packaging", "agent-repo", "install.sh")


def selector_source():
    """Extract the embedded python3 heredoc (<<'PYEOF' ... PYEOF) from
    install.sh so tests run the actual shipped code, not a copy."""
    src = open(INSTALL, "r", encoding="utf-8").read()
    m = re.search(r"<<'PYEOF'\n(.*?)\nPYEOF", src, re.S)
    if not m:
        raise AssertionError("selector heredoc not found in install.sh")
    return m.group(1)


SELECTOR = selector_source()

IP_ADDR_OUT = """\
2: eno1    inet 192.168.216.44/20 brd 192.168.223.255 scope global eno1
3: ens224    inet 10.20.0.5/24 brd 10.20.0.255 scope global ens224
4: ib0    inet 10.9.0.4/16 brd 10.9.255.255 scope global ib0
"""

IP_ADDR_SINGLE = """\
2: eno1    inet 192.168.216.44/20 brd 192.168.223.255 scope global eno1
"""


class SelectorCase(unittest.TestCase):
    """Run the real selector with a fixture `ip` binary + sysfs tree."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="netsel-")
        self.bindir = os.path.join(self.tmp, "bin")
        os.makedirs(self.bindir)
        # Fake sysfs: eno1/ens224 ethernet up, ib0 has device/infiniband.
        self.sysfs = os.path.join(self.tmp, "sys")
        for name in ("eno1", "ens224", "ib0"):
            nd = os.path.join(self.sysfs, "class", "net", name)
            os.makedirs(nd)
            with open(os.path.join(nd, "operstate"), "w") as f:
                f.write("up\n")
            os.makedirs(os.path.join(nd, "device"), exist_ok=True)
        os.makedirs(os.path.join(self.sysfs, "class", "net", "ib0",
                                 "device", "infiniband"))

    def _ip_stub(self, text):
        data = os.path.join(self.tmp, "ip_addr.out")
        with open(data, "w") as f:
            f.write(text)
        path = os.path.join(self.bindir, "ip")
        with open(path, "w") as f:
            f.write("#!/bin/sh\n"
                    "case \"$*\" in\n"
                    "  *\"addr show\"*) cat '%s' ;;\n"
                    "esac\nexit 0\n" % data)
        os.chmod(path, stat.S_IRWXU)

    def run_selector(self, mgmt_ip, allow_i="", allow_c="",
                     ip_out=IP_ADDR_OUT, no_ip=False):
        if not no_ip:
            self._ip_stub(ip_out)
        env = {"PATH": self.bindir + ":/usr/bin:/bin",
               "COPS_SYSFS_ROOT": self.sysfs}
        p = subprocess.run(
            [sys.executable, "-", mgmt_ip, allow_i, allow_c],
            input=SELECTOR, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, universal_newlines=True, env=env,
            timeout=20)
        # The selector must NEVER traceback — the original bug was an
        # unhandled AttributeError that fell through to legacy code.
        self.assertNotIn("Traceback", p.stderr,
                         "selector crashed: %s" % p.stderr)
        self.assertEqual(p.returncode, 0,
                         "selector exit %s: %s" % (p.returncode, p.stderr))
        return json.loads(p.stdout)


class TestPolicyParsing(SelectorCase):
    """Spec 10 — the exact live regression: raw strings must be parsed
    into lists without AttributeError."""

    def test_empty_ifaces_single_cidr(self):
        # Live config: COPS_MGMT_INTERFACES="" CIDRS=192.168.208.0/20
        r = self.run_selector("192.168.210.10", "", "192.168.208.0/20")
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "eno1")

    def test_multiple_values_parsed(self):
        # COPS_MGMT_INTERFACES="eno1,ens224"
        # COPS_MGMT_CIDRS="192.168.208.0/20,10.0.0.0/16"
        r = self.run_selector("192.168.210.10", "eno1,ens224",
                              "192.168.208.0/20,10.0.0.0/16")
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "eno1")
        self.assertEqual(r["source_ip"], "192.168.216.44")
        self.assertEqual(r["subnet"], "192.168.208.0/20")


class TestPolicyBoolean(SelectorCase):
    """Spec 12 — the eligibility boolean."""

    def test_A_local_subnet_and_policy_pass(self):
        # A: local 192.168.216.44/20, mgmt 192.168.210.10,
        #    allowed 192.168.208.0/20 -> PASS
        r = self.run_selector("192.168.210.10", "", "192.168.208.0/20",
                              ip_out=IP_ADDR_SINGLE)
        self.assertTrue(r["ok"], r)

    def test_B_destination_cidr_alone_never_promotes(self):
        # B: local 10.20.0.5/24, mgmt 192.168.210.10, allowed
        #    192.168.208.0/20 -> FAIL (mgmt in allowed CIDR is not enough)
        r = self.run_selector("192.168.210.10", "ens224",
                              "192.168.208.0/20",
                              ip_out="2: ens224    inet 10.20.0.5/24 "
                                     "scope global ens224\n")
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "no_allowed_management_network")
        c = [x for x in r["candidates"] if x["interface"] == "ens224"][0]
        self.assertEqual(c["reason"], "mgmt_ip_outside_subnet")

    def test_C_interface_not_in_allowlist_fails(self):
        # C: correct subnet, interface not in allowlist -> FAIL
        r = self.run_selector("192.168.210.10", "ens224",
                              "192.168.208.0/20",
                              ip_out=IP_ADDR_SINGLE)
        self.assertFalse(r["ok"], r)
        c = [x for x in r["candidates"] if x["interface"] == "eno1"][0]
        self.assertEqual(c["reason"], "interface_not_allowed")

    def test_D_mgmt_outside_configured_cidrs_fails(self):
        # D: correct iface/subnet, mgmt outside allowed CIDRs -> FAIL
        r = self.run_selector("192.168.210.10", "eno1",
                              "10.0.0.0/8",
                              ip_out=IP_ADDR_SINGLE)
        self.assertFalse(r["ok"], r)
        c = [x for x in r["candidates"] if x["interface"] == "eno1"][0]
        self.assertEqual(c["reason"], "mgmt_ip_outside_allowed_cidrs")

    def test_E_malformed_cidr_fails_closed(self):
        # E: malformed CIDR -> invalid_management_cidr, fail closed
        r = self.run_selector("192.168.210.10", "",
                              "192.168.208.0/20,bogus-cidr",
                              ip_out=IP_ADDR_SINGLE)
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "invalid_management_cidr")
        self.assertEqual(r["detail"], "bogus-cidr")
        self.assertEqual(r["candidates"], [])

    def test_F_infiniband_refused_unless_allowlisted(self):
        # F: InfiniBand interface -> FAIL unless explicitly allowed
        r = self.run_selector("10.9.0.1", "", "",
                              ip_out="4: ib0    inet 10.9.0.4/16 "
                                     "scope global ib0\n")
        self.assertFalse(r["ok"], r)
        c = [x for x in r["candidates"] if x["interface"] == "ib0"][0]
        self.assertEqual(c["reason"], "fabric_interface")
        # Explicit allowlist promotes it.
        r2 = self.run_selector("10.9.0.1", "ib0", "",
                               ip_out="4: ib0    inet 10.9.0.4/16 "
                                      "scope global ib0\n")
        self.assertTrue(r2["ok"], r2)
        self.assertEqual(r2["interface"], "ib0")

    def test_no_policy_any_local_subnet_ok(self):
        # No configured policy -> the interface's own subnet decides.
        r = self.run_selector("10.20.0.9", "", "",
                              ip_out="2: ens224    inet 10.20.0.5/24 "
                                     "scope global ens224\n")
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["source_ip"], "10.20.0.5")

    def test_probe_failure_fails_closed(self):
        # `ip` missing entirely -> interface_probe_failed, still JSON,
        # still a clean (handled) failure rather than a traceback.
        r = self.run_selector("192.168.210.10", "", "192.168.208.0/20",
                              no_ip=True)
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "interface_probe_failed")


if __name__ == "__main__":
    unittest.main(verbosity=2)

#!/usr/bin/env python3
"""Installer management-path selector tests — executes the REAL Python
selector heredoc embedded in packaging/agent-repo/install.sh against
fixture `ip`/`sysfs` inputs and REAL loopback TCP listeners.

Selection is measured, not assumed: every resolved edge address is
connect-probed through every eligible interface, jumbo-frame fabric
(mtu >= 9000) wins first, then lowest latency.  Loopback addresses in
127.0.0.0/8 are used as probe targets/sources — they bind and connect
for real on any host, so no mock seam is needed.

Covers:
  * raw-string/list policy parsing (the original AttributeError class)
  * probe-based path choice: proven reachability required
  * jumbo-MTU preference over equal-reachability paths
  * hysteresis/none: unreachable targets are never selected
  * arrival-hint fallback when the name does not resolve (no-DNS)
  * malformed CIDR fails closed: invalid_management_cidr
  * InfiniBand refused unless explicitly allowlisted
  * `ip` probe failure fails closed: interface_probe_failed

Run: python3 tests/test-install-netselect.py
"""

import json
import os
import re
import socket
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

# Fixture `ip -o addr` inventory: fake interface names holding REAL
# loopback addresses — probe connects genuinely work.
IP_ADDR_OUT = """\
2: eno1    inet 127.0.0.10/8 brd 127.255.255.255 scope global eno1
3: ens224    inet 127.0.0.11/8 brd 127.255.255.255 scope global ens224
4: ib0    inet 127.0.0.12/8 brd 127.255.255.255 scope global ib0
"""

IP_ADDR_SINGLE = """\
2: eno1    inet 127.0.0.10/8 brd 127.255.255.255 scope global eno1
"""

MTU = {"eno1": 1500, "ens224": 9000, "ib0": 2044}


class SelectorCase(unittest.TestCase):
    """Run the real selector with a fixture `ip` binary + sysfs tree
    and real loopback listeners as probe targets."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="netsel-")
        self.bindir = os.path.join(self.tmp, "bin")
        os.makedirs(self.bindir)
        # Fake sysfs: operstate + mtu per fixture NIC; ib0 is fabric.
        self.sysfs = os.path.join(self.tmp, "sys")
        for name in ("eno1", "ens224", "ib0"):
            nd = os.path.join(self.sysfs, "class", "net", name)
            os.makedirs(nd)
            with open(os.path.join(nd, "operstate"), "w") as f:
                f.write("up\n")
            with open(os.path.join(nd, "mtu"), "w") as f:
                f.write("%d\n" % MTU[name])
            os.makedirs(os.path.join(nd, "device"), exist_ok=True)
        os.makedirs(os.path.join(self.sysfs, "class", "net", "ib0",
                                 "device", "infiniband"))
        self._listeners = []

    def tearDown(self):
        for s in self._listeners:
            try:
                s.close()
            except OSError:
                pass

    def listen(self, ip, port):
        """Real TCP listener on a loopback target the selector probes."""
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((ip, port))
        s.listen(8)
        self._listeners.append(s)
        return s

    def free_port(self):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.bind(("127.0.0.1", 0))
        p = s.getsockname()[1]
        s.close()
        return p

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

    def run_selector(self, host, port, hint_ip="", allow_i="", allow_c="",
                     ip_out=IP_ADDR_OUT, no_ip=False):
        if not no_ip:
            self._ip_stub(ip_out)
        env = {"PATH": self.bindir + ":/usr/bin:/bin",
               "COPS_SYSFS_ROOT": self.sysfs}
        p = subprocess.run(
            [sys.executable, "-", host, str(port), hint_ip,
             allow_i, allow_c],
            input=SELECTOR, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, universal_newlines=True, env=env,
            timeout=30)
        # The selector must NEVER traceback — the original bug was an
        # unhandled AttributeError that fell through to legacy code.
        self.assertNotIn("Traceback", p.stderr,
                         "selector crashed: %s" % p.stderr)
        self.assertEqual(p.returncode, 0,
                         "selector exit %s: %s" % (p.returncode, p.stderr))
        return json.loads(p.stdout)


class TestProbeSelection(SelectorCase):
    """Measured-path selection — the multi-fabric DNS fix."""

    def test_reachable_target_selected(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["edge_ip"], "127.0.0.5")
        self.assertIn(r["interface"], ("eno1", "ens224"))

    def test_jumbo_iface_preferred(self):
        # Both ifaces can reach the target; ens224 (mtu 9000) must win
        # over eno1 (mtu 1500) — the jumbo-fabric preference.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "ens224")
        self.assertEqual(r["source_ip"], "127.0.0.11")
        self.assertEqual(r["mtu"], 9000)

    def test_unreachable_target_never_selected(self):
        # Target A is dead (no listener); target B (the hint) answers —
        # the selector must land on B even when A resolves first.
        port = self.free_port()
        self.listen("127.0.0.6", port)
        r = self.run_selector("127.0.0.99", port, hint_ip="127.0.0.6")
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["edge_ip"], "127.0.0.6")

    def test_nothing_reachable_fails_closed(self):
        port = self.free_port()          # nothing listens here
        r = self.run_selector("127.0.0.99", port)
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "edge_unreachable")

    def test_unresolvable_name_with_hint_uses_hint(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("no-such-edge.invalid", port,
                              hint_ip="127.0.0.5")
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["edge_ip"], "127.0.0.5")

    def test_unresolvable_name_no_hint_fails(self):
        r = self.run_selector("no-such-edge.invalid", 3836)
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "edge_unresolved")

    def test_probe_results_in_candidates(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port)
        self.assertTrue(r["ok"], r)
        eno1 = [c for c in r["candidates"]
                if c["interface"] == "eno1"][0]
        self.assertEqual(eno1["paths"][0]["probe"], "ok")
        self.assertIsNotNone(eno1["paths"][0]["latency_ms"])


class TestPolicyParsing(SelectorCase):
    """Raw-string policy inputs must parse without AttributeError and
    still gate candidate selection."""

    def test_multiple_values_parsed(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port, allow_i="eno1,ens224",
                              allow_c="127.0.0.0/8")
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "ens224")

    def test_interface_not_in_allowlist_fails(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port, allow_i="ens224",
                              ip_out=IP_ADDR_SINGLE)
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "edge_unreachable")
        c = [x for x in r["candidates"] if x["interface"] == "eno1"][0]
        self.assertEqual(c["reason"], "interface_not_allowed")

    def test_cidr_outside_targets_fails(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port, allow_c="10.0.0.0/8")
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "no_allowed_management_network")

    def test_source_outside_cidrs_skipped(self):
        # Target inside the allowed CIDR but the iface source outside ->
        # the pair is skipped (mirrors the edge's source-IP policy).
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port, allow_c="127.0.0.0/29")
        self.assertFalse(r["ok"], r)
        eno1 = [c for c in r["candidates"]
                if c["interface"] == "eno1"][0]
        self.assertEqual(eno1["paths"][0]["reason"],
                         "source_outside_allowed_cidrs")

    def test_malformed_cidr_fails_closed(self):
        r = self.run_selector("127.0.0.5", 3836,
                              allow_c="127.0.0.0/8,bogus-cidr")
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "invalid_management_cidr")
        self.assertEqual(r["detail"], "bogus-cidr")
        self.assertEqual(r["candidates"], [])

    def test_infiniband_refused_unless_allowlisted(self):
        port = self.free_port()
        self.listen("127.0.0.7", port)
        ib_only = ("4: ib0    inet 127.0.0.12/8 brd 127.255.255.255 "
                   "scope global ib0\n")
        r = self.run_selector("127.0.0.7", port, ip_out=ib_only)
        self.assertFalse(r["ok"], r)
        c = [x for x in r["candidates"] if x["interface"] == "ib0"][0]
        self.assertEqual(c["reason"], "fabric_interface")
        # Explicit allowlist promotes it.
        r2 = self.run_selector("127.0.0.7", port, allow_i="ib0",
                               ip_out=ib_only)
        self.assertTrue(r2["ok"], r2)
        self.assertEqual(r2["interface"], "ib0")

    def test_ip_probe_failure_fails_closed(self):
        r = self.run_selector("127.0.0.5", 3836, no_ip=True)
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "interface_probe_failed")


if __name__ == "__main__":
    unittest.main(verbosity=2)

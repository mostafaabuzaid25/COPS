#!/usr/bin/env python3
"""Installer management-path selector tests — executes the REAL Python
selector heredoc embedded in packaging/agent-repo/install.sh against
fixture `ip`/`sysfs` inputs and REAL loopback TCP listeners.

Selection is measured, not assumed: every resolved edge address is
connect-probed through every eligible interface, highest link
bandwidth (sysfs `speed`) wins first, then jumbo-frame fabric
(mtu >= 9000), then lowest latency.  Loopback addresses in
127.0.0.0/8 are used as probe targets/sources — they bind and connect
for real on any host, so no mock seam is needed.

Covers:
  * probe-based path choice: proven reachability required
  * jumbo-MTU preference over equal-reachability paths
  * hysteresis/none: unreachable targets are never selected
  * arrival-hint fallback when the name does not resolve (no-DNS)
  * no interface/CIDR policy: every UP interface is probed, fabric
    included (upstream owns network policy)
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

    def set_speed(self, name, mbps):
        nd = os.path.join(self.sysfs, "class", "net", name)
        with open(os.path.join(nd, "speed"), "w") as f:
            f.write("%d\n" % mbps)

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

    def run_selector(self, host, port, hint_ip="",
                     ip_out=IP_ADDR_OUT, no_ip=False):
        if not no_ip:
            self._ip_stub(ip_out)
        env = {"PATH": self.bindir + ":/usr/bin:/bin",
               "COPS_SYSFS_ROOT": self.sysfs}
        p = subprocess.run(
            [sys.executable, "-", host, str(port), hint_ip],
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

    def test_bandwidth_outranks_jumbo_mtu(self):
        # Operator rule: highest bandwidth wins, ALWAYS — eno1 at 100G
        # (mtu 1500) beats ens224 at 10G (mtu 9000); speed ranks before
        # the jumbo-frame preference and before latency.
        self.set_speed("eno1", 100000)
        self.set_speed("ens224", 10000)
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "eno1")
        self.assertEqual(r["speed_mbps"], 100000)

    def test_equal_speed_falls_to_mtu(self):
        # Equal bandwidth still prefers the jumbo path, then latency.
        self.set_speed("eno1", 25000)
        self.set_speed("ens224", 25000)
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "ens224")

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


class TestNoPolicy(SelectorCase):
    """No in-app network policy — every UP interface is probed and a
    path is eligible because it connects, never by name/type/subnet."""

    def test_every_iface_probed(self):
        # eno1 (Ethernet), ens224 (jumbo) and ib0 (fabric sysfs) are ALL
        # probed — no allowlist/denylist/fabric refusal exists.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.run_selector("127.0.0.5", port)
        self.assertTrue(r["ok"], r)
        probed = {c["interface"]: c["paths"][0]["probe"]
                  for c in r["candidates"]}
        self.assertEqual(probed, {"eno1": "ok", "ens224": "ok",
                                  "ib0": "ok"})

    def test_fabric_iface_wins_when_it_connects(self):
        # A fabric-classified interface is a fully eligible path — the
        # fleet failure mode where the ONLY working route rode an
        # IB-capable NIC must never recur.
        port = self.free_port()
        self.listen("127.0.0.7", port)
        ib_only = ("4: ib0    inet 127.0.0.12/8 brd 127.255.255.255 "
                   "scope global ib0\n")
        r = self.run_selector("127.0.0.7", port, ip_out=ib_only)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "ib0")
        self.assertEqual(r["edge_ip"], "127.0.0.7")

    def test_down_iface_skipped(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        down = os.path.join(self.sysfs, "class", "net", "ib0",
                            "operstate")
        with open(down, "w") as f:
            f.write("down\n")
        r = self.run_selector("127.0.0.5", port)
        self.assertTrue(r["ok"], r)
        ib = [c for c in r["candidates"] if c["interface"] == "ib0"][0]
        self.assertEqual(ib["reason"], "interface_down")
        self.assertEqual(ib["paths"][0]["probe"], "skipped")

    def test_ip_probe_failure_fails_closed(self):
        r = self.run_selector("127.0.0.5", 3836, no_ip=True)
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "interface_probe_failed")


if __name__ == "__main__":
    unittest.main(verbosity=2)

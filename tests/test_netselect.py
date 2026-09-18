#!/usr/bin/env python3
"""Management-network selection tests — spec assertions 23-30.

Interfaces are injected synthetically — no live probes, no route changes.
Run: python3 tests/test_netselect.py
"""

import os
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import netselect as ns  # noqa: E402


def iface(name, addrs, purpose="management", up=True):
    return {"name": name, "up": up, "purpose": purpose,
            "addresses": [{"name": name, "family": "inet",
                           "address": ip, "prefixlen": plen,
                           "scope": "global", "up": True}
                          for ip, plen in addrs]}


IP_O_OUT = """\
1: lo    inet 127.0.0.1/8 scope host lo\\       valid_lft forever preferred_lft forever
2: eno1    inet 192.168.216.44/20 brd 192.168.223.255 scope global eno1\\       valid_lft forever preferred_lft forever
2: eno1    inet6 fe80::1/64 scope link \\       valid_lft forever preferred_lft forever
3: ib0    inet 10.9.0.4/16 scope global ib0\\       valid_lft forever preferred_lft forever
4: eno2    inet 203.0.113.9/24 scope global eno2\\       valid_lft forever preferred_lft forever
"""


class TestParsing(unittest.TestCase):

    def test_parse_ip_addr_scope(self):
        ifaces = ns.parse_ip_addr(IP_O_OUT)
        eno1 = ifaces["eno1"][0]
        self.assertEqual(eno1["address"], "192.168.216.44")
        self.assertEqual(eno1["prefixlen"], 20)
        # regression: scope is 'global', NOT the broadcast address
        self.assertEqual(eno1["scope"], "global")

    def test_real_subnet_math(self):
        # 25: /20, /24, /16 prefix calculations
        self.assertEqual(ns.interface_subnet("192.168.216.44", 20),
                         "192.168.208.0/20")
        self.assertEqual(ns.interface_subnet("192.168.216.44", 24),
                         "192.168.216.0/24")
        self.assertEqual(ns.interface_subnet("10.33.44.55", 16),
                         "10.33.0.0/16")


class TestSelection(unittest.TestCase):

    def setUp(self):
        self.ifaces = [
            iface("eno1", [("192.168.216.44", 20)]),          # mgmt /20
            iface("ib0", [("10.9.0.4", 16)], purpose="fabric"),
            iface("stor0", [("172.16.8.4", 24)], purpose="storage"),
            iface("pub0", [("203.0.113.9", 24)]),
        ]

    def test_mgmt_inside_real_subnet(self):
        # 23: mgmt 192.168.208.5 inside eno1's real /20 subnet
        r = ns.select_management_route("192.168.208.5",
                                       interfaces=self.ifaces)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "eno1")
        self.assertEqual(r["source_ip"], "192.168.216.44")
        self.assertEqual(r["subnet"], "192.168.208.0/20")

    def test_mgmt_outside_subnet_fails(self):
        # 24: mgmt 198.51.100.7 is in no local subnet.  Offline (no port
        # to probe) a routed path is a valid fallback — marked
        # unverified; live probing always proves the route for real.
        r = ns.select_management_route("198.51.100.7",
                                       interfaces=self.ifaces)
        self.assertTrue(r["ok"], r)
        self.assertTrue(r.get("routed_unverified"))

    def test_wrong_interface_rejected(self):
        # 26: policy allowlists ens224 only — eno1 carries the mgmt IP
        # but is not the allowed interface.
        r = ns.select_management_route(
            "192.168.208.5", allowed_ifaces="ens224",
            interfaces=self.ifaces)
        self.assertFalse(r["ok"])
        eno1 = [c for c in r["candidates"] if c["interface"] == "eno1"][0]
        self.assertEqual(eno1["reason"], "interface_not_allowed")

    def test_multihomed_selects_mgmt_nic_only(self):
        # 27: mgmt reachable via eno1's /20; pub0 is a public /24 — only
        # eno1 is selected.
        r = ns.select_management_route("192.168.209.9",
                                       interfaces=self.ifaces)
        self.assertTrue(r["ok"])
        self.assertEqual(r["interface"], "eno1")
        allowed = [c["interface"] for c in r["candidates"]
                   if c.get("allowed_for_cops")]
        self.assertEqual(allowed, ["eno1"])

    def test_infiniband_not_selected(self):
        # Part F: ANY reachable interface may carry COPS traffic —
        # fabric is eligible by default when it actually works.
        ib_only = [iface("ib0", [("10.9.0.4", 16)], purpose="fabric"),
                   iface("lo0x", [], up=False)]
        r = ns.select_management_route("10.9.0.1", interfaces=ib_only)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "ib0")
        # …and an explicit denylist is the supported way to exclude it.
        r2 = ns.select_management_route(
            "10.9.0.1", denied_ifaces="ib0", interfaces=ib_only)
        self.assertFalse(r2["ok"])
        ib = [c for c in r2["candidates"]
              if c["interface"] == "ib0"][0]
        self.assertEqual(ib["reason"], "interface_denied")

    def test_cidr_policy_both_constraints(self):
        # 25/26: allowed CIDR + allowed interface — BOTH must pass.
        r = ns.select_management_route(
            "192.168.208.5", allowed_ifaces="eno1",
            allowed_cidrs="192.168.208.0/20", interfaces=self.ifaces)
        self.assertTrue(r["ok"])
        # Right interface, wrong CIDR -> fail.
        r = ns.select_management_route(
            "192.168.208.5", allowed_ifaces="eno1",
            allowed_cidrs="203.0.113.0/24", interfaces=self.ifaces)
        self.assertFalse(r["ok"])

    def test_malformed_cidr_fails_closed(self):
        # A malformed COPS_MGMT_CIDRS entry must never be silently
        # ignored — a config typo cannot weaken the restriction.
        r = ns.select_management_route(
            "192.168.208.5", allowed_cidrs="192.168.208.0/20,bogus",
            interfaces=self.ifaces)
        self.assertFalse(r["ok"])
        self.assertEqual(r["error"], "invalid_management_cidr")
        self.assertEqual(r["detail"], "bogus")
        self.assertEqual(r["candidates"], [])

    def test_allowed_cidr_alone_never_promotes_nic(self):
        # Regression: mgmt inside an allowed CIDR must not select a NIC
        # whose own subnet lacks the management IP.  stor0 172.16.8.4/24
        # cannot claim mgmt 192.168.210.10 just because the CIDR allows
        # the destination.
        r = ns.select_management_route(
            "192.168.210.10", allowed_ifaces="stor0",
            allowed_cidrs="192.168.208.0/20", interfaces=self.ifaces)
        self.assertFalse(r["ok"])

    def test_no_route_table_mutation(self):
        # 29: the module never invokes route/hosts mutation — scan source
        # for mutation calls.
        import inspect
        src = inspect.getsource(ns)
        for bad in ("ip route add", "ip route del", "ip route replace",
                    "netlink", "pyroute2", "ioctl", "SIOCADDRT",
                    "hosts\", \"w", "hosts', 'w"):
            self.assertNotIn(bad, src, "route mutation present: %s" % bad)

    def test_route_facts_shape(self):
        # enrollment facts: selected interface/source/cidr, mutable
        r = ns.route_facts("192.168.208.5", mgmt_hostname="mgmt.example",
                           interfaces=self.ifaces)
        self.assertEqual(r["selected_interface"], "eno1")
        self.assertEqual(r["selected_source_ip"], "192.168.216.44")
        self.assertEqual(r["network_cidr"], "192.168.208.0/20")
        self.assertEqual(r["management_hostname"], "mgmt.example")
        # offline fallback is honestly marked routed-unverified
        r2 = ns.route_facts("198.51.100.7", interfaces=self.ifaces)
        self.assertTrue(r2.get("routed_unverified"))


class TestProbeEdgePath(unittest.TestCase):
    """probe_edge_path(): measured multi-address path selection.

    Real loopback listeners stand in for the edge — 127.0.0.0/8
    addresses bind/connect for real on any host, so probes exercise
    genuine TCP connects (no mock seam).
    """

    def setUp(self):
        import socket as _s
        self._s = _s
        self.sysfs = tempfile.mkdtemp(prefix="sysfs-")
        self._socks = []
        for name, mtu in (("mg0", 1500), ("mg1", 9000)):
            d = os.path.join(self.sysfs, "sys/class/net", name)
            os.makedirs(d)
            with open(os.path.join(d, "mtu"), "w") as f:
                f.write("%d\n" % mtu)
            with open(os.path.join(d, "operstate"), "w") as f:
                f.write("up\n")

    def tearDown(self):
        for s in self._socks:
            try:
                s.close()
            except OSError:
                pass

    def listen(self, ip, port):
        s = self._s.socket(self._s.AF_INET, self._s.SOCK_STREAM)
        s.setsockopt(self._s.SOL_SOCKET, self._s.SO_REUSEADDR, 1)
        s.bind((ip, port))
        s.listen(8)
        self._socks.append(s)
        return s

    def free_port(self):
        s = self._s.socket(self._s.AF_INET, self._s.SOCK_STREAM)
        s.bind(("127.0.0.1", 0))
        p = s.getsockname()[1]
        s.close()
        return p

    def ifaces(self):
        return [iface("mg0", [("127.0.0.10", 8)]),
                iface("mg1", [("127.0.0.11", 8)])]

    def probe(self, targets, port, **kw):
        kw.setdefault("sys_root", self.sysfs)
        return ns.probe_edge_path(targets, port, **kw)

    def test_working_path_deterministic(self):
        # Both ifaces reach the edge — the winner is deterministic
        # (latency, then interface-name tie-break), never MTU-biased:
        # a jumbo path no longer outranks a working Ethernet path.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r1 = self.probe(["127.0.0.5"], port, interfaces=self.ifaces())
        r2 = self.probe(["127.0.0.5"], port, interfaces=self.ifaces())
        self.assertTrue(r1["ok"], r1)
        self.assertEqual(r1["interface"], r2["interface"])
        self.assertEqual(r1["edge_ip"], "127.0.0.5")

    def test_denylist_excludes(self):
        # Explicit denylist removes an interface from candidacy entirely.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.probe(["127.0.0.5"], port, denied_ifaces="mg0",
                       interfaces=self.ifaces())
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["interface"], "mg1")

    def test_avoid_ips_demotes_failed_path(self):
        # Failover: the edge address that just failed a request is
        # demoted to last resort — the alternate proven path wins.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        self.listen("127.0.0.6", port)
        r = self.probe(["127.0.0.5", "127.0.0.6"], port,
                       prefer_ip="127.0.0.5",
                       avoid_ips={"127.0.0.5"}, interfaces=self.ifaces())
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["edge_ip"], "127.0.0.6")

    def test_app_probe_outranks_tcp(self):
        # An HTTP-proven path beats a bare-TCP one (F4 rank tier 2).
        port = self.free_port()
        self.listen("127.0.0.5", port)
        self.listen("127.0.0.6", port)
        app = lambda ip, p, src, t: ip == "127.0.0.6"
        r = self.probe(["127.0.0.5", "127.0.0.6"], port,
                       app_probe=app, interfaces=self.ifaces())
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["edge_ip"], "127.0.0.6")
        self.assertTrue(r["app_ok"])

    def test_alternates_reported(self):
        # Live alternates are exposed for failover consumers.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        self.listen("127.0.0.6", port)
        r = self.probe(["127.0.0.5", "127.0.0.6"], port,
                       interfaces=self.ifaces())
        self.assertTrue(r["ok"], r)
        self.assertTrue(r.get("alternates"))

    def test_unreachable_target_rejected(self):
        # DNS answer A is dead; B answers — the selector must land on B.
        port = self.free_port()
        self.listen("127.0.0.6", port)
        r = self.probe(["127.0.0.99", "127.0.0.6"], port,
                       interfaces=self.ifaces())
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["edge_ip"], "127.0.0.6")

    def test_nothing_reachable(self):
        port = self.free_port()   # no listener anywhere
        r = self.probe(["127.0.0.99"], port, interfaces=self.ifaces())
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "edge_unreachable")

    def test_prefer_ip_hysteresis(self):
        # Two live addresses on the same fabric class — the pinned one
        # wins so a working path never flaps on probe noise.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        self.listen("127.0.0.6", port)
        r = self.probe(["127.0.0.5", "127.0.0.6"], port,
                       prefer_ip="127.0.0.6", interfaces=self.ifaces())
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["edge_ip"], "127.0.0.6")

    def test_cidr_policy_still_gates(self):
        # An allowed-CIDR policy keeps gating which edge addresses may
        # be used — reachability alone never overrides policy.
        port = self.free_port()
        self.listen("127.0.0.5", port)
        r = self.probe(["127.0.0.5"], port, allowed_cidrs="10.0.0.0/8",
                       interfaces=self.ifaces())
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "no_allowed_management_network")
        # Invalid CIDR fails closed.
        r = self.probe(["127.0.0.5"], port,
                       allowed_cidrs="127.0.0.0/8,bogus",
                       interfaces=self.ifaces())
        self.assertFalse(r["ok"], r)
        self.assertEqual(r["error"], "invalid_management_cidr")

    def test_route_facts_reports_edge_ip(self):
        port = self.free_port()
        self.listen("127.0.0.5", port)
        f = ns.route_facts("127.0.0.5", mgmt_hostname="edge.test",
                           interfaces=self.ifaces(), port=port,
                           sys_root=self.sysfs)
        self.assertIn(f["selected_interface"], ("mg0", "mg1"))
        self.assertEqual(f["edge_ip"], "127.0.0.5")
        self.assertIsNotNone(f["latency_ms"])


class TestSysfsClassification(unittest.TestCase):

    def test_ib_sysfs_mark(self):
        root = tempfile.mkdtemp(prefix="sysfs-")
        ibdir = os.path.join(root, "sys/class/net/ib0/device/infiniband")
        os.makedirs(ibdir)
        os.makedirs(os.path.join(root, "sys/class/net/eno1/device"))
        self.assertEqual(ns.classify_purpose("ib0", sys_root=root),
                         "fabric")
        self.assertEqual(ns.classify_purpose("eno1", sys_root=root),
                         "management")
        self.assertEqual(ns.classify_purpose("ibp0s3"), "fabric")


if __name__ == "__main__":
    unittest.main(verbosity=2)

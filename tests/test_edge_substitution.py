#!/usr/bin/env python3
"""Edge substitution tests — bin/cops-api must normalize every value it
injects into the served /cops-agent.sh into a valid shell string.

Spec 9: substituted scalars can never inject shell syntax, and the
retired management-CIDR/interface policy surface is gone entirely —
upstream owns network policy, so the edge substitutes no policy values
and gates no bootstrap request by source CIDR.

Run: python3 tests/test_edge_substitution.py
"""

import importlib.machinery
import importlib.util
import os
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load_api(site_yml_text):
    """Import bin/cops-api (no .py suffix) with a fixture SITE_YML so the
    real _site_conf parser runs against real config."""
    d = tempfile.mkdtemp(prefix="edge-sub-")
    yml = os.path.join(d, "site.yml")
    with open(yml, "w") as f:
        f.write(site_yml_text)
    os.environ["COPS_SITE_YML"] = yml
    loader = importlib.machinery.SourceFileLoader(
        "cops_api_edge_test", os.path.join(REPO, "bin", "cops-api"))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


SITE_SCALAR = """\
mgmt: hpcmgmt1t
mgmt_priv_domain: hpc.private
"""


class TestShellWord(unittest.TestCase):
    """_sh — sanitizer for scalar substitutions."""

    @classmethod
    def setUpClass(cls):
        cls.api = load_api(SITE_SCALAR)

    def test_valid_values_pass(self):
        self.assertEqual(self.api._sh("hpcmgmt1t"), "hpcmgmt1t")
        self.assertEqual(self.api._sh("192.168.210.10"), "192.168.210.10")
        self.assertEqual(self.api._sh("bst-ABC123"), "bst-ABC123")

    def test_injection_collapses(self):
        self.assertEqual(self.api._sh('hpc"; touch /tmp/pwn'), "")
        self.assertEqual(self.api._sh("$(id)"), "")
        self.assertEqual(self.api._sh("a b"), "")


class TestPolicyRetired(unittest.TestCase):
    """The in-app management-CIDR/interface policy is retired — no
    substitution, no source-CIDR gate, no policy env reads may remain
    in the edge source."""

    def test_no_policy_surface_in_edge(self):
        src = open(os.path.join(REPO, "bin", "cops-api"),
                   encoding="utf-8").read()
        for dead in ("__COPS_MGMT_INTERFACES__", "__COPS_MGMT_CIDRS__",
                     "COPS_MGMT_INTERFACES", "COPS_MGMT_CIDRS",
                     "_edge_bootstrap_cidr_ok", "mgmt_cidrs",
                     "mgmt_interfaces"):
            self.assertNotIn(dead, src, "policy surface remains: %s" % dead)

    def test_no_policy_placeholders_in_installer(self):
        src = open(os.path.join(REPO, "packaging", "agent-repo",
                                "install.sh"), encoding="utf-8").read()
        for dead in ("__COPS_MGMT_INTERFACES__", "__COPS_MGMT_CIDRS__",
                     "COPS_MGMT_INTERFACES", "COPS_MGMT_CIDRS",
                     "MGMT_IFACES", "MGMT_CIDRS", "allow_c",
                     "invalid_management_cidr", "fabric_interface"):
            self.assertNotIn(dead, src, "policy surface remains: %s" % dead)


if __name__ == "__main__":
    unittest.main(verbosity=2)

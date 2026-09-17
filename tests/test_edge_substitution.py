#!/usr/bin/env python3
"""Edge substitution tests — bin/cops-api must normalize every value it
injects into the served /cops-agent.sh into a valid shell string.

Spec 9: config values represented as scalar strings, YAML inline/block
lists, or JSON lists all normalize to canonical comma-separated strings
BEFORE shell substitution:

    ["eno1", "ens224"]   ->  eno1,ens224     (never the JSON literal)
    ["10.0.0.0/8"]       ->  10.0.0.0/8

and crafted values can never inject shell syntax.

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
    real _site_conf/_site_conf_list parsers run against real config."""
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
mgmt_interfaces: "eno1,ens224"
mgmt_cidrs: "192.168.208.0/20"
"""

SITE_JSON_LIST = """\
mgmt_interfaces: ["eno1", "ens224"]
mgmt_cidrs: ["192.168.208.0/20", "10.0.0.0/16"]
"""

SITE_YAML_BLOCK = """\
mgmt_interfaces:
  - eno1
  - ens224
mgmt_cidrs:
  - 192.168.208.0/20
  - 10.0.0.0/16
"""


class TestSiteConfList(unittest.TestCase):

    def test_scalar(self):
        api = load_api(SITE_SCALAR)
        self.assertEqual(api._site_conf_list("mgmt_interfaces"),
                         "eno1,ens224")
        self.assertEqual(api._site_conf_list("mgmt_cidrs"),
                         "192.168.208.0/20")

    def test_json_inline_list(self):
        api = load_api(SITE_JSON_LIST)
        self.assertEqual(api._site_conf_list("mgmt_interfaces"),
                         "eno1,ens224")
        self.assertEqual(api._site_conf_list("mgmt_cidrs"),
                         "192.168.208.0/20,10.0.0.0/16")

    def test_yaml_block_list(self):
        api = load_api(SITE_YAML_BLOCK)
        self.assertEqual(api._site_conf_list("mgmt_interfaces"),
                         "eno1,ens224")
        self.assertEqual(api._site_conf_list("mgmt_cidrs"),
                         "192.168.208.0/20,10.0.0.0/16")

    def test_absent_key(self):
        api = load_api(SITE_SCALAR)
        self.assertEqual(api._site_conf_list("nonexistent"), "")


class TestShellCsv(unittest.TestCase):
    """_shell_csv — the boundary normalizer applied to whatever env or
    site config produced."""

    @classmethod
    def setUpClass(cls):
        cls.api = load_api(SITE_SCALAR)

    def test_json_literal_from_env(self):
        # A JSON list arriving via env must NOT enter the shell as JSON.
        self.assertEqual(
            self.api._shell_csv('["eno1", "ens224"]'), "eno1,ens224")
        self.assertEqual(
            self.api._shell_csv('["192.168.208.0/20","10.0.0.0/16"]'),
            "192.168.208.0/20,10.0.0.0/16")

    def test_scalar_passthrough(self):
        self.assertEqual(self.api._shell_csv("eno1,ens224"), "eno1,ens224")
        self.assertEqual(self.api._shell_csv("192.168.208.0/20"),
                         "192.168.208.0/20")

    def test_empty_and_none(self):
        self.assertEqual(self.api._shell_csv(""), "")
        self.assertEqual(self.api._shell_csv(None), "")

    def test_shell_injection_dropped(self):
        # A crafted value can never break out of the generated script —
        # a tainted csv ENTRY is dropped whole, never truncated into
        # something executable.
        self.assertEqual(self.api._shell_csv('eno1"; rm -rf /'), "")
        self.assertEqual(self.api._shell_csv("a,b`id`"), "a")
        self.assertEqual(self.api._shell_csv("x;y"), "")
        self.assertEqual(self.api._shell_csv("ok,bad$(id)"), "ok")

    def test_ipv6_cidr_survives(self):
        self.assertEqual(self.api._shell_csv("fd00::/8,10.0.0.0/8"),
                         "fd00::/8,10.0.0.0/8")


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


class TestRenderedScriptIntegrity(unittest.TestCase):
    """End-to-end shape check: substituted values land inside the
    script's own quoting and produce parseable shell."""

    def test_mgmt_values_stay_shell_words(self):
        api = load_api(SITE_JSON_LIST)
        # simulate the substitution path for the policy values
        os.environ.pop("COPS_MGMT_INTERFACES", None)
        os.environ.pop("COPS_MGMT_CIDRS", None)
        ifaces = os.environ.get("COPS_MGMT_INTERFACES")
        if ifaces is None:
            ifaces = api._site_conf_list("mgmt_interfaces")
        cidrs = os.environ.get("COPS_MGMT_CIDRS")
        if cidrs is None:
            cidrs = api._site_conf_list("mgmt_cidrs")
        frag = 'MGMT_IFACES="${COPS_MGMT_INTERFACES:-%s}"\n' \
               'MGMT_CIDRS="${COPS_MGMT_CIDRS:-%s}"' % (
                   api._shell_csv(ifaces), api._shell_csv(cidrs))
        self.assertIn('MGMT_IFACES="${COPS_MGMT_INTERFACES:-eno1,ens224}"',
                      frag)
        self.assertIn(
            'MGMT_CIDRS="${COPS_MGMT_CIDRS:-192.168.208.0/20,10.0.0.0/16}"',
            frag)
        # The rendered fragment is valid shell — sh -n parses it.
        import subprocess
        p = subprocess.run(["sh", "-n", "-c", frag],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(p.returncode, 0, p.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)

#!/usr/bin/env python3
"""Agent in-band BMC VNC provisioning tests — mocked racadm.

Run: python3 tests/test_agent_vnc_provision.py
Covers the contract the management bmc_creds vnc lane depends on: the
random password never reaches argv (0600 racadm -f file), provisioning
merges into the bmc_account state record under the shared lock, a
changed vnc block re-arms send-until-acked, and a node without a
provisioning tool records an honest disabled-reason rather than
fabricating success.
"""

import json
import os
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import bmc_provision, vnc_provision  # noqa: E402


class _Cfg(object):
    def __init__(self, state_dir):
        self.state_dir = state_dir


def _seed_account(state_dir, reported=True):
    rec = {"username": "cops", "password": "a" * 16,
           "account_id": bmc_provision._account_id({"password": "a" * 16}),
           "slot": 4, "channel": 1,
           "provisioned_at": "2026-01-01T00:00:00Z",
           "reported": reported}
    path = os.path.join(state_dir, bmc_provision.STATE_FILE)
    with open(path, "w") as fh:
        json.dump(rec, fh)
    return rec


class VncProvisionTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cops-vnc-")
        self.cfg = _Cfg(self.dir)
        self.state = os.path.join(self.dir, bmc_provision.STATE_FILE)
        _seed_account(self.dir)
        self.calls = []
        self.file_body = ""
        self.p_have = patch.object(vnc_provision, "have")
        vnc_provision.have.side_effect = lambda n: n == "racadm"
        self.p_run = patch.object(vnc_provision, "run",
                                side_effect=self._fake_run)
        self.p_have.start(); self.p_run.start()
        self.addCleanup(patch.stopall)

    # Default idrac9 world: get reports enabled+port; -f applies.
    def _fake_run(self, argv, timeout=0, **_kw):
        self.calls.append(list(argv))
        if argv[:2] == ["racadm", "get"] and \
                argv[2] == "iDRAC.VNCServer.Enable":
            return 0, "iDRAC.VNCServer.Enable=Enabled\n", ""
        if argv[:2] == ["racadm", "get"] and \
                argv[2] == "iDRAC.VNCServer":
            return 0, ("iDRAC.VNCServer.Enable=Enabled\n"
                       "iDRAC.VNCServer.Port=5901\n"), ""
        if argv[:2] == ["racadm", "-f"]:
            with open(argv[2], "r", encoding="utf-8") as fh:
                self.file_body = fh.read()
            return 0, "", ""
        return 0, "", ""

    def _record(self):
        with open(self.state, encoding="utf-8") as fh:
            return json.load(fh)

    # -- happy path -------------------------------------------------------

    def test_provisions_and_merges_vnc_block(self):
        vnc = vnc_provision.provision_vnc(self.cfg)
        self.assertIsNotNone(vnc)
        self.assertTrue(vnc["enabled"])
        self.assertEqual(vnc["port"], 5901)
        self.assertEqual(len(vnc["password"]), 8)
        self.assertEqual(vnc["provider"], "idrac9")
        rec = self._record()
        self.assertEqual(rec["vnc"]["password"], vnc["password"])
        # Changed secret -> ack re-armed; account_id re-bound to it.
        self.assertFalse(rec["reported"])
        self.assertEqual(
            rec["account_id"], bmc_provision._account_id(rec))

    def test_password_never_on_argv(self):
        vnc = vnc_provision.provision_vnc(self.cfg)
        pw = vnc["password"]
        for argv in self.calls:
            self.assertNotIn(pw, argv)
            self.assertFalse(any(pw in str(a) for a in argv))
        # ...but it DID reach the BMC via the 0600 command file.
        self.assertIn("set iDRAC.VNCServer.Password %s" % pw,
                      self.file_body)
        self.assertIn("set iDRAC.VNCServer.Enable Enabled",
                      self.file_body)
        # The temp command file is unlinked after racadm -f.
        leftover = [f for f in os.listdir("/run")
                    if f.startswith("cops-vnc-")] \
            if os.path.isdir("/run") else []
        self.assertEqual(leftover, [])

    def test_preserves_existing_port(self):
        def run_port(argv, timeout=0, **kw):
            if argv[:3] == ["racadm", "get", "iDRAC.VNCServer"]:
                return 0, ("iDRAC.VNCServer.Enable=Enabled\n"
                           "iDRAC.VNCServer.Port=5910\n"), ""
            return self._fake_run(argv, timeout, **kw)
        vnc_provision.run.side_effect = run_port
        vnc = vnc_provision.provision_vnc(self.cfg)
        self.assertEqual(vnc["port"], 5910)
        self.assertIn("set iDRAC.VNCServer.Port 5910", self.file_body)

    # -- honest degrade ----------------------------------------------------

    def test_no_racadm_records_unsupported_reason(self):
        vnc_provision.have.side_effect = lambda n: False
        vnc = vnc_provision.provision_vnc(self.cfg)
        self.assertFalse(vnc["enabled"])
        self.assertEqual(vnc["reason"], "vnc_no_provisioning_tool")
        rec = self._record()
        # Even the failure outcome re-arms the beat so mgmt learns it.
        self.assertFalse(rec["reported"])

    def test_apply_failure_records_reason(self):
        def fail(argv, timeout=0, **kw):
            if argv[:2] == ["racadm", "-f"]:
                return 1, "", "ERROR: rejected"
            return self._fake_run(argv, timeout, **kw)
        vnc_provision.run.side_effect = fail
        vnc = vnc_provision.provision_vnc(self.cfg)
        self.assertFalse(vnc["enabled"])
        self.assertEqual(vnc["reason"], "vnc_provision_failed")
        self.assertEqual(vnc["provider"], "idrac9")

    def test_verify_failure_records_reason(self):
        state = {"applied": False}
        def flaky(argv, timeout=0, **kw):
            if argv[:2] == ["racadm", "-f"]:
                state["applied"] = True
                return 0, "", ""
            if argv[:3] == ["racadm", "get", "iDRAC.VNCServer"] and \
                    state["applied"]:
                # Post-apply readback disagrees -> verify_failed.
                return 0, ("iDRAC.VNCServer.Enable=Disabled\n"
                           "iDRAC.VNCServer.Port=5901\n"), ""
            return self._fake_run(argv, timeout, **kw)
        vnc_provision.run.side_effect = flaky
        vnc = vnc_provision.provision_vnc(self.cfg)
        self.assertFalse(vnc["enabled"])
        self.assertEqual(vnc["reason"], "vnc_verify_failed")

    # -- needs_vnc gate -----------------------------------------------------

    def test_needs_vnc_only_without_block(self):
        self.assertTrue(vnc_provision.needs_vnc(self.cfg))
        vnc_provision.provision_vnc(self.cfg)
        self.assertFalse(vnc_provision.needs_vnc(self.cfg))

    def test_needs_vnc_false_without_account(self):
        os.unlink(self.state)
        self.assertFalse(vnc_provision.needs_vnc(self.cfg))

    def test_locked_call_skips_outer_lock(self):
        vnc = vnc_provision.provision_vnc(self.cfg, _locked=True)
        self.assertTrue(vnc["enabled"])


if __name__ == "__main__":
    unittest.main()

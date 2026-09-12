#!/usr/bin/env python3
"""COPS Target Agent tests — profiles, action validation, privd allowlist.

Run: python3 tests/test_agent.py
No privileged operation is ever executed: privd tests exercise the operation
table, socket round-trips for read-only/unknown requests, and validation only.
"""

import json
import os
import sys
import tempfile
import threading
import time
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import actions, config, privd, privd_server  # noqa: E402
from cops_agent.collectors import identity as ident  # noqa: E402


def make_cfg(profile="compute", **kw):
    env = {"COPS_AGENT_PROFILE": profile,
           "COPS_AGENT_RUNTIME_DIR": tempfile.mkdtemp(prefix="cops-cfg-")}
    env.update(kw)
    saved = os.environ.copy()
    os.environ.update(env)
    try:
        cfg = config.AgentConfig()
    finally:
        os.environ.clear()
        os.environ.update(saved)
    return cfg


class ProfileTests(unittest.TestCase):
    def test_compute_collectors(self):
        cols = make_cfg("compute").collectors()
        for c in ("identity", "system", "cpu", "memory", "storage",
                  "network", "services", "processes", "ipmi"):
            self.assertIn(c, cols)
        self.assertIn("slurm_local", cols)

    def test_login_includes_user_activity(self):
        self.assertIn("user_activity", make_cfg("login").collectors())

    def test_controller_includes_slurm(self):
        self.assertIn("slurm_controller",
                      make_cfg("controller").collectors())

    def test_vm_guest_no_vm_reset_capability(self):
        cfg = make_cfg("vm-guest")
        self.assertIn("virt_guest", cfg.collectors())
        caps = cfg.capabilities(privd_available=True)
        self.assertIn("guest.read", caps)
        self.assertNotIn("vm.control", caps,
                         "a guest can never hard-reset/control VMs")

    def test_hypervisor_vm_ops(self):
        cfg = make_cfg("hypervisor")
        self.assertIn("virt_host", cfg.collectors())
        caps = cfg.capabilities(privd_available=False)
        self.assertIn("vm.read", caps)
        self.assertIn("vm.control", caps)

    def test_generic_exporter_parity(self):
        cols = make_cfg("generic").collectors()
        for c in ("system", "cpu", "memory", "storage", "network", "gpu",
                  "services", "processes", "users", "utilization",
                  "inventory", "ipmi", "telemetry"):
            self.assertIn(c, cols, "generic profile keeps exporter parity")

    def test_profile_invalid_falls_back(self):
        self.assertEqual(make_cfg("bogus-profile").profile, "generic")

    def test_privd_capabilities_gated(self):
        cfg = make_cfg("compute")
        self.assertNotIn("agent.update",
                         cfg.capabilities(privd_available=False))
        for cap in ("agent.update", "host.reboot", "host.shutdown"):
            self.assertIn(cap, cfg.capabilities(privd_available=True))


class ActionValidationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-agent-test-")
        self.cfg = make_cfg("compute")
        self.cfg.runtime_dir = self.tmp
        self.validator = actions.ActionValidator(
            self.cfg, replay_path=os.path.join(self.tmp, "seen.json"))
        self.identity = {"agent_id": "agent-xyz",
                         "os": {"hostname": "n1", "fqdn": "n1.example.edu"}}
        self.body = {
            "operation": "host.reboot",
            "request_id": "req-1",
            "target": "agent-xyz",
            "issued_at": time.time(),
            "expires_at": time.time() + 120,
        }

    def test_valid_request(self):
        ok, status, msg, rid = self.validator.validate(
            "host.reboot", dict(self.body), self.identity,
            authenticated=True)
        self.assertTrue(ok, msg)
        self.assertEqual(rid, "req-1")

    def test_unauthenticated(self):
        ok, status, _, _ = self.validator.validate(
            "host.reboot", dict(self.body), self.identity,
            authenticated=False)
        self.assertFalse(ok)
        self.assertEqual(status, "authorization")

    def test_wrong_target(self):
        b = dict(self.body, target="agent-other")
        ok, status, msg, _ = self.validator.validate(
            "host.reboot", b, self.identity, authenticated=True)
        self.assertFalse(ok)
        self.assertIn("target", msg)

    def test_expired(self):
        b = dict(self.body, expires_at=time.time() - 1)
        ok, status, msg, _ = self.validator.validate(
            "host.reboot", b, self.identity, authenticated=True)
        self.assertFalse(ok)
        self.assertIn("expired", msg)

    def test_stale_issued_at(self):
        b = dict(self.body, issued_at=time.time() - 100000,
                 expires_at=time.time() + 120)
        ok, status, msg, _ = self.validator.validate(
            "host.reboot", b, self.identity, authenticated=True)
        self.assertFalse(ok)

    def test_replay_rejected(self):
        ok, _, _, _ = self.validator.validate(
            "host.reboot", dict(self.body), self.identity,
            authenticated=True)
        self.assertTrue(ok)
        ok, status, msg, _ = self.validator.validate(
            "host.reboot", dict(self.body), self.identity,
            authenticated=True)
        self.assertFalse(ok)
        self.assertIn("replay", msg.lower())

    def test_operation_mismatch(self):
        b = dict(self.body, operation="host.shutdown")
        ok, status, msg, _ = self.validator.validate(
            "host.reboot", b, self.identity, authenticated=True)
        self.assertFalse(ok)
        self.assertIn("mismatch", msg)

    def test_missing_request_id(self):
        b = dict(self.body)
        b.pop("request_id")
        ok, status, _, _ = self.validator.validate(
            "host.reboot", b, self.identity, authenticated=True)
        self.assertFalse(ok)
        self.assertEqual(status, "invalid_request")


class PrivdAllowlistTests(unittest.TestCase):
    def test_only_fixed_operations(self):
        self.assertEqual(sorted(privd_server.OPERATIONS),
                         ["agent.update", "host.reboot", "host.shutdown"])

    def test_update_command_is_hardcoded(self):
        argv = privd_server._op_agent_update({})
        self.assertEqual(argv[0], "/usr/bin/dnf")
        self.assertIn("--disablerepo=*", argv)
        self.assertIn("--enablerepo=cops-agent", argv)
        self.assertEqual(argv[-1], "cops-target-agent")
        # No format placeholders, no remote-supplied package/repo.
        self.assertNotIn("{", " ".join(argv))

    def test_update_repo_only_from_broker_env(self):
        argv = privd_server._op_agent_update({"COPS_PRIVD_REPO": "custom"})
        self.assertIn("--enablerepo=custom", argv)
        self.assertEqual(argv[-1], "cops-target-agent")

    def test_reboot_shutdown_commands(self):
        self.assertEqual(privd_server._op_host_reboot({}),
                         ["/usr/bin/systemctl", "reboot"])
        self.assertEqual(privd_server._op_host_shutdown({}),
                         ["/usr/bin/systemctl", "poweroff"])

    def test_socket_rejects_unknown_and_handles_status(self):
        sock = os.path.join(tempfile.mkdtemp(prefix="privd-"), "privd.sock")
        jobs = os.path.join(os.path.dirname(sock), "jobs")
        os.makedirs(jobs)
        saved = privd_server.JOBS_DIR
        privd_server.JOBS_DIR = jobs
        server = privd_server._Server(sock, privd_server._Handler)
        t = threading.Thread(target=server.serve_forever, daemon=True)
        t.start()
        try:
            # Unknown operation rejected — never dispatched.
            res = privd.call(sock, "shell.exec", "req-x", timeout=5)
            self.assertFalse(res["ok"])
            self.assertIn("unsupported", res["error"])
            # Shell-string-as-operation rejected identically.
            res = privd.call(sock, "reboot; rm -rf /", "req-y", timeout=5)
            self.assertFalse(res["ok"])
            # job.status is read-only and safe.
            res = privd.call(sock, "job.status", "req-x", timeout=5)
            self.assertFalse(res["ok"])
            self.assertIn("unknown request_id", res["error"])
            # Nothing was ever written for the rejected ops.
            self.assertEqual(os.listdir(jobs), [])
        finally:
            server.shutdown()
            server.server_close()
            privd_server.JOBS_DIR = saved


class IdentityTests(unittest.TestCase):
    def test_machine_id_is_hashed(self):
        data = ident.collect_identity(make_cfg("generic"))
        mid = (data.get("asset") or {}).get("machine_id_hash", "")
        if mid:
            self.assertTrue(mid.startswith("sha256:"),
                            "raw machine-id never exposed")
            self.assertGreater(len(mid), 8)

    def test_identity_structure(self):
        data = ident.collect_identity(make_cfg("generic"))
        for key in ("agent_id", "asset", "os", "network", "ssh",
                    "virtualization"):
            self.assertIn(key, data, "identity payload has %s" % key)
        # No private key material anywhere in the document.
        blob = json.dumps(data)
        self.assertNotIn("PRIVATE KEY", blob)


if __name__ == "__main__":
    unittest.main(verbosity=2)

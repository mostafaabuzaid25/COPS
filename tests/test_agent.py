#!/usr/bin/env python3
"""COPS Target Agent tests — profiles, action validation, updater allowlist.

Run: python3 tests/test_agent.py
No privileged operation is ever executed: updater tests exercise the
operation table, staged-script content, and validation only.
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

from cops_agent import actions, config  # noqa: E402
from cops_agent import enroll  # noqa: E402
from cops_agent.collectors import identity as ident  # noqa: E402
from cops_updater import jobs as updater_jobs  # noqa: E402
from cops_updater import server as updater_server  # noqa: E402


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
        caps = cfg.capabilities(updater_available=True)
        self.assertIn("guest.read", caps)
        self.assertNotIn("vm.control", caps,
                         "a guest can never hard-reset/control VMs")

    def test_hypervisor_vm_ops(self):
        cfg = make_cfg("hypervisor")
        self.assertIn("virt_host", cfg.collectors())
        caps = cfg.capabilities(updater_available=False)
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

    def test_updater_capabilities_gated(self):
        cfg = make_cfg("compute")
        self.assertNotIn("agent.update",
                         cfg.capabilities(updater_available=False))
        for cap in ("agent.update", "host.reboot", "host.shutdown"):
            self.assertIn(cap, cfg.capabilities(updater_available=True))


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


class UpdaterOpsTests(unittest.TestCase):
    """cops-updater: fixed op table, staged pip update, validation only —
    no privileged operation is ever executed."""

    def _patch_jobs(self, fn):
        jobs = tempfile.mkdtemp(prefix="updater-jobs-")
        saved_j, saved_s = updater_jobs.JOBS_DIR, updater_server.JOBS_DIR
        updater_jobs.JOBS_DIR = updater_server.JOBS_DIR = jobs
        try:
            return fn(jobs)
        finally:
            updater_jobs.JOBS_DIR = saved_j
            updater_server.JOBS_DIR = saved_s

    def test_only_fixed_operations(self):
        # Immediate ops only — updates are staged through stage_update.
        self.assertEqual(sorted(updater_jobs.OPERATIONS),
                         ["agent.set_profile", "host.reboot",
                          "host.shutdown"])

    def test_update_script_is_pip_not_dnf(self):
        script = updater_jobs._UPDATE_SCRIPT
        self.assertIn("pip install --upgrade", script)
        self.assertIn("PIP_INDEX_URL", script)
        self.assertIn("pip-repo.conf", script)
        self.assertIn("systemctl restart cops-agent", script)
        self.assertIn("systemctl restart cops-updater", script)
        self.assertNotIn("dnf", script)
        self.assertNotIn("rpm -", script)

    def test_stage_update_validates_package_and_version(self):
        res = updater_jobs.stage_update("r1", "bash", "1.0", "https://x")
        self.assertFalse(res["accepted"])
        res = updater_jobs.stage_update("r2", "cops-agent",
                                        "1.0; rm -rf /", "https://x")
        self.assertFalse(res["accepted"])
        res = updater_jobs.stage_update("r3", "cops-agent", "1.0", "")
        self.assertFalse(res["accepted"])

    def test_stage_update_launches_transient_unit(self):
        import subprocess as sp
        calls = []
        orig_call = sp.call
        sp.call = lambda argv, **kw: calls.append(argv) or 0

        def go(jobs):
            res = updater_jobs.stage_update(
                "upd-x", "cops-agent", "1.1.0.dev11",
                "https://hpcmgmt1t:3836")
            self.assertTrue(res["accepted"])
            self.assertEqual(calls[0][0], "systemd-run")
            self.assertIn("cops-update-upd-x", calls[0])
            self.assertIn("cops-agent", calls[0])
            self.assertIn("1.1.0.dev11", calls[0])
            job = updater_jobs.job_state("upd-x")
            self.assertEqual(job["state"], "queued")
            self.assertEqual(job["op"], "cops-agent.update")
        try:
            self._patch_jobs(go)
        finally:
            sp.call = orig_call

    def test_update_in_flight_guard(self):
        def go(jobs):
            updater_jobs.save_job("upd-busy", state="running",
                                  op="cops-agent.update")
            rec = updater_server._update_in_flight()
            self.assertEqual(rec["request_id"], "upd-busy")
            # A failed update does not block the next one.
            updater_jobs.save_job("upd-busy", state="failed")
            self.assertIsNone(updater_server._update_in_flight())
            # Host ops never block updates.
            updater_jobs.save_job("rb-1", state="running",
                                  op="host.reboot")
            self.assertIsNone(updater_server._update_in_flight())
        self._patch_jobs(go)

    def test_run_operation_rejects_unknown(self):
        def go(jobs):
            res = updater_jobs.run_operation("shell.exec", "req-x")
            self.assertFalse(res["ok"])
            res = updater_jobs.run_operation("reboot; rm -rf /", "req-y")
            self.assertFalse(res["ok"])
            res = updater_jobs.run_operation("agent.update", "req-z")
            self.assertFalse(res["ok"])   # updates must stage, not run
            self.assertEqual(os.listdir(jobs), [])
        self._patch_jobs(go)

    def test_reboot_shutdown_detached(self):
        import subprocess as sp
        calls = []
        orig_call = sp.call
        sp.call = lambda argv, **kw: calls.append(argv) or 0

        def go(jobs):
            res = updater_jobs.run_operation("host.reboot", "rb-1")
            self.assertTrue(res["ok"])
            self.assertEqual(calls[0][:2],
                             ["systemd-run", "--unit"])
            self.assertIn("systemctl", calls[0])
            self.assertIn("reboot", calls[0])
            job = updater_jobs.job_state("rb-1")
            self.assertEqual(job["state"], "running")
        try:
            self._patch_jobs(go)
        finally:
            sp.call = orig_call

    def test_set_profile_validates(self):
        import subprocess as sp
        calls = []
        orig_call = sp.call
        sp.call = lambda argv, **kw: calls.append(argv) or 0

        def go(jobs):
            res = updater_jobs.run_operation(
                "agent.set_profile", "sp-1", params={"profile": "gpu"})
            self.assertTrue(res["ok"])
            self.assertIn("setup", calls[0])
            self.assertIn("gpu", calls[0])
            res = updater_jobs.run_operation(
                "agent.set_profile", "sp-2",
                params={"profile": "gpu; rm -rf /"})
            self.assertFalse(res["ok"])
        try:
            self._patch_jobs(go)
        finally:
            sp.call = orig_call


class EnrollmentTlsTests(unittest.TestCase):
    """Enroll POST TLS policy: verification is always on — --ca-cert pins
    the private CA, no --insecure opt-out exists.  Exercises a real TLS
    listener so verification behaviour is proven, not assumed."""

    @classmethod
    def setUpClass(cls):
        import http.server
        import ssl
        import subprocess
        cls.dir = tempfile.mkdtemp(prefix="enroll-tls-")
        key = os.path.join(cls.dir, "key.pem")
        crt = os.path.join(cls.dir, "crt.pem")
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-days", "1", "-subj", "/CN=localhost",
            "-keyout", key, "-out", crt], check=True,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.ca = crt

        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                self.rfile.read(n)
                body = json.dumps({"ok": True, "data": {
                    "certificate": "x", "agent_id": "agent-t"}}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        cls.server = http.server.HTTPServer(("127.0.0.1", 0), H)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(crt, key)
        cls.server.socket = ctx.wrap_socket(cls.server.socket,
                                            server_side=True)
        cls.port = cls.server.socket.getsockname()[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever,
                                      daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def _post(self, **kw):
        # CN=localhost cert — connect by name so hostname verification
        # (a real part of the --ca-cert path) is exercised too.
        return enroll._post_enroll(
            "https://localhost:%d" % self.port, "tok", {"csr": "x"}, **kw)

    def test_default_verifies_no_cert_none(self):
        # No --ca-cert, no --insecure: system-trust verification is applied
        # and a private self-signed cert is rejected (never CERT_NONE).
        import ssl
        with self.assertRaises((ssl.SSLError, Exception)) as cm:
            self._post()
        self.assertIn("CERTIFICATE_VERIFY_FAILED", str(cm.exception))

    def test_no_insecure_opt_out(self):
        # --insecure is retired: neither _post_enroll nor the setup CLI
        # accepts a verification-off flag anymore.
        import inspect
        self.assertNotIn("insecure",
                         inspect.signature(enroll._post_enroll).parameters)
        from cops_agent import cli
        self.assertNotIn("--insecure",
                         inspect.getsource(cli))

    def test_ca_cert_pins_and_passes(self):
        res = self._post(ca_file=self.ca)
        self.assertTrue(res.get("ok"))
        self.assertEqual(res["data"]["agent_id"], "agent-t")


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


class HeartbeatEdgeTests(unittest.TestCase):
    """Fleet self-heal: portless server URLs, repo-derived edge fallback,
    persisted heal, and updater job records that survive restarts."""

    def test_portless_server_gets_edge_port(self):
        cfg = make_cfg(COPS_AGENT_SERVER="https://copmgmt")
        self.assertEqual(cfg.server, "https://copmgmt:3836")

    def test_server_with_port_untouched(self):
        cfg = make_cfg(COPS_AGENT_SERVER="https://hpcmgmt1t:3836")
        self.assertEqual(cfg.server, "https://hpcmgmt1t:3836")

    def test_empty_server_stays_empty(self):
        with tempfile.NamedTemporaryFile(
                "w", suffix=".yml", delete=False) as f:
            f.write("profile: compute\nserver: \"\"\n")
            path = f.name
        try:
            cfg = make_cfg(COPS_AGENT_SERVER="", COPS_AGENT_CONFIG=path)
            self.assertEqual(cfg.server, "")
        finally:
            os.unlink(path)

    def test_edge_from_repo_strips_userinfo(self):
        from cops_agent import heartbeat
        with tempfile.NamedTemporaryFile(
                "w", suffix=".conf", delete=False) as f:
            f.write("index_url=https://cops:repo-abc@"
                    "hpcmgmt1t:3836/pypi/simple\n")
            path = f.name
        saved = heartbeat.REPO_FILE
        heartbeat.REPO_FILE = path
        try:
            self.assertEqual(heartbeat._edge_from_repo(),
                             "https://hpcmgmt1t:3836")
        finally:
            heartbeat.REPO_FILE = saved
            os.unlink(path)

    def test_edge_from_repo_missing(self):
        from cops_agent import heartbeat
        saved = heartbeat.REPO_FILE
        heartbeat.REPO_FILE = "/nonexistent/pip-repo.conf"
        try:
            self.assertEqual(heartbeat._edge_from_repo(), "")
        finally:
            heartbeat.REPO_FILE = saved

    def test_persist_server_rewrites_agent_yml(self):
        from cops_agent import heartbeat
        with tempfile.NamedTemporaryFile(
                "w", suffix=".yml", delete=False) as f:
            f.write("profile: compute\nserver: https://copmgmt\n"
                    "heartbeat_sec: 300\n")
            path = f.name
        try:
            cfg = make_cfg()
            cfg.config_path = path
            heartbeat._persist_server(cfg, "https://hpcmgmt1t:3836")
            with open(path) as fh:
                body = fh.read()
            self.assertIn("server: https://hpcmgmt1t:3836", body)
            self.assertNotIn("copmgmt\n", body.replace(
                "hpcmgmt1t:3836", ""))
            self.assertIn("heartbeat_sec: 300", body)
        finally:
            os.unlink(path)

    def test_updater_jobs_survive_restart(self):
        self.assertTrue(updater_jobs.JOBS_DIR.startswith("/var/lib/"),
                        "job records must live off tmpfs /run")


if __name__ == "__main__":
    unittest.main(verbosity=2)

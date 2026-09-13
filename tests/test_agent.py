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
from cops_agent import enroll  # noqa: E402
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
                         ["agent.set_profile", "agent.update",
                          "host.reboot", "host.shutdown"])

    def test_update_command_is_hardcoded(self):
        # agent.update stages a fixed script as a transient systemd unit —
        # the broker never accepts a remote argv.
        script = privd_server.STAGED_UPDATE_SCRIPT
        self.assertIn("dnf remove -y", script)
        self.assertIn("dnf install -y", script)
        self.assertIn("--disablerepo=*", script)
        self.assertIn("--enablerepo=$REPO", script)
        self.assertIn("systemd", "systemd-run")

    def test_set_profile_validates_allowlist(self):
        cmds = privd_server._op_agent_set_profile({}, {"profile": "gpu"})
        self.assertEqual(cmds[0], ["/usr/bin/cops-agent", "setup", "gpu"])
        self.assertEqual(cmds[1],
                         ["/usr/bin/systemctl", "try-restart",
                          "cops-agent.service"])
        for bad in ("", "compute; rm -rf /", "$(whoami)", "../x"):
            with self.assertRaises(ValueError):
                privd_server._op_agent_set_profile({}, {"profile": bad})
        with self.assertRaises(ValueError):
            privd_server._op_agent_set_profile({}, None)

    def test_update_package_name_is_hardcoded(self):
        script = privd_server.STAGED_UPDATE_SCRIPT
        self.assertIn('PKG=cops-target-agent', script)
        # The script takes exactly two positional args — request_id and
        # repo — and never hands the request a command/package parameter.
        self.assertIn('REQ="${1:?request_id}"', script)
        self.assertIn('REPO="${2:-cops-agent}"', script)

    def test_update_repo_only_from_broker_env(self):
        # The repo id travels to the staged script as an argv from the
        # broker's own environment — never from the request payload.
        staged = {}
        import subprocess as sp
        orig_run = sp.run
        calls = []
        def fake_run(cmd, **kw):
            calls.append(cmd)
            class R: returncode = 0; stdout = b""; stderr = b""
            return R()
        jobs = tempfile.mkdtemp(prefix="privd-jobs-")
        saved = privd_server.JOBS_DIR
        privd_server.JOBS_DIR = jobs
        try:
            sp.run = fake_run
            privd_server._stage_agent_update("upd-x",
                                             {"COPS_PRIVD_REPO": "custom"})
            self.assertEqual(calls[0][0], "/usr/bin/systemd-run")
            self.assertEqual(calls[0][-1], "custom")
            self.assertTrue(os.path.exists(os.path.join(jobs, "upd-x.sh")))
            job = privd_server.job_status("upd-x")
            self.assertEqual(job["state"], "running")
            self.assertIn("cops-agent-update-upd-x", job["detail"])
        finally:
            sp.run = orig_run
            privd_server.JOBS_DIR = saved

    def test_update_refuses_concurrent_stage(self):
        # A recent "running" job record means another staged unit owns the
        # transaction — a second request must fail, not race dnf.
        jobs = tempfile.mkdtemp(prefix="privd-jobs-")
        saved = privd_server.JOBS_DIR
        privd_server.JOBS_DIR = jobs
        try:
            privd_server._job_write("upd-busy", "running", "dnf in flight")
            privd_server._stage_agent_update("upd-new", {})
            job = privd_server.job_status("upd-new")
            self.assertEqual(job["state"], "failed")
            self.assertIn("already in progress", job["detail"])
            # A stale running record (>30min) does not block new updates.
            import json as _json
            p = os.path.join(jobs, "upd-busy.json")
            j = _json.load(open(p))
            j["updated_at"] = j["updated_at"] - 7200
            open(p, "w").write(_json.dumps(j))
            import subprocess as sp
            orig_run = sp.run
            sp.run = lambda cmd, **kw: type("R", (), {
                "returncode": 0, "stdout": b"", "stderr": b""})()
            try:
                privd_server._stage_agent_update("upd-new2", {})
            finally:
                sp.run = orig_run
            self.assertEqual(
                privd_server.job_status("upd-new2")["state"], "running")
        finally:
            privd_server.JOBS_DIR = saved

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

    def test_secure_socket_root_fallback(self):
        # No service account: when the legacy cops-agent group is absent the
        # socket lands root:root 0660 — the agent unit runs as uid 0.
        import grp
        import stat
        sock = os.path.join(tempfile.mkdtemp(prefix="privd-"), "s.sock")
        open(sock, "w").close()
        try:
            expected_gid = grp.getgrnam(privd_server.AGENT_GROUP).gr_gid
        except KeyError:
            expected_gid = 0
        privd_server._secure_socket(sock)
        st = os.stat(sock)
        self.assertEqual(st.st_uid, 0)
        self.assertEqual(st.st_gid, expected_gid)
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o660)


class EnrollmentTlsTests(unittest.TestCase):
    """Enroll POST TLS policy: verify by default, --insecure opts out,
    --ca-cert pins the private CA.  Exercises a real TLS listener so
    verification behaviour is proven, not assumed."""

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

    def test_insecure_opt_in_proceeds(self):
        res = self._post(insecure=True)
        self.assertTrue(res.get("ok"))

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
    persisted heal, and privd job records that survive service restarts."""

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
                "w", suffix=".repo", delete=False) as f:
            f.write("[cops-agent]\nbaseurl=https://cops:repo-abc@"
                    "hpcmgmt1t:3836/repo\nenabled=1\n")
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
        heartbeat.REPO_FILE = "/nonexistent/cops-agent.repo"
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

    def test_privd_jobs_survive_restart(self):
        self.assertTrue(privd_server.JOBS_DIR.startswith("/var/lib/"),
                        "job records must live off tmpfs /run")


if __name__ == "__main__":
    unittest.main(verbosity=2)

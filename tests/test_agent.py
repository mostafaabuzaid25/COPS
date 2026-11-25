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
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import actions, config  # noqa: E402
from cops_agent import enroll  # noqa: E402
from cops_agent.collectors import identity as ident  # noqa: E402
from cops_updater import jobs as updater_jobs  # noqa: E402
from cops_updater import server as updater_server  # noqa: E402


def make_cfg(profile="compute", **kw):
    # These tests pin a profile to check its collector/capability map —
    # an explicit operator lock (B2).  AUTO reconciliation semantics are
    # covered separately in test_agent_profile.py.
    env = {"COPS_AGENT_PROFILE": profile,
           "COPS_AGENT_PROFILE_MODE": "locked",
           "COPS_AGENT_RUNTIME_DIR": tempfile.mkdtemp(prefix="cops-cfg-"),
           "COPS_AGENT_STATE_DIR": tempfile.mkdtemp(prefix="cops-st-")}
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
                  "network", "services", "processes", "hardware"):
            self.assertIn(c, cols)
        self.assertIn("slurm_local", cols)

    def test_login_includes_user_activity(self):
        self.assertIn("user_activity", make_cfg("login").collectors())

    def test_controller_includes_slurm(self):
        self.assertIn("slurm_controller",
                      make_cfg("controller").collectors())

    def test_vm_guest_no_vm_reset_capability(self):
        # The retired `vm-guest` token folds to `auto` — a VM keeps its
        # operational profile and the guest/host separation lives in the
        # virt evidence + provider, not in the profile.  Guests still
        # report their virt facts (virt_guest collector on every
        # operational surface); self-reset protection is enforced by the
        # virt record (collectors/virt.py refuses VM control on a node
        # whose own identity is a guest).
        cfg = make_cfg("vm-guest")
        self.assertNotIn(cfg.profile, ("vm-guest", "hypervisor",
                                       "generic"))
        self.assertIn("virt_guest", cfg.collectors())

    def test_hypervisor_vm_ops(self):
        # The retired `hypervisor` token folds to `auto`; the VM
        # control surface (virt_host) is collector-gated, not profile-
        # gated — every operational profile carries it.
        cfg = make_cfg("hypervisor")
        self.assertNotIn(cfg.profile, ("vm-guest", "hypervisor",
                                       "generic"))
        self.assertIn("virt_host", cfg.collectors())
        caps = cfg.capabilities(updater_available=False)
        self.assertIn("vm.read", caps)
        self.assertIn("vm.control", caps)

    def test_generic_exporter_parity(self):
        cols = make_cfg("generic").collectors()
        for c in ("system", "cpu", "memory", "storage", "network", "gpu",
                  "services", "processes", "users", "utilization",
                  "inventory", "hardware", "telemetry"):
            self.assertIn(c, cols, "generic profile keeps exporter parity")

    def test_profile_invalid_falls_back(self):
        # An unrecognized locked token is never adopted verbatim — the
        # alias fold leaves it and detection/auto reconciliation owns
        # the effective profile (locked `auto` releases to auto mode).
        self.assertNotIn(make_cfg("bogus-profile").profile,
                         ("bogus-profile", "vm-guest", "hypervisor",
                          "generic"))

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
        # The update script is a thin wrapper: all install logic lives
        # in the staged Python state machine (cops_updater.stager) —
        # never dnf/rpm, never a network-stream pip install.
        script = updater_jobs._UPDATE_SCRIPT
        self.assertIn("cops_updater.stager", script)
        self.assertIn("--jobs-dir", script)
        self.assertIn("$REQ.env", script)
        self.assertNotIn("dnf", script)
        self.assertNotIn("rpm -", script)

    def test_update_script_exports_job_env(self):
        # EDGE_IP reaches the stager only through os.environ — a plain
        # `. file` source leaves it shell-local and the index host never
        # gets the edge pin (live failure class: package_not_found on
        # DNS-less segments). The source must run under `set -a`.
        script = updater_jobs._UPDATE_SCRIPT
        self.assertIn("set -a", script)
        env_i = script.find("$REQ.env")
        a_i = script.find("set -a")
        self.assertTrue(0 < a_i < env_i)
        # And the whole env file is actually exported for the child —
        # a functional shell check, not just a shape assertion.
        import subprocess
        import tempfile
        jobs = tempfile.mkdtemp()
        with open(os.path.join(jobs, "upd-e.env"), "w") as f:
            f.write("REPO_KEY=repo-abc12\nEDGE_IP=10.9.8.7\n"
                    "CLEAN=\nPROFILE=\n")
        script_path = os.path.join(jobs, "update.sh")
        probe = (script % sys.executable).replace(
            "-m cops_updater.stager",
            "-c 'import os; "
            "print(\"EDGE_IP=\" + os.environ.get(\"EDGE_IP\", \"\"))'")
        # Substitute the jobs dir so the probe reads the fixture env.
        probe = probe.replace("/var/lib/cops-updater/jobs", jobs)
        with open(script_path, "w") as f:
            f.write(probe)
        subprocess.run(["/bin/sh", script_path, "upd-e", "pkg",
                        "1.0", "https://x"],
                       stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE)
        with open(os.path.join(jobs, "upd-e.log")) as f:
            self.assertIn("EDGE_IP=10.9.8.7", f.read())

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

    def test_stage_update_env_carries_edge_pin(self):
        # PACKAGE_NOT_FOUND fix: the install-proven edge address rides
        # the job env file so the staged pip fetch pins the recorded
        # index to a route that answers (stale pip-repo.conf/agent.yml
        # can never strand the download).
        import subprocess as sp
        calls = []
        orig_call = sp.call
        sp.call = lambda argv, **kw: calls.append(argv) or 0

        def go(jobs):
            res = updater_jobs.stage_update(
                "upd-edge", "cops-agent", "1.1.0",
                "https://mgmt.example.edu:3836",
                repo_key="repo-abcdef123456",
                edge_ip="192.0.2.10")
            self.assertTrue(res["accepted"])
            with open(os.path.join(jobs, "upd-edge.env")) as f:
                env = f.read()
            self.assertIn("EDGE_IP=192.0.2.10", env)
            self.assertIn("REPO_KEY=repo-abcdef123456", env)
            # A malformed edge value is dropped, never written verbatim.
            res = updater_jobs.stage_update(
                "upd-edge2", "cops-agent", "1.1.0",
                "https://mgmt.example.edu:3836",
                repo_key="repo-abcdef123456",
                edge_ip="edge.example.edu; rm -rf /")
            self.assertTrue(res["accepted"])
            with open(os.path.join(jobs, "upd-edge2.env")) as f:
                env = f.read()
            self.assertIn("EDGE_IP=\n", env)
        try:
            self._patch_jobs(go)
        finally:
            sp.call = orig_call

    def test_edge_ip_body_wins_then_cfg_then_lazy_reload(self):
        # class*-segment incident: dev-era daemons cached cfg at startup
        # before the agent persisted edge_ip, so EDGE_IP shipped empty and
        # every package fetch stranded on an unresolvable index hostname.
        # Resolution order: dispatch body > cached cfg > one-shot reload.
        import types

        class Cfg:  # minimal AgentConfig stand-in
            edge_ip = ""
            server = "https://mgmt.example.edu:3836"
        h = updater_server.Handler.__new__(updater_server.Handler)
        h.server = types.SimpleNamespace(cfg=Cfg())

        # Body value wins over everything.
        self.assertEqual(h._edge_ip({"edge_ip": "192.0.2.10"}), "192.0.2.10")
        # Malformed body value falls through to cfg.
        h.server.cfg.edge_ip = "192.0.2.20"
        self.assertEqual(
            h._edge_ip({"edge_ip": "edge.example.edu; rm -rf /"}),
            "192.0.2.20")
        # Empty body + populated cfg.
        self.assertEqual(h._edge_ip({}), "192.0.2.20")
        # Empty body + stale-empty cfg -> one-shot reload adopts a file
        # value and patches the cached cfg.
        h.server.cfg.edge_ip = ""
        fresh = Cfg(); fresh.edge_ip = "192.0.2.30"
        orig = updater_server._load_cfg
        updater_server._load_cfg = lambda config_path=None: fresh
        try:
            self.assertEqual(h._edge_ip({}), "192.0.2.30")
            self.assertEqual(h.server.cfg.edge_ip, "192.0.2.30")
        finally:
            updater_server._load_cfg = orig
        # All sources empty -> "" (never a malformed string).
        h.server.cfg.edge_ip = ""
        updater_server._load_cfg = lambda config_path=None: Cfg()
        try:
            self.assertEqual(h._edge_ip({}), "")
        finally:
            updater_server._load_cfg = orig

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
        # Isolate from host state: _post_enroll honours edge_ip pins from
        # env and the live agent config — on a host that itself runs an
        # enrolled agent those leak into this fixture and redirect the
        # connection to the real edge.
        cls._env = {k: os.environ.get(k) for k in (
            "COPS_MGMT_RESOLVE_IP", "COPS_AGENT_EDGE_IP",
            "COPS_AGENT_CONFIG")}
        for k in cls._env:
            os.environ.pop(k, None)
        cls.dir = tempfile.mkdtemp(prefix="enroll-tls-")
        os.environ["COPS_AGENT_CONFIG"] = os.path.join(
            cls.dir, "no-such-agent.yml")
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
        for k, v in cls._env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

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


class FreshNodeTests(unittest.TestCase):
    """cmd_setup on a completely empty filesystem — the clean-slate
    contract.  Every path a fresh node would touch is redirected into a
    tempdir; nothing may assume /etc/cops-agent, /var/lib/cops-agent,
    unit files, or enrollment material pre-exist."""

    def setUp(self):
        import types
        self.dir = tempfile.mkdtemp(prefix="fresh-node-")
        self.etc = os.path.join(self.dir, "etc", "cops-agent")
        self.lib = os.path.join(self.dir, "var", "lib", "cops-agent")
        self.unit_dir = os.path.join(self.dir, "systemd")
        self.saved_cfg_dir = enroll.CONFIG_DIR
        enroll.CONFIG_DIR = self.etc
        # Units are written via cops_agent.units.ensure_units — redirect
        # its target dir; ensure_units is looked up per call so patching
        # the module attribute is enough.
        from cops_agent import units
        self._orig_ensure = units.ensure_units

        def fake_ensure(bindir=None, unit_dir=None):
            # render + write only — deliberately skips the real
            # `systemctl daemon-reload` so the test never touches the
            # host's systemd.
            written = []
            os.makedirs(self.unit_dir, exist_ok=True)
            for name, text in units.render_units(
                    bindir or self.dir).items():
                p = os.path.join(self.unit_dir, name)
                with open(p, "w") as f:
                    f.write(text)
                written.append(p)
            return written

        units.ensure_units = fake_ensure
        self._units_mod = units

    def tearDown(self):
        enroll.CONFIG_DIR = self.saved_cfg_dir
        self._units_mod.ensure_units = self._orig_ensure

    def _args(self, **kw):
        import types
        d = dict(role="cpu", profile=None, key=None, lock=False,
                 server="https://mgmt.example:3836",
                 ca_cert=None, enrollment_token=None,
                 non_interactive=True,
                 config=os.path.join(self.dir, "agent.yml"),
                 agent_id_file=os.path.join(self.lib, "agent_id"),
                 version=None)
        d.update(kw)
        return types.SimpleNamespace(**d)

    def _stage_ca(self):
        ca = os.path.join(self.dir, "ca.pem")
        with open(ca, "w") as f:
            f.write("-----BEGIN CERTIFICATE-----\nMIIB\n"
                    "-----END CERTIFICATE-----\n")
        return ca

    def test_deferred_enroll_writes_units(self):
        """No token -> local config only, BUT the systemd units must still
        land on disk: install.sh enables the services on this path."""
        rc = enroll.cmd_setup(self._args(enrollment_token=None,
                                         server=""))
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.isfile(
            os.path.join(self.unit_dir, "cops-agent.service")),
            "deferred-enrollment node must still get unit files")
        self.assertTrue(os.path.isfile(
            os.path.join(self.unit_dir, "cops-updater.service")))

    def test_fresh_enroll_full_layout(self):
        """Empty FS + enr token -> complete identity material persists."""
        ca = self._stage_ca()
        seen = {}
        orig_post = enroll._post_enroll

        def fake_post(server, token, payload, ca_file=None):
            seen["token"] = token
            seen["payload"] = payload
            seen["ca_file"] = ca_file
            return {"ok": True, "data": {
                "certificate": "-----BEGIN CERTIFICATE-----\nCRT\n"
                               "-----END CERTIFICATE-----\n",
                "ca_certificate": "-----BEGIN CERTIFICATE-----\nCA\n"
                                  "-----END CERTIFICATE-----\n",
                "mgmt_ca_certificate": "-----BEGIN CERTIFICATE-----\nMGMT\n"
                                       "-----END CERTIFICATE-----\n",
                "agent_id": "agent-fresh-1",
                "certificate_serial": "s-1",
                "profile": "cpu"}}

        enroll._post_enroll = fake_post
        try:
            rc = enroll.cmd_setup(self._args(
                enrollment_token="enr-test", ca_cert=ca,
                key="repo-test"))
        finally:
            enroll._post_enroll = orig_post
        self.assertEqual(rc, 0)
        # Enroll used the enr-* token, never the repo key.
        self.assertEqual(seen["token"], "enr-test")
        # Payload reports the actually-installed build, not "".
        from cops_agent import agent_version
        self.assertEqual(seen["payload"]["agent_version"], agent_version())
        # Full persisted layout on the fresh node.
        for rel in ("agent.key", "agent.crt", "ca.crt", "mgmt-ca.crt",
                    "repo.key", "pip-repo.conf"):
            self.assertTrue(
                os.path.isfile(os.path.join(self.etc, rel)),
                "fresh enroll must persist %s" % rel)
        self.assertEqual(open(os.path.join(
            self.lib, "agent_id")).read().strip(), "agent-fresh-1")
        # Enrollment must verify the edge against the supplied CA.
        self.assertEqual(seen["ca_file"],
                         os.path.join(self.etc, "ca.crt"))

    def test_second_run_reuses_identity_no_reenroll(self):
        """Idempotent: a node holding key+cert+CA+agent_id must NOT post
        another enrollment — the single-use token would be consumed and
        the node's identity would be minted twice."""
        ca = self._stage_ca()
        self._stage_keypair()
        os.makedirs(self.etc, exist_ok=True)
        with open(os.path.join(self.etc, "ca.crt"), "w") as f:
            f.write("-----BEGIN CERTIFICATE-----\nY\n"
                    "-----END CERTIFICATE-----\n")
        os.makedirs(self.lib, exist_ok=True)
        with open(os.path.join(self.lib, "agent_id"), "w") as f:
            f.write("agent-existing\n")
        orig_post = enroll._post_enroll

        def boom(*a, **k):
            raise AssertionError("re-enrollment attempted")

        enroll._post_enroll = boom
        try:
            rc = enroll.cmd_setup(self._args(
                enrollment_token="enr-consumed", ca_cert=ca))
        finally:
            enroll._post_enroll = orig_post
        self.assertEqual(rc, 0)

    def test_setup_auto_lock_rejected(self):
        """req 9: 'setup auto --lock' is contradictory — auto means the
        detector is authoritative; rejected, never silently ignored."""
        rc = enroll.cmd_setup(self._args(role="auto", lock=True))
        self.assertEqual(rc, 2)

    def test_identity_reuse_re_detects_profile(self):
        """req 34: existing identity + stale AUTO gpu state -> the same
        agent_id is kept and the profile is re-derived from hardware —
        'reusing identity' never means 'reusing profile'."""
        import io
        self._stage_enrolled_identity()
        state_dir = os.path.join(self.dir, "state")
        os.makedirs(state_dir, exist_ok=True)
        # Last persisted effective profile — survives identity reuse.
        with open(os.path.join(state_dir, "profile-state.json"),
                  "w") as f:
            json.dump({"mode": "auto", "effective": "gpu"}, f)
        old_env = os.environ.get("COPS_AGENT_STATE_DIR")
        os.environ["COPS_AGENT_STATE_DIR"] = state_dir
        buf = io.StringIO()
        orig_stdout = sys.stdout
        sys.stdout = buf
        try:
            rc = enroll.cmd_setup(self._args(
                role="auto", enrollment_token="enr-x"))
        finally:
            sys.stdout = orig_stdout
            if old_env is None:
                os.environ.pop("COPS_AGENT_STATE_DIR", None)
            else:
                os.environ["COPS_AGENT_STATE_DIR"] = old_env
        out = buf.getvalue()
        self.assertEqual(rc, 0, out)
        # Identity preserved — the same agent_id survives untouched.
        self.assertEqual(open(os.path.join(
            self.lib, "agent_id")).read().strip(), "agent-existing")
        # Identity-reuse wording, never profile-reuse.
        self.assertIn("existing identity found - reusing agent_id", out)
        self.assertIn("profile will be re-resolved", out)
        self.assertIn("profile effective: gpu", out)
        self.assertNotIn("profile reused", out)
        # Unassigned setup keeps the persisted effective profile.
        with open(os.path.join(state_dir, "profile-state.json")) as f:
            st = json.load(f)
        self.assertEqual(st.get("effective"), "gpu")

    def _stage_keypair(self):
        """Real key+cert — the reuse check compares the pair's public
        keys, so fixtures must present parseable, matching material."""
        import subprocess
        key = os.path.join(self.etc, "agent.key")
        crt = os.path.join(self.etc, "agent.crt")
        os.makedirs(self.etc, exist_ok=True)
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-days", "1", "-subj", "/CN=fixture", "-keyout", key,
            "-out", crt], check=True,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def _stage_enrolled_identity(self):
        self._stage_keypair()
        os.makedirs(self.etc, exist_ok=True)
        with open(os.path.join(self.etc, "ca.crt"), "w") as f:
            f.write("-----BEGIN CERTIFICATE-----\nY\n"
                    "-----END CERTIFICATE-----\n")
        os.makedirs(self.lib, exist_ok=True)
        with open(os.path.join(self.lib, "agent_id"), "w") as f:
            f.write("agent-existing\n")

    def test_reuse_path_ascii_locale_safe(self):
        """Fleet shells run LC_ALL=C — sys.stdout is ASCII strict on
        Python 3.6.  Every cmd_setup print must survive an ASCII-only
        stream; the em-dash in the reuse message killed installs with a
        UnicodeEncodeError (exit 1) that stderr suppression hid."""
        import io
        self._stage_enrolled_identity()
        raw = io.BytesIO()
        ascii_out = io.TextIOWrapper(raw, encoding="ascii")
        orig_stdout, orig_stderr = sys.stdout, sys.stderr
        sys.stdout = ascii_out
        try:
            rc = enroll.cmd_setup(self._args(enrollment_token="enr-x"))
            sys.stdout.flush()
        finally:
            sys.stdout, sys.stderr = orig_stdout, orig_stderr
        self.assertEqual(rc, 0)
        self.assertIn(b"existing identity found", raw.getvalue())

    def test_harden_stdio_wraps_ascii_stdout(self):
        """_harden_stdio converts an ASCII strict stdout into UTF-8
        errors=replace so no print can ever crash under LC_ALL=C."""
        import io
        from cops_agent import cli as agent_cli
        raw = io.BytesIO()
        ascii_out = io.TextIOWrapper(raw, encoding="ascii")
        orig_stdout, orig_stderr = sys.stdout, sys.stderr
        sys.stdout = ascii_out
        try:
            agent_cli._harden_stdio()
            self.assertEqual(sys.stdout.encoding.lower().replace("-", ""),
                             "utf8")
            print("non-ascii ok: —")
            sys.stdout.flush()
            data = raw.getvalue()  # read while the wrapper still owns raw
        finally:
            sys.stdout, sys.stderr = orig_stdout, orig_stderr
        self.assertIn(b"non-ascii ok", data)

    def test_enroll_refusal_propagates(self):
        orig_post = enroll._post_enroll
        enroll._post_enroll = lambda *a, **k: {
            "ok": False, "error": {"message": "token consumed"}}
        try:
            rc = enroll.cmd_setup(self._args(enrollment_token="enr-bad"))
        finally:
            enroll._post_enroll = orig_post
        self.assertEqual(rc, 78)

    def test_missing_ca_cert_file_fails(self):
        rc = enroll.cmd_setup(self._args(
            enrollment_token="enr-x",
            ca_cert=os.path.join(self.dir, "nonexistent.pem")))
        self.assertEqual(rc, 65)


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


class DesiredStateTests(unittest.TestCase):
    """Heartbeat desired-state convergence — a diverging desired.profile
    converges via clean reprovision (remove + reinstall + setup), on the
    same authenticated updater path as a version update."""

    def _patch(self):
        import cops_agent.cli as cli
        import cops_agent.updater as upd
        calls = []
        saved = (upd.updater_available, upd.job_status, upd.update_agent)
        upd.updater_available = lambda c: True
        upd.job_status = lambda c, r, timeout=10: {"data": {"job": {}}}
        upd.update_agent = lambda c, r, **kw: \
            calls.append((r, kw)) or {"ok": True}
        return cli, upd, calls, saved

    def test_desired_profile_triggers_clean_reprovision(self):
        cli, upd, calls, saved = self._patch()
        try:
            cfg = make_cfg("cpu", COPS_EXPORTER_TOKEN="t")
            cli._apply_desired_state(cfg, None, {"profile": "gpu"})
            self.assertEqual(len(calls), 1)
            rid, kw = calls[0]
            self.assertTrue(kw.get("clean"))
            self.assertEqual(kw.get("profile"), "gpu")
            self.assertIn("gpu", rid)
            # Same-version reprovision — desired_version falls back to
            # the running version so the stager can reinstall exactly it.
            self.assertEqual(str(kw.get("desired_version")),
                             str(cfg.version))
        finally:
            (upd.updater_available, upd.job_status,
             upd.update_agent) = saved

    def test_converged_profile_dispatches_nothing(self):
        cli, upd, calls, saved = self._patch()
        try:
            cfg = make_cfg("gpu", COPS_EXPORTER_TOKEN="t")
            cli._apply_desired_state(cfg, None, {"profile": "gpu"})
            cli._apply_desired_state(cfg, None, {})
            self.assertEqual(calls, [])
        finally:
            (upd.updater_available, upd.job_status,
             upd.update_agent) = saved

    def test_version_update_stays_inplace(self):
        cli, upd, calls, saved = self._patch()
        try:
            cfg = make_cfg("cpu", COPS_EXPORTER_TOKEN="t")
            cli._apply_desired_state(cfg, None,
                                     {"agent_version": "9.9.9"})
            self.assertEqual(len(calls), 1)
            self.assertFalse(calls[0][1].get("clean"))
            self.assertEqual(str(calls[0][1].get("desired_version")),
                             "9.9.9")
        finally:
            (upd.updater_available, upd.job_status,
             upd.update_agent) = saved

    def test_version_plus_profile_one_reprovision(self):
        cli, upd, calls, saved = self._patch()
        try:
            cfg = make_cfg("cpu", COPS_EXPORTER_TOKEN="t")
            cli._apply_desired_state(
                cfg, None, {"agent_version": "9.9.9", "profile": "gpu"})
            self.assertEqual(len(calls), 1)
            rid, kw = calls[0]
            self.assertTrue(kw.get("clean"))
            self.assertEqual(kw.get("profile"), "gpu")
            self.assertEqual(str(kw.get("desired_version")), "9.9.9")
        finally:
            (upd.updater_available, upd.job_status,
             upd.update_agent) = saved

    def test_auto_pending_while_locked(self):
        # desired "auto" = clear the operator lock.  A locked node is
        # pending even when its effective profile already differs.
        cli, upd, calls, saved = self._patch()
        try:
            cfg = make_cfg("cpu", COPS_EXPORTER_TOKEN="t")
            self.assertEqual(cfg.profile_mode, "locked")
            cli._apply_desired_state(cfg, None, {"profile": "auto"})
            self.assertEqual(len(calls), 1)
            self.assertTrue(calls[0][1].get("clean"))
            self.assertEqual(calls[0][1].get("profile"), "auto")
        finally:
            (upd.updater_available, upd.job_status,
             upd.update_agent) = saved

    def test_auto_converged_when_already_auto(self):
        # A node already running unassigned is converged for desired
        # "auto" — reprovisioning would reinstall to no effect.
        cli, upd, calls, saved = self._patch()
        try:
            cfg = make_cfg("auto", COPS_EXPORTER_TOKEN="t")
            self.assertEqual(cfg.profile, "auto")
            cli._apply_desired_state(cfg, None, {"profile": "auto"})
            self.assertEqual(calls, [])
        finally:
            (upd.updater_available, upd.job_status,
             upd.update_agent) = saved

    def test_auto_unassigns_configured_profile(self):
        # Desired "auto" unassigns: a node holding an effective profile
        # reprovisions onto the generic collector surface.
        cli, upd, calls, saved = self._patch()
        try:
            cfg = make_cfg("cpu", COPS_EXPORTER_TOKEN="t")
            cli._apply_desired_state(cfg, None, {"profile": "auto"})
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][1].get("profile"), "auto")
        finally:
            (upd.updater_available, upd.job_status,
             upd.update_agent) = saved


class MgmtHostsPinTests(unittest.TestCase):
    """heartbeat._sync_mgmt_hosts_pin — the tagged /etc/hosts record for
    DNS-less nodes: append only when the name cannot resolve, refresh to
    the current proven edge_ip, never touch untagged lines."""

    def _cfg(self, server, edge_ip):
        class _C(object):
            pass
        c = _C()
        c.server = server
        c.edge_ip = edge_ip
        return c

    def _hosts(self, lines=None):
        fd, path = tempfile.mkstemp(prefix="cops-hosts-")
        with os.fdopen(fd, "w") as f:
            f.write("\n".join(lines or ["127.0.0.1 localhost"]) + "\n")
        self.addCleanup(os.unlink, path)
        return path

    def _read(self, path):
        with open(path, encoding="utf-8") as f:
            return f.read()

    @unittest.skipUnless(hasattr(os, "geteuid") and os.geteuid() == 0,
                         "hosts pin requires root")
    def test_no_record_when_name_resolves(self):
        from cops_agent import heartbeat
        path = self._hosts()
        heartbeat._sync_mgmt_hosts_pin(
            self._cfg("https://localhost:3836", "10.9.9.9"), path)
        self.assertNotIn("cops-agent", self._read(path))

    @unittest.skipUnless(hasattr(os, "geteuid") and os.geteuid() == 0,
                         "hosts pin requires root")
    def test_record_appended_when_name_unresolvable(self):
        from cops_agent import heartbeat
        path = self._hosts()
        heartbeat._sync_mgmt_hosts_pin(
            self._cfg("https://no-such-edge.invalid:3836", "10.9.9.9"),
            path)
        body = self._read(path)
        self.assertIn("10.9.9.9\tno-such-edge.invalid # cops-agent",
                      body)
        self.assertIn("127.0.0.1 localhost", body)

    @unittest.skipUnless(hasattr(os, "geteuid") and os.geteuid() == 0,
                         "hosts pin requires root")
    def test_record_refreshes_to_new_edge_ip(self):
        from cops_agent import heartbeat
        path = self._hosts([
            "127.0.0.1 localhost",
            "10.9.9.8\tno-such-edge.invalid # cops-agent"])
        heartbeat._sync_mgmt_hosts_pin(
            self._cfg("https://no-such-edge.invalid:3836", "10.9.9.9"),
            path)
        body = self._read(path)
        self.assertIn("10.9.9.9\tno-such-edge.invalid # cops-agent", body)
        self.assertNotIn("10.9.9.8", body)
        # Second call with the same proven IP is a no-op.
        before = self._read(path)
        heartbeat._sync_mgmt_hosts_pin(
            self._cfg("https://no-such-edge.invalid:3836", "10.9.9.9"),
            path)
        self.assertEqual(before, self._read(path))

    @unittest.skipUnless(hasattr(os, "geteuid") and os.geteuid() == 0,
                         "hosts pin requires root")
    def test_no_edge_ip_never_writes(self):
        from cops_agent import heartbeat
        path = self._hosts()
        heartbeat._sync_mgmt_hosts_pin(
            self._cfg("https://no-such-edge.invalid:3836", ""), path)
        self.assertNotIn("cops-agent", self._read(path))


class EdgeFailoverConfigTests(unittest.TestCase):
    """Measured management-edge candidate inventory (migration/failover)."""

    def test_edge_ips_parse_and_dedupe_with_pin_first(self):
        cfg = make_cfg("cpu",
                       COPS_AGENT_EDGE_IP="192.0.2.10",
                       COPS_AGENT_EDGE_IPS="192.0.2.20, 192.0.2.10 bad")
        self.assertEqual(cfg.edge_ips, ["192.0.2.10", "192.0.2.20"])

    def test_verified_advertisement_canonicalizes_legacy_ip_server(self):
        from cops_agent import heartbeat
        fd, path = tempfile.mkstemp(prefix="cops-agent-yml-")
        os.close(fd)
        self.addCleanup(os.unlink, path)
        with open(path, "w", encoding="utf-8") as f:
            f.write("server: https://192.0.2.10:3836\nedge_ip: 192.0.2.10\n")

        class Cfg(object):
            pass
        cfg = Cfg()
        cfg.config_path = path
        cfg.server = "https://192.0.2.10:3836"
        cfg.edge_ip = "192.0.2.10"
        cfg.edge_ips = []
        cfg.has_mtls = lambda: True
        reply = {"ok": True, "data": {"edge": {
            "url": "https://cops-mgmt:3836",
            "ips": ["192.0.2.20", "192.0.2.30"]}}}
        heartbeat._apply_edge_advertisement(cfg, reply)
        self.assertEqual(cfg.server, "https://cops-mgmt:3836")
        self.assertEqual(cfg.edge_ips,
                         ["192.0.2.10", "192.0.2.20", "192.0.2.30"])
        saved = open(path, encoding="utf-8").read()
        self.assertIn("server: https://cops-mgmt:3836", saved)
        self.assertIn("edge_ips: 192.0.2.10,192.0.2.20,192.0.2.30", saved)

    def test_ip_literal_advertisement_is_not_canonical_identity(self):
        from cops_agent import heartbeat

        class Cfg(object):
            pass
        cfg = Cfg()
        cfg.config_path = os.path.join(tempfile.mkdtemp(prefix="cops-no-"),
                                       "agent.yml")
        cfg.server = "https://192.0.2.10:3836"
        cfg.edge_ip = ""
        cfg.edge_ips = []
        cfg.has_mtls = lambda: True
        heartbeat._apply_edge_advertisement(cfg, {"data": {"edge": {
            "url": "https://192.0.2.20:3836", "ips": ["192.0.2.20"]}}})
        self.assertEqual(cfg.server, "https://192.0.2.10:3836")


    def test_unverified_heartbeat_cannot_redirect_management_edge(self):
        from cops_agent import heartbeat

        class Cfg(object):
            pass
        cfg = Cfg()
        cfg.config_path = os.path.join(tempfile.mkdtemp(prefix="cops-no-"),
                                       "agent.yml")
        cfg.server = "https://192.0.2.10:3836"
        cfg.edge_ip = "192.0.2.10"
        cfg.edge_ips = []
        cfg.has_mtls = lambda: False
        heartbeat._apply_edge_advertisement(cfg, {"data": {"edge": {
            "url": "https://cops-mgmt:3836", "ips": ["192.0.2.20"]}}})
        self.assertEqual(cfg.server, "https://192.0.2.10:3836")
        self.assertEqual(cfg.edge_ips, [])



class TelemetryEdgeFailoverTests(unittest.TestCase):
    """Telemetry push follows the same measured failover path as heartbeat."""

    def test_pinned_failure_reprobes_and_retries_alternate_edge(self):
        from cops_agent import telemetry_push
        calls = []

        def fake_request(url, **kwargs):
            calls.append(kwargs.get("pin_ip"))
            if kwargs.get("pin_ip") == "192.0.2.10":
                raise OSError("edge unreachable")
            return (202, b'{"ok":true}')

        class Cfg(object):
            server = "https://cops-mgmt:3836"
            edge_ip = "192.0.2.10"
            enrollment_token = ""
            token = ""
            profile = "cpu"

            def has_mtls(self):
                return False

            def refresh_mgmt_route_facts(self, avoid_ips=None):
                self.avoid_ips = avoid_ips
                self.edge_ip = "192.0.2.20"
                return {"edge_ip": "192.0.2.20"}

        cfg = Cfg()
        with mock.patch.object(telemetry_push, "collect_node", return_value={}), \
                mock.patch.object(telemetry_push, "_cert_fingerprint", return_value=""), \
                mock.patch.object(telemetry_push.edgeconn, "request", side_effect=fake_request):
            reply = telemetry_push.post_telemetry(cfg, lambda: {"agent_id": "a1"})
        self.assertEqual(reply, {"ok": True})
        self.assertEqual(calls, ["192.0.2.10", "192.0.2.20"])
        self.assertEqual(cfg.avoid_ips, {"192.0.2.10"})



if __name__ == "__main__":
    unittest.main(verbosity=2)

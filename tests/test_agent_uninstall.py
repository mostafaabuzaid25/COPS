#!/usr/bin/env python3
"""Agent self-removal (agent.uninstall) contract tests.

Run: python3 tests/test_agent_uninstall.py

Invariants under test:
  * /api/agent/uninstall maps to the fixed operation agent.uninstall;
  * uninstall is staged (transient unit), never run_operation;
  * the removal script lives under /run — outside every path it deletes;
  * the script removes units, both wheels, enrollment creds, identity,
    runtime state and /etc/hosts pins — and self-deletes;
  * the venv rm -rf is pattern-guarded (*_cops_agent*) — a foreign
    interpreter path can never be erased;
  * request_id is sanitized before touching a filename;
  * the op is management-only (absent from SELF_OPS), rides the
    idempotency + in-flight gates like updates.
"""

import os
import sys
import tempfile
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

import cops_updater.jobs as jobs  # noqa: E402


class UninstallScriptContract(unittest.TestCase):

    def test_script_removes_all_units(self):
        for unit in ("cops-agent", "cops-updater", "cops-exporter",
                     "cops-privd"):
            self.assertIn(unit, jobs._UNINSTALL_SCRIPT)
        self.assertIn("multi-user.target.wants", jobs._UNINSTALL_SCRIPT)
        self.assertIn(".service.d", jobs._UNINSTALL_SCRIPT)

    def test_script_purges_state_and_credentials(self):
        for path in ("/etc/cops-agent", "/var/lib/cops-agent",
                     "/var/lib/cops-updater"):
            self.assertIn(path, jobs._UNINSTALL_SCRIPT)
        self.assertIn("# cops-agent", jobs._UNINSTALL_SCRIPT)  # hosts pins

    def test_script_venv_guard(self):
        # rm -rf may only fire on *_cops_agent* roots — nothing else.
        self.assertIn("*_cops_agent*", jobs._UNINSTALL_SCRIPT)
        self.assertIn("$VENV/bin/pip", jobs._UNINSTALL_SCRIPT)

    def test_script_self_deletes_and_reloads(self):
        self.assertIn('rm -f "$0"', jobs._UNINSTALL_SCRIPT)
        self.assertGreaterEqual(jobs._UNINSTALL_SCRIPT.count(
            "systemctl daemon-reload"), 2)


class StageUninstall(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cops-uninstall-test-")
        jobs.JOBS_DIR = self.tmp

    def test_dispatch_runs_transient_unit_under_run(self):
        calls = []
        with mock.patch.object(jobs.subprocess, "call",
                               side_effect=lambda a: calls.append(a) or 0):
            res = jobs.stage_uninstall("req-abc-1")
        self.assertTrue(res["accepted"])
        argv = calls[0]
        self.assertEqual(argv[0], "systemd-run")
        self.assertIn("cops-uninstall-req-abc-1", argv)
        run_script = argv[argv.index("/bin/sh") + 1]
        # The script must NOT live under a path it deletes.
        self.assertTrue(run_script.startswith("/run/"))
        self.assertNotIn("/var/lib/cops-updater", run_script)
        self.assertTrue(os.path.isfile(run_script))
        os.unlink(run_script)

    def test_request_id_sanitized_for_paths(self):
        calls = []
        with mock.patch.object(jobs.subprocess, "call",
                               side_effect=lambda a: calls.append(a) or 0):
            res = jobs.stage_uninstall("../etc/evil")
        # '../etc/evil' sanitizes to 'etcevil' — never a traversal.
        self.assertTrue(res["accepted"])
        argv = calls[0]
        self.assertIn("cops-uninstall-etcevil", argv)
        self.assertNotIn("..", " ".join(argv))

    def test_empty_request_id_rejected(self):
        res = jobs.stage_uninstall("!!!")
        self.assertFalse(res["accepted"])

    def test_job_recorded(self):
        with mock.patch.object(jobs.subprocess, "call", return_value=0):
            jobs.stage_uninstall("req-record-1")
        rec = jobs.load_job("req-record-1")
        self.assertIsNotNone(rec)
        self.assertEqual(rec.get("op"), "agent.uninstall")
        path = "/run/cops-uninstall-req-record-1.sh"
        if os.path.isfile(path):
            os.unlink(path)


class ServerWiring(unittest.TestCase):

    def setUp(self):
        self.src = open(os.path.join(REPO, "agent", "cops_updater",
                                     "server.py"), encoding="utf-8").read()

    def test_endpoint_mapped(self):
        self.assertIn('"/api/agent/uninstall": "agent.uninstall"', self.src)

    def test_management_only(self):
        # SELF_OPS must never contain the uninstall path — the node's own
        # cert cannot self-destroy.
        self.assertIn('SELF_OPS = {"/api/update-agent", "/api/job-status"}',
                      self.src)

    def test_staged_dispatch(self):
        self.assertIn("stage_uninstall(request_id)", self.src)
        self.assertIn('"/api/agent/uninstall"', self.src)


if __name__ == "__main__":
    unittest.main(verbosity=2)

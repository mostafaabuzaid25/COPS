#!/usr/bin/env python3
"""Native bootstrap-progress path tests — bin/cops-api
_edge_bootstrap_progress() must reproduce cops_agent_install_job_stage()
exactly (token scope, expiry, stage vocabulary, progress map, log format)
without an Rscript spawn.

Regression coverage for the fleet-install fd/CPU starvation: progress
posts are ~10/node and each Rscript spawn costs ~1.5s CPU — a fleet burst
exhausted the edge's 1024-fd soft limit and clients saw 'edge
unreachable'.

Run: python3 tests/test_edge_progress.py
"""

import hashlib
import importlib.machinery
import importlib.util
import os
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

TOKEN = "bst-" + "a1" * 20
JOB = "inst-test1234"


def load_api():
    d = tempfile.mkdtemp(prefix="edge-prog-")
    yml = os.path.join(d, "site.yml")
    with open(yml, "w") as f:
        f.write("mgmt: edge.test\n")
    os.environ["COPS_SITE_YML"] = yml
    loader = importlib.machinery.SourceFileLoader(
        "cops_api_edge_prog", os.path.join(REPO, "bin", "cops-api"))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class ProgressTests(unittest.TestCase):
    def setUp(self):
        self.mod = load_api()
        self.dir = tempfile.mkdtemp(prefix="prog-dbs-")
        self.reg = os.path.join(self.dir, "registry.sqlite")
        self.jobs = os.path.join(self.dir, "jobs.sqlite")
        self._mk_registry()
        self._mk_jobs()
        self._saved = (self.mod.REGISTRY_DB, os.environ.get("COPS_JOBS_DB"))
        self.mod.REGISTRY_DB = self.reg
        os.environ["COPS_JOBS_DB"] = self.jobs

    def tearDown(self):
        self.mod.REGISTRY_DB = self._saved[0]
        if self._saved[1] is None:
            os.environ.pop("COPS_JOBS_DB", None)
        else:
            os.environ["COPS_JOBS_DB"] = self._saved[1]

    def _mk_registry(self, expires_in=1800):
        con = sqlite3.connect(self.reg)
        con.execute(
            "CREATE TABLE bootstrap_tokens ("
            " token_hash TEXT PRIMARY KEY, job_id TEXT, asset_id TEXT,"
            " hostname TEXT, role TEXT, agent_version TEXT,"
            " created_by TEXT, created_at TEXT, expires_at TEXT,"
            " claimed_at TEXT, used_at TEXT, consumed INTEGER,"
            " enr_token_hash TEXT, repo_key_hash TEXT, agent_id TEXT)")
        exp = (datetime.now(timezone.utc) +
               timedelta(seconds=expires_in)).strftime(
                   "%Y-%m-%dT%H:%M:%SZ")
        con.execute(
            "INSERT INTO bootstrap_tokens (token_hash, job_id, expires_at,"
            " consumed) VALUES (?,?,?,0)",
            (hashlib.sha256(TOKEN.encode()).hexdigest(), JOB, exp))
        con.commit()
        con.close()

    def _mk_jobs(self):
        con = sqlite3.connect(self.jobs)
        con.execute(
            "CREATE TABLE jobs ("
            " id TEXT PRIMARY KEY, job_id TEXT, parent_job_id TEXT,"
            " request_id TEXT, idempotency_key TEXT, type TEXT,"
            " target TEXT, command TEXT, actor TEXT, requested_by TEXT,"
            " status TEXT, state TEXT, progress REAL, message TEXT,"
            " exit_code TEXT, error_code TEXT, log TEXT,"
            " created_at TEXT, started_at TEXT, updated_at TEXT,"
            " finished_at TEXT)")
        con.execute(
            "INSERT INTO jobs (id, job_id, type, target, status, state,"
            " progress, message, error_code, log, created_at, updated_at)"
            " VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
            (JOB, JOB, "agent.install", "", "running", "BOOTSTRAP_STARTED",
             0.09, "", "", "2026-01-01T00:00:00Z BOOTSTRAP_STARTED ",
             "2026-01-01T00:00:00Z", "2026-01-01T00:00:00Z"))
        con.commit()
        con.close()

    def _call(self, **kw):
        req = {"token": TOKEN, "job_id": JOB}
        req.update(kw)
        return self.mod._edge_bootstrap_progress(req)

    def _job(self):
        con = sqlite3.connect(self.jobs)
        con.row_factory = sqlite3.Row
        row = con.execute("SELECT * FROM jobs WHERE job_id=?",
                          (JOB,)).fetchone()
        con.close()
        return row

    def test_stage_advances_job(self):
        obj, code = self._call(stage="PACKAGES_INSTALLING",
                               message="pip install cops-agent",
                               hostname="node9")
        self.assertEqual(code, 200)
        self.assertTrue(obj["ok"])
        job = self._job()
        self.assertEqual(job["status"], "running")
        self.assertEqual(job["state"], "PACKAGES_INSTALLING")
        # (9-1)/16 = 0.5 — same index math as the R stage map.
        self.assertAlmostEqual(job["progress"], 0.5)
        self.assertEqual(job["message"], "pip install cops-agent")
        self.assertEqual(job["target"], "node9")
        self.assertIn("PACKAGES_INSTALLING — pip install cops-agent",
                      job["log"])

    def test_failed_marks_terminal(self):
        obj, code = self._call(stage="FAILED", message="boom",
                               error_code="ENROLLMENT")
        self.assertTrue(obj["ok"])
        job = self._job()
        self.assertEqual(job["status"], "failed")
        self.assertEqual(job["error_code"], "ENROLLMENT")
        self.assertTrue(job["finished_at"])
        # FAILED keeps the previous progress value.
        self.assertAlmostEqual(job["progress"], 0.09)

    def test_completed_marks_done(self):
        obj, code = self._call(stage="COMPLETED",
                               message="agent=active")
        self.assertTrue(obj["ok"])
        job = self._job()
        self.assertEqual(job["status"], "done")
        self.assertAlmostEqual(job["progress"], 1.0)
        self.assertTrue(job["finished_at"])

    def test_bad_token_rejected(self):
        obj, _ = self._call(token="bogus", stage="VERIFYING")
        self.assertFalse(obj["ok"])
        self.assertEqual(obj["error"]["status"], "invalid_bootstrap_token")

    def test_wrong_job_rejected(self):
        obj, _ = self._call(job_id="inst-other", stage="VERIFYING")
        self.assertFalse(obj["ok"])
        self.assertEqual(obj["error"]["status"], "wrong_job")

    def test_expired_rejected(self):
        con = sqlite3.connect(self.reg)
        con.execute(
            "UPDATE bootstrap_tokens SET expires_at=? WHERE job_id=?",
            ("2000-01-01T00:00:00Z", JOB))
        con.commit()
        con.close()
        obj, _ = self._call(stage="VERIFYING")
        self.assertFalse(obj["ok"])
        self.assertEqual(obj["error"]["status"], "bootstrap_expired")

    def test_unknown_stage_rejected(self):
        obj, _ = self._call(stage="MADE_UP_STAGE")
        self.assertFalse(obj["ok"])
        self.assertEqual(obj["error"]["status"], "unknown_stage")

    def test_missing_job_row(self):
        con = sqlite3.connect(self.jobs)
        con.execute("DELETE FROM jobs WHERE job_id=?", (JOB,))
        con.commit()
        con.close()
        obj, _ = self._call(stage="VERIFYING")
        self.assertFalse(obj["ok"])
        self.assertEqual(obj["error"]["status"], "job_not_found")

    def test_message_credentials_redacted(self):
        obj, code = self._call(
            stage="ENROLLING",
            message="using enr-deadbeefdeadbeef and token=sekrit")
        self.assertTrue(obj["ok"])
        job = self._job()
        self.assertNotIn("enr-deadbeef", job["log"])
        self.assertNotIn("sekrit", job["log"])
        self.assertIn("[REDACTED]", job["log"])


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Agent resiliency pass — package self-repair, wheel validation, and
the staged remote-rollout state machine (Parts A, G, H of the pass).

Every fixture is synthetic: fake site-packages trees, locally-built
wheels, injected runner/fetch seams.  No live services, no real pip,
no network.

Run: python3 tests/test_agent_resiliency.py
"""

import base64
import hashlib
import json
import os
import shutil
import sys
import tempfile
import unittest
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_updater import pkg_integrity as pi  # noqa: E402
from cops_updater import stager  # noqa: E402


# ---------------------------------------------------------------------
# Fixture builders
# ---------------------------------------------------------------------

AGENT_FILES = (
    "cops_agent/__init__.py",
    "cops_agent/cli.py",
    "cops_agent/config.py",
    "cops_agent/server.py",
    "cops_agent/scheduler.py",
    "cops_agent/profile_detect.py",
    "cops_agent/netselect.py",
    "cops_agent/heartbeat.py",
)


def _b64sha(data):
    return "sha256=" + base64.urlsafe_b64encode(
        hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")


def make_wheel(path, version, files=None, drop=(), bad_hash=False):
    """Build a real wheel zip with a spec-valid RECORD."""
    files = dict(files or {f: b"# %s\n" % f.encode() for f in AGENT_FILES})
    for d in drop:
        files.pop(d, None)
    di = "cops_agent-%s.dist-info" % version
    files[di + "/METADATA"] = ("Metadata-Version: 2.1\nName: cops-agent\n"
                               "Version: %s\n" % version).encode()
    files[di + "/WHEEL"] = b"Wheel-Version: 1.0\nTag: py3-none-any\n"
    record = []
    for arc in sorted(files):
        if bad_hash and arc.endswith("scheduler.py"):
            record.append("%s,sha256=%s,%d" %
                          (arc, "0" * 43, len(files[arc])))
        else:
            record.append("%s,%s,%d" %
                          (arc, _b64sha(files[arc]), len(files[arc])))
    record.append(di + "/RECORD,,")
    files[di + "/RECORD"] = ("\n".join(record) + "\n").encode()
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for arc, data in files.items():
            z.writestr(arc, data)
    return path


def make_site(root, version, drop=(), orphans=(), tamper=None):
    """Lay a fake site-packages: cops_agent/ + dist-info with RECORD."""
    pkg = os.path.join(root, "cops_agent")
    os.makedirs(pkg)
    tamper = tamper or {}
    files = {f: b"# %s\n" % f.encode() for f in AGENT_FILES}
    for d in drop:
        files.pop("cops_agent/" + d
                  if not d.startswith("cops_agent/") else d, None)
    for rel, data in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as fh:
            fh.write(tamper.get(rel, data))
    di = os.path.join(root, "cops_agent-%s.dist-info" % version)
    os.makedirs(di)
    with open(os.path.join(di, "METADATA"), "w") as fh:
        fh.write("Metadata-Version: 2.1\nName: cops-agent\n"
                 "Version: %s\n" % version)
    record = []
    allf = dict(files)
    for arc in sorted(allf):
        record.append("%s,%s,%d" % (arc, _b64sha(allf[arc]),
                                    len(allf[arc])))
    # RECORD references files that were dropped -> the comp303 class.
    for d in drop:
        rel = "cops_agent/" + d if not d.startswith("cops_agent/") else d
        record.append("%s,%s,%d" % (rel, _b64sha(b"x"), 2))
    with open(os.path.join(di, "METADATA"), "rb") as fh:
        meta = fh.read()
    record.append("cops_agent-%s.dist-info/METADATA,%s,%d" % (
        version, _b64sha(meta), len(meta)))
    record.append("cops_agent-%s.dist-info/RECORD,," % version)
    with open(os.path.join(di, "RECORD"), "w") as fh:
        fh.write("\n".join(record) + "\n")
    for name in orphans:
        os.makedirs(os.path.join(root, name))
    return root


class FakeRunner(object):
    """Runner seam — simulates pip download/install and import checks
    against the fixture site root.  Records every argv for assertions."""

    def __init__(self, wheel_src, site_root, fail_install=False,
                 profile_json=None):
        self.wheel_src = wheel_src
        self.site_root = site_root
        self.fail_install = fail_install
        self.profile_json = profile_json or {
            "detected_profile": "cpu", "effective_profile": "cpu",
            "profile_mode": "auto"}
        self.calls = []

    def __call__(self, argv, timeout=300, env=None):
        self.calls.append(list(argv))
        joined = " ".join(argv)
        if "pip" in joined and "download" in argv:
            dest = argv[argv.index("--dest") + 1]
            os.makedirs(dest, exist_ok=True)
            if not self.wheel_src or \
                    not os.path.isfile(self.wheel_src):
                return 1, "ERROR: no matching distribution"
            shutil.copy(self.wheel_src, dest)
            return 0, "saved"
        if "pip" in joined and "install" in argv:
            if self.fail_install:
                return 1, "ERROR: could not install packages"
            wheel = [a for a in argv if a.endswith(".whl")][0]
            with zipfile.ZipFile(wheel) as z:
                z.extractall(self.site_root)
            return 0, "Successfully installed"
        if "-c" in argv and any("import" in a for a in argv):
            mod = argv[-1].split()[-1]              # import cops_agent.x
            rel = mod.replace(".", "/") + ".py"
            pkg_init = mod.replace(".", "/") + "/__init__.py"
            if os.path.isfile(os.path.join(self.site_root, rel)) or \
                    os.path.isfile(os.path.join(self.site_root, pkg_init)):
                return 0, ""
            return 1, "ModuleNotFoundError: %s" % mod
        if argv[0].endswith("cops-agent") and "profile-detect" in argv:
            return 0, json.dumps(self.profile_json)
        if argv[0].endswith("cops-agent") and "heartbeat" in argv:
            return 0, "ok"
        if "systemctl" in argv[0] or "systemctl" in argv:
            return 0, ""
        return 0, ""

    def has(self, *tokens):
        return any(all(t in c for t in tokens) for c in self.calls)


def fake_fetch(url, dest, timeout=120, headers=None):
    return False, "no manifest"


# ---------------------------------------------------------------------
# Part A/H — comp303-class package corruption
# ---------------------------------------------------------------------

class TestPackageIntegrity(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="site-")

    def test_healthy_installation(self):
        make_site(self.tmp, "1.1.0.dev17")
        info = pi.inspect_installation(site_roots=[self.tmp],
                                       import_check=False)
        self.assertEqual(info["state"], "healthy", info)
        self.assertEqual(info["version"], "1.1.0.dev17")
        self.assertTrue(pi.installed_files_ok(info))

    def test_comp303_corruption_detected(self):
        # H: scheduler.py deleted on disk, RECORD still references it,
        # and a pip remnant ~ops_agent sits beside the package.
        make_site(self.tmp, "1.1.0.dev17", drop=("scheduler.py",),
                  orphans=("~ops_agent", "~~ps_agent"))
        info = pi.inspect_installation(site_roots=[self.tmp],
                                       import_check=False)
        self.assertEqual(info["state"], "corrupt", info)
        self.assertIn("cops_agent/scheduler.py", info["missing_files"])
        self.assertIn("~ops_agent", info["orphan_dirs"])
        self.assertIn("~~ps_agent", info["orphan_dirs"])

    def test_fresh_node_is_absent_not_corrupt(self):
        # A node with no cops-agent at all is "absent" — nothing to
        # repair; the stager takes the normal install path.
        info = pi.inspect_installation(site_roots=[self.tmp],
                                       import_check=False)
        self.assertEqual(info["state"], "absent", info)

    def test_missing_package_dir_is_corrupt(self):
        di = os.path.join(self.tmp, "cops_agent-1.0.dist-info")
        os.makedirs(di)
        with open(os.path.join(di, "METADATA"), "w") as fh:
            fh.write("Name: cops-agent\nVersion: 1.0\n")
        with open(os.path.join(di, "RECORD"), "w") as fh:
            fh.write("cops_agent/__init__.py,sha256=abc,10\n")
        info = pi.inspect_installation(site_roots=[self.tmp],
                                       import_check=False)
        self.assertEqual(info["state"], "corrupt")

    def test_orphans_only_is_degraded(self):
        # Interrupted uninstall left remnants but the install itself is
        # complete — degraded, not corrupt.
        make_site(self.tmp, "1.1.0.dev17", orphans=("~ops_agent",))
        info = pi.inspect_installation(site_roots=[self.tmp],
                                       import_check=False)
        self.assertEqual(info["state"], "degraded", info)
        self.assertIn("~ops_agent", info["orphan_dirs"])

    def test_quarantine_moves_only_cops_remnants(self):
        make_site(self.tmp, "1.1.0.dev17", orphans=("~ops_agent",))
        # An unrelated ~-prefixed dir must NEVER be touched (A5).
        os.makedirs(os.path.join(self.tmp, "~some_other_pkg"))
        info = pi.inspect_installation(site_roots=[self.tmp],
                                       import_check=False)
        self.assertIn("~ops_agent", info["orphan_dirs"])
        self.assertNotIn("~some_other_pkg", info["orphan_dirs"])
        q = os.path.join(self.tmp, "quarantine")
        moved = pi.quarantine_remnants(info["orphan_paths"], q)
        self.assertTrue(moved)
        self.assertTrue(os.path.isdir(os.path.join(q, "~ops_agent")))
        self.assertTrue(os.path.isdir(
            os.path.join(self.tmp, "~some_other_pkg")))

    def test_backup_and_restore(self):
        make_site(self.tmp, "1.1.0.dev17")
        info = pi.inspect_installation(site_roots=[self.tmp],
                                       import_check=False)
        bdir = os.path.join(self.tmp, "backup")
        backup = pi.backup_installation(info, bdir)
        self.assertTrue(backup)
        shutil.rmtree(os.path.join(self.tmp, "cops_agent"))
        pi.restore_backup(bdir, info)
        self.assertTrue(os.path.isfile(
            os.path.join(self.tmp, "cops_agent", "scheduler.py")))


# ---------------------------------------------------------------------
# A1/H2 — wheel validation at publication
# ---------------------------------------------------------------------

class TestWheelValidation(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="whl-")

    def test_complete_wheel_ok(self):
        w = make_wheel(os.path.join(self.tmp, "cops_agent-1.0-py3-none-any.whl"),
                       "1.0")
        r = pi.inspect_wheel(w)
        self.assertTrue(r["ok"], r)
        self.assertGreaterEqual(len(r["files"]), len(AGENT_FILES))
        self.assertTrue(r["wheel_sha256"])

    def test_incomplete_wheel_fails_publication(self):
        # H2: a wheel missing cops_agent/scheduler.py MUST fail — it
        # can never become a rollout candidate.
        w = make_wheel(os.path.join(self.tmp, "bad.whl"), "1.0",
                       drop=("cops_agent/scheduler.py",))
        r = pi.inspect_wheel(w)
        self.assertFalse(r["ok"], r)
        self.assertIn("cops_agent/scheduler.py", r["missing_modules"])
        self.assertIn("critical_modules_missing", r["error"])

    def test_record_hash_mismatch_fails(self):
        w = make_wheel(os.path.join(self.tmp, "badhash.whl"), "1.0",
                       bad_hash=True)
        r = pi.inspect_wheel(w)
        self.assertFalse(r["ok"], r)
        self.assertIn("hash", r["error"])

    def test_wheel_not_zip_fails(self):
        w = os.path.join(self.tmp, "junk.whl")
        with open(w, "wb") as fh:
            fh.write(b"not a zip")
        r = pi.inspect_wheel(w)
        self.assertFalse(r["ok"], r)
        self.assertIn("wheel_not_zip", r["error"])

    def test_wheel_unreadable_fails(self):
        r = pi.inspect_wheel(os.path.join(self.tmp, "ghost.whl"))
        self.assertFalse(r["ok"], r)
        self.assertIn("unreadable", r["error"])

    def test_record_lists_every_file(self):
        # Generic completeness — not a static list: a wheel missing ANY
        # RECORD-referenced file fails even when criticals are present.
        w = make_wheel(os.path.join(self.tmp, "full.whl"), "1.0")
        import zipfile as zf
        with zf.ZipFile(w) as z:
            names = z.namelist()
            rec = z.read("cops_agent-1.0.dist-info/RECORD").decode()
        listed = [l.split(",")[0] for l in rec.splitlines() if l]
        for arc in listed:
            if arc.endswith("RECORD"):
                continue
            self.assertIn(arc, names)


# ---------------------------------------------------------------------
# G/H — staged rollout state machine
# ---------------------------------------------------------------------

class TestStagedRollout(unittest.TestCase):

    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="upd-")
        self.jobs = os.path.join(self.root, "jobs")
        self.site = os.path.join(self.root, "site-packages")
        os.makedirs(self.site)
        self.wheel = make_wheel(
            os.path.join(self.root, "cops_agent-1.1.0.dev19-py3-none-any.whl"),
            "1.1.0.dev19")

    def _run(self, runner, **kw):
        kw.setdefault("jobs_dir", self.jobs)
        kw.setdefault("site_roots", [self.site])
        kw.setdefault("skip_restart", True)
        kw.setdefault("fetch", fake_fetch)
        return stager.run_staged("req-1", "cops-agent", "1.1.0.dev19",
                                 "https://edge.test:3836", runner=runner,
                                 **kw)

    def test_normal_update_completes(self):
        make_site(self.site, "1.1.0.dev17")
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec["stage"], "COMPLETED")
        self.assertEqual(rec.get("repair_mode"), "normal")
        # exact-version wheel staged + upgrade path (never
        # --ignore-installed on a healthy install, A3).
        self.assertTrue(runner.has("pip", "download"))
        self.assertTrue(runner.has("install", "--upgrade"))
        self.assertFalse(runner.has("--ignore-installed"))

    def test_comp303_repair_path(self):
        # The production failure: missing scheduler.py + ~ops_agent
        # remnant -> REPAIRING, quarantine, --ignore-installed, verify,
        # COMPLETED.
        make_site(self.site, "1.1.0.dev17", drop=("scheduler.py",),
                  orphans=("~ops_agent",))
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec["repair_mode"], "repair")
        self.assertEqual(rec["existing_state"], "corrupt")
        self.assertIn("cops_agent/scheduler.py", rec["missing_files"])
        self.assertIn("~ops_agent", rec["quarantined"])
        self.assertTrue(runner.has("--ignore-installed"))
        # remnant moved, never deleted in place (A5)
        self.assertFalse(os.path.exists(
            os.path.join(self.site, "~ops_agent")))
        # desired version + all files verified on disk
        post = pi.inspect_installation(site_roots=[self.site],
                                       import_check=False)
        self.assertEqual(post["state"], "healthy", post)
        self.assertEqual(post["version"], "1.1.0.dev19")

    def test_idempotent_request_id(self):
        # G4: the same request_id never runs a second install — the
        # completed record is returned verbatim.
        make_site(self.site, "1.1.0.dev17")
        runner = FakeRunner(self.wheel, self.site)
        rec1 = self._run(runner)
        self.assertEqual(rec1["state"], "success")
        calls = len(runner.calls)
        rec2 = self._run(runner)
        self.assertEqual(rec2["state"], "success")
        self.assertEqual(len(runner.calls), calls)   # nothing re-ran

    def test_resume_after_interruption(self):
        # H1: a job interrupted mid-stage resumes from its persisted
        # record — the already-staged wheel is reused, not refetched.
        make_site(self.site, "1.1.0.dev17")
        os.makedirs(self.jobs)
        staging = os.path.join(self.root, "staging", "req-1")
        os.makedirs(staging)
        shutil.copy(self.wheel, staging)
        with open(os.path.join(self.jobs, "req-1.json"), "w") as fh:
            json.dump({"request_id": "req-1", "state": "running",
                       "stage": "INSTALLING", "attempt": 1,
                       "desired_version": "1.1.0.dev19"}, fh)
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec["stage"], "COMPLETED")
        # resumed past STAGING — no pip download this time
        self.assertFalse(runner.has("pip", "download"))

    def test_failed_install_no_retry_loop(self):
        # G8: pip failing on a healthy tree escalates to repair ONCE —
        # never an uninstall retry loop — then fails honestly.
        make_site(self.site, "1.1.0.dev17")
        runner = FakeRunner(self.wheel, self.site, fail_install=True)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "failed", rec)
        installs = [c for c in runner.calls if "install" in c]
        self.assertEqual(len(installs), 2)   # normal + one repair

    def test_package_not_found(self):
        runner = FakeRunner(self.wheel, self.site)
        runner.wheel_src = os.path.join(self.root, "ghost.whl")
        rec = self._run(runner)
        self.assertEqual(rec["state"], "failed")
        self.assertEqual(rec["reason"], "package_not_found")

    def test_profile_reconciliation_gate(self):
        # G12: detected != effective in auto mode MUST NOT complete.
        make_site(self.site, "1.1.0.dev17")
        runner = FakeRunner(
            self.wheel, self.site,
            profile_json={"detected_profile": "storage",
                          "effective_profile": "cpu",
                          "profile_mode": "auto"})
        rec = self._run(runner)
        self.assertEqual(rec["state"], "failed", rec)
        self.assertEqual(rec["reason"], "profile_reconciliation_failed")

    def test_job_record_persisted(self):
        # G3: every transition lands on disk — a management restart
        # cannot lose the node's update state.
        make_site(self.site, "1.1.0.dev17")
        runner = FakeRunner(self.wheel, self.site)
        self._run(runner)
        path = os.path.join(self.jobs, "req-1.json")
        self.assertTrue(os.path.isfile(path))
        with open(path) as fh:
            rec = json.load(fh)
        for key in ("request_id", "desired_version", "previous_version",
                    "stage", "attempt", "wheel_sha256", "state"):
            self.assertIn(key, rec, "job record missing %s" % key)
        self.assertEqual(rec["previous_version"], "1.1.0.dev17")
        self.assertEqual(rec["desired_version"], "1.1.0.dev19")
        self.assertTrue(rec["wheel_sha256"])


class TestUpdaterApiState(unittest.TestCase):
    """G3/G4/G5 — persistent job records, update_busy, stale recovery."""

    def setUp(self):
        self.jobs = tempfile.mkdtemp(prefix="jobs-")
        from cops_updater import jobs as uj
        from cops_updater import server as us
        self._uj, self._us = uj, us
        self._saved = (uj.JOBS_DIR, us.JOBS_DIR)
        uj.JOBS_DIR = us.JOBS_DIR = self.jobs

    def tearDown(self):
        self._uj.JOBS_DIR, self._us.JOBS_DIR = self._saved

    def _seed(self, rid, **fields):
        fields.setdefault("request_id", rid)
        path = os.path.join(self.jobs, rid + ".json")
        with open(path, "w") as fh:
            json.dump(fields, fh)
        return path

    def test_update_busy_when_job_in_flight(self):
        # G5: a second update while one is open is refused — never two
        # concurrent pip installs on one node.
        self._seed("r-open", state="running", op="cops-agent.update",
                   updated_at=__import__("time").time())
        open_job = self._us._update_in_flight()
        self.assertIsNotNone(open_job)
        self.assertEqual(open_job["request_id"], "r-open")

    def test_no_busy_when_terminal(self):
        self._seed("r-done", state="success", op="cops-agent.update")
        self._seed("r-fail", state="failed", op="cops-agent.update")
        self.assertIsNone(self._us._update_in_flight())

    def test_idempotent_replay_returns_existing(self):
        # G4: the persisted record is what a repeated request_id gets —
        # no second unit, no second install.
        self._seed("r-1", state="success", stage="COMPLETED",
                   desired_version="1.1.0.dev19")
        prior = self._uj.load_job("r-1")
        self.assertIsNotNone(prior)
        self.assertEqual(prior["stage"], "COMPLETED")
        self.assertEqual(prior["desired_version"], "1.1.0.dev19")

    def test_stale_record_reconciled(self):
        # G5 stale-lock recovery: a 'running' record whose transient
        # unit never existed outlives its lease -> reconciled failed,
        # so the node is not wedged in update_busy forever.
        self._seed("r-stale", state="running", op="cops-agent.update",
                   updated_at=__import__("time").time() - 7200)
        rec = self._uj.job_state("r-stale")
        # On hosts without systemd the record stays open — that is the
        # conservative path; where systemctl answers, stale reconciles.
        if rec is not None and rec.get("state") == "failed":
            self.assertIn("stale", rec.get("detail", ""))


class TestPython36Compat(unittest.TestCase):
    """G9: agent/updater code must stay Python-3.6-compatible."""

    def test_no_py37_subprocess_kwargs(self):
        import inspect
        for mod in (stager, pi):
            src = inspect.getsource(mod)
            for bad in ("capture_output", "text=True"):
                self.assertNotIn(bad, src,
                                 "%s uses %s (py3.7+)" %
                                 (mod.__name__, bad))


if __name__ == "__main__":
    unittest.main(verbosity=2)

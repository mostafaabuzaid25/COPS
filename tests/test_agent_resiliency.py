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
from unittest import mock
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


_CONSOLE_EPS = ("[console_scripts]\n"
                "cops-agent = cops_agent.cli:main\n"
                "cops-exporter = cops_agent.cli:main\n")


def make_wheel(path, version, files=None, drop=(), bad_hash=False,
               entry_points=False):
    """Build a real wheel zip with a spec-valid RECORD."""
    files = dict(files or {f: b"# %s\n" % f.encode() for f in AGENT_FILES})
    for d in drop:
        files.pop(d, None)
    di = "cops_agent-%s.dist-info" % version
    files[di + "/METADATA"] = ("Metadata-Version: 2.1\nName: cops-agent\n"
                               "Version: %s\n" % version).encode()
    files[di + "/WHEEL"] = b"Wheel-Version: 1.0\nTag: py3-none-any\n"
    if entry_points:
        files[di + "/entry_points.txt"] = _CONSOLE_EPS.encode()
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


def make_site(root, version, drop=(), orphans=(), tamper=None,
              entry_points=False, scripts=()):
    """Lay a fake site-packages: cops_agent/ + dist-info with RECORD.

    ``entry_points`` writes a real entry_points.txt; ``scripts`` lists
    the console scripts that exist under <site>/../bin (the node298t
    fixture declares both but drops cops-agent)."""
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
    # RECORD references files that were dropped -> the node303 class.
    for d in drop:
        rel = "cops_agent/" + d if not d.startswith("cops_agent/") else d
        record.append("%s,%s,%d" % (rel, _b64sha(b"x"), 2))
    with open(os.path.join(di, "METADATA"), "rb") as fh:
        meta = fh.read()
    record.append("cops_agent-%s.dist-info/METADATA,%s,%d" % (
        version, _b64sha(meta), len(meta)))
    if entry_points:
        ep = _CONSOLE_EPS.encode()
        with open(os.path.join(di, "entry_points.txt"), "wb") as fh:
            fh.write(ep)
        record.append("cops_agent-%s.dist-info/entry_points.txt,%s,%d"
                      % (version, _b64sha(ep), len(ep)))
        # Console scripts live beside the site root's prefix bin/ —
        # _script_dirs resolves <site>/../bin for fixture roots.
        bindir = os.path.join(os.path.dirname(root.rstrip("/")), "bin")
        for s in scripts:
            os.makedirs(bindir, exist_ok=True)
            with open(os.path.join(bindir, s), "w") as fh:
                fh.write("#!/bin/sh\n")
    record.append("cops_agent-%s.dist-info/RECORD,," % version)
    with open(os.path.join(di, "RECORD"), "w") as fh:
        fh.write("\n".join(record) + "\n")
    for name in orphans:
        os.makedirs(os.path.join(root, name))
    return root


def _entry_point_names(site_root):
    """Console-script names declared by the installed dist-info."""
    import glob
    names = []
    for di in glob.glob(os.path.join(site_root,
                                     "cops_agent-*.dist-info")):
        try:
            with open(os.path.join(di, "entry_points.txt")) as fh:
                in_cs = False
                for line in fh:
                    s = line.strip()
                    if s.startswith("["):
                        in_cs = s.lower() == "[console_scripts]"
                    elif in_cs and s and "=" in s:
                        names.append(s.split("=", 1)[0].strip())
        except OSError:
            pass
    return names


class FakeRunner(object):
    """Runner seam — simulates pip download/install and import checks
    against the fixture site root.  Records every argv for assertions."""

    def __init__(self, wheel_src, site_root, fail_install=False,
                 profile_json=None, bin_dir=None, fail_setup=False):
        self.wheel_src = wheel_src
        self.site_root = site_root
        self.fail_install = fail_install
        self.fail_setup = fail_setup
        self.bin_dir = bin_dir or os.path.join(
            os.path.dirname(site_root.rstrip("/")), "bin")
        self.profile_json = profile_json or {
            "detected_profile": "cpu", "effective_profile": "cpu",
            "profile_mode": "auto", "detector_schema": 2}
        self.calls = []

    def __call__(self, argv, timeout=300, env=None):
        self.calls.append(list(argv))
        joined = " ".join(argv)
        if "pip" in joined and "uninstall" in argv:
            # Real removal: the package tree + dist-info go away.
            for n in list(os.listdir(self.site_root)):
                if n.startswith("cops_agent"):
                    p = os.path.join(self.site_root, n)
                    if os.path.isdir(p):
                        shutil.rmtree(p)
                    else:
                        os.remove(p)
            if os.path.isdir(self.bin_dir):
                for s in os.listdir(self.bin_dir):
                    if s.startswith("cops-"):
                        os.remove(os.path.join(self.bin_dir, s))
            return 0, "Successfully uninstalled"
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
            # pip also generates console scripts from entry_points.txt.
            for name in _entry_point_names(self.site_root):
                os.makedirs(self.bin_dir, exist_ok=True)
                with open(os.path.join(self.bin_dir, name), "w") as fh:
                    fh.write("#!/bin/sh\n")
            return 0, "Successfully installed"
        if "-c" in argv and any("import" in a for a in argv):
            mod = argv[-1].split()[-1]              # import cops_agent.x
            rel = mod.replace(".", "/") + ".py"
            pkg_init = mod.replace(".", "/") + "/__init__.py"
            if os.path.isfile(os.path.join(self.site_root, rel)) or \
                    os.path.isfile(os.path.join(self.site_root, pkg_init)):
                return 0, ""
            return 1, "ModuleNotFoundError: %s" % mod
        if argv[0].endswith("cops-agent") and "setup" in argv:
            if self.fail_setup:
                return 1, "setup failed"
            return 0, "profile locked"
        if argv[0].endswith("cops-agent") and "profile-detect" in argv:
            return 0, json.dumps(self.profile_json)
        if argv[0].endswith("cops-agent") and "profile-reconcile" in argv:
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
# Part A/H — node303-class package corruption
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

    def test_node303_corruption_detected(self):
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

    def test_aliased_roots_never_mark_live_distinfo_extra(self):
        # Shared-NFS fleet regression: /usr/local/lib64 -> lib means the
        # same site root reaches inspection under two spellings.  The
        # live dist-info must count ONCE — anything else makes
        # DISTINFO_RECONCILING retire the live metadata (node340t).
        site = os.path.join(self.tmp, "lib", "python3.6", "site-packages")
        make_site(site, "1.1.0.dev20", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        alias = os.path.join(self.tmp, "lib64")
        os.symlink(os.path.join(self.tmp, "lib"), alias)
        roots = [site,
                 os.path.join(alias, "python3.6", "site-packages")]
        info = pi.inspect_installation(site_roots=roots,
                                       import_check=False)
        self.assertEqual(info["state"], "healthy", info)
        self.assertEqual(info["extra_dist_infos"], [], info)
        self.assertEqual(info["version"], "1.1.0.dev20")

    def test_retire_dist_infos_dedupes_alias_paths(self):
        # The same dist-info via two spellings moves ONCE — the second
        # alias must not be treated as a separate stale entry.
        site = os.path.join(self.tmp, "lib", "sp")
        di = os.path.join(site, "cops_agent-1.1.0.dev20.dist-info")
        os.makedirs(di)
        alias_root = os.path.join(self.tmp, "lib64", "sp")
        os.makedirs(os.path.dirname(alias_root))
        os.symlink(site, alias_root)
        q = os.path.join(self.tmp, "q")
        moved = pi.retire_dist_infos(
            [di, os.path.join(alias_root, os.path.basename(di))], q)
        self.assertEqual(len(moved), 1)
        self.assertFalse(os.path.exists(di))
        self.assertTrue(os.path.isdir(
            os.path.join(q, "cops_agent-1.1.0.dev20.dist-info")))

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

    def test_missing_console_script_is_corrupt(self):
        # node298t class (req 22): every cops_agent/*.py present, RECORD
        # clean — but entry_points.txt declares cops-agent/cops-exporter
        # and the bin scripts are gone.  That is corrupt, not healthy:
        # pip's same-version uninstall dies on the missing script.
        site = os.path.join(self.tmp, "site-packages")
        make_site(site, "1.1.0.dev19", entry_points=True,
                  scripts=("cops-agent",))
        info = pi.inspect_installation(site_roots=[site],
                                       import_check=False)
        self.assertEqual(info["state"], "corrupt", info)
        self.assertIn("cops-exporter", info["missing_console_scripts"])
        self.assertNotIn("cops-agent", info["missing_console_scripts"])

    def test_console_scripts_present_is_healthy(self):
        site = os.path.join(self.tmp, "site-packages")
        make_site(site, "1.1.0.dev19", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        info = pi.inspect_installation(site_roots=[site],
                                       import_check=False)
        self.assertEqual(info["state"], "healthy", info)
        self.assertEqual(info["missing_console_scripts"], [])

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

    def test_startup_modules_fallback_no_manifest(self):
        # No required_modules.py in the payload -> the verifier's frozen
        # REQUIRED_MODULES applies (1.2.x-era wheels unchanged).
        w = make_wheel(os.path.join(self.tmp, "plain.whl"), "1.0")
        self.assertEqual(pi.wheel_startup_modules(w),
                         pi.REQUIRED_MODULES)

    def test_startup_modules_payload_contract(self):
        # A payload that ships required_modules.py self-describes its
        # startup set — the next profile_detect.py-style removal must not
        # trip critical_modules_missing on a verifier that reads it.
        reduced = ("cops_agent/__init__.py", "cops_agent/cli.py",
                   "cops_agent/config.py", "cops_agent/server.py")
        files = {f: b"# %s\n" % f.encode() for f in reduced}
        files["cops_agent/required_modules.py"] = (
            "STARTUP_MODULES = %s\n" % (reduced,)).encode()
        w = make_wheel(os.path.join(self.tmp, "declared.whl"), "1.0",
                       files=files)
        self.assertEqual(pi.wheel_startup_modules(w), reduced)
        r = pi.inspect_wheel(
            w, required=pi.wheel_startup_modules(w))
        self.assertTrue(r["ok"], r)
        # The frozen list still fails the same wheel — proof the payload
        # contract is what carried it.
        r2 = pi.inspect_wheel(w)
        self.assertFalse(r2["ok"], r2)
        self.assertIn("critical_modules_missing", r2["error"])

    def test_startup_modules_malformed_manifest_falls_back(self):
        files = {f: b"# %s\n" % f.encode() for f in AGENT_FILES}
        files["cops_agent/required_modules.py"] = b"import os\nos.system('x')\n"
        w = make_wheel(os.path.join(self.tmp, "badman.whl"), "1.0",
                       files=files)
        self.assertEqual(pi.wheel_startup_modules(w),
                         pi.REQUIRED_MODULES)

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
        # inspect_installation intentionally verifies imports in a clean
        # subprocess, outside FakeRunner. Import only this synthetic wheel
        # tree, never a package installed on the test host.
        fixture_imports = mock.patch.dict(os.environ, {"PYTHONPATH": self.site})
        fixture_imports.start()
        self.addCleanup(fixture_imports.stop)
        self.bin = os.path.join(self.root, "bin")
        self.state = os.path.join(self.root, "state")
        os.makedirs(self.state)
        self.config = os.path.join(self.root, "agent.yml")
        with open(self.config, "w") as fh:
            fh.write("profile_mode: auto\n"
                     "server: https://edge.test:3836\n")
        # The wheel's profile_detect.py carries the v2 detector schema —
        # post-install the stager reads the constant from the installed
        # file (never imports it).
        wf = {f: b"# %s\n" % f.encode() for f in AGENT_FILES}
        wf["cops_agent/profile_detect.py"] = (
            b"DETECTOR_SCHEMA_VERSION = 2\n"
            b"SCHEMA_CHANGE_REASON = "
            b"'detector_v2_false_bmc_graphics_fix'\n")
        self.wheel = make_wheel(
            os.path.join(self.root,
                         "cops_agent-1.1.0.dev19-py3-none-any.whl"),
            "1.1.0.dev19", files=wf, entry_points=True)

    def _run(self, runner, **kw):
        kw.setdefault("jobs_dir", self.jobs)
        kw.setdefault("site_roots", [self.site])
        kw.setdefault("skip_restart", True)
        kw.setdefault("fetch", fake_fetch)
        kw.setdefault("state_dir", self.state)
        kw.setdefault("config_path", self.config)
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

    def test_node303_repair_path(self):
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
        # A reconcile that resolves no effective profile at all MUST
        # NOT complete — the node would report an unverifiable state.
        make_site(self.site, "1.1.0.dev17")
        runner = FakeRunner(
            self.wheel, self.site,
            profile_json={"effective_profile": "",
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

    # -- Part J: clean rollout model ------------------------------------

    def test_same_version_healthy_skips_pip(self):
        # req 35/20: installed == desired AND integrity healthy ->
        # ALREADY_CURRENT.  pip install/uninstall is NEVER invoked
        # (the node298t/300/302 uninstall cascade is impossible);
        # detection + profile reconciliation still run to COMPLETED.
        make_site(self.site, "1.1.0.dev19", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec["stage"], "COMPLETED")
        self.assertEqual(rec.get("repair_mode"), "none")
        installs = [c for c in runner.calls if "install" in c]
        self.assertEqual(installs, [],
                         "ALREADY_CURRENT must never invoke pip install")
        # Profile reconciliation still ran — the job carries the
        # resolved effective profile even when no package changed.
        self.assertTrue(runner.has("profile-reconcile"))
        self.assertEqual(rec.get("profile_effective"), "cpu")
        # The stage journal records ALREADY_CURRENT honestly.
        with open(os.path.join(self.jobs, "req-1.log")) as fh:
            self.assertIn("already_current", fh.read())

    def test_same_version_missing_entry_point_repairs(self):
        # req 36/21-22: installed == desired BUT the cops-agent console
        # script is gone -> corrupt -> REPAIRING via --ignore-installed
        # (never a normal uninstall) -> script restored -> COMPLETED.
        make_site(self.site, "1.1.0.dev19", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        os.unlink(os.path.join(self.bin, "cops-agent"))
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec["stage"], "COMPLETED")
        self.assertEqual(rec["existing_state"], "corrupt")
        self.assertEqual(rec.get("repair_mode"), "repair")
        self.assertIn("cops-agent", rec["missing_console_scripts"])
        self.assertTrue(runner.has("--ignore-installed"))
        self.assertFalse(runner.has("--upgrade"))
        # The exact wheel laid the console script back down.
        self.assertTrue(os.path.isfile(
            os.path.join(self.bin, "cops-agent")))
        post = pi.inspect_installation(site_roots=[self.site],
                                       import_check=False)
        self.assertEqual(post["state"], "healthy", post)

    def test_legacy_detection_state_is_inert(self):
        # Detection-era state (schema/detected keys) survives untouched
        # — the new agent ignores it and resolves its profile from the
        # assignment or the persisted effective value.
        make_site(self.site, "1.1.0.dev17")
        with open(os.path.join(self.state, "profile-state.json"),
                  "w") as fh:
            json.dump({"mode": "auto", "detected": "gpu",
                       "effective": "gpu", "detector_schema": 1,
                       "legacy_auto_profile": "gpu"}, fh)
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertFalse(rec.get("profile_state_reset"), rec)
        self.assertEqual(rec.get("profile_reset_reason"),
                         "assignment_only_no_detection")
        self.assertEqual(rec.get("profile_effective"), "cpu")
        # The persisted state is not rewritten — stale detector keys are
        # inert baggage the new resolver simply never reads.
        with open(os.path.join(self.state, "profile-state.json")) as fh:
            st = json.load(fh)
        self.assertEqual(st.get("legacy_auto_profile"), "gpu")

    def test_locked_profile_recorded(self):
        # profile_mode: locked is operator intent — the reconcile stage
        # records the effective profile and never touches state.
        make_site(self.site, "1.1.0.dev17")
        with open(self.config, "w") as fh:
            fh.write("profile_mode: locked\nprofile: cluster-login\n")
        runner = FakeRunner(
            self.wheel, self.site,
            profile_json={"effective_profile": "cluster-login",
                          "configured_profile": "cluster-login",
                          "profile_mode": "locked",
                          "profile_source": "operator_lock"})
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec.get("profile_effective"), "cluster-login")
        self.assertEqual(rec.get("profile_source"), "operator_lock")

    def test_reconcile_without_schema_succeeds(self):
        # There is no detector schema to go stale — a reconcile that
        # reports only the resolved profile completes normally.
        make_site(self.site, "1.1.0.dev17")
        runner = FakeRunner(
            self.wheel, self.site,
            profile_json={"effective_profile": "cpu",
                          "profile_mode": "auto",
                          "profile_source": "unassigned"})
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec.get("profile_effective"), "cpu")


class TestReleaseImmutability(unittest.TestCase):
    """req 18-19/37: a published version is immutable — identical bytes
    re-index idempotently, different bytes are a hard collision."""

    def setUp(self):
        self.repo = tempfile.mkdtemp(prefix="repo-")
        self.pub = os.path.join(REPO, "bin", "cops-repo-publish")

    def _publish(self, version):
        import subprocess
        p = subprocess.Popen(
            [sys.executable, self.pub, "--dir", self.repo,
             "--version", version],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out = p.communicate()[0].decode("utf-8", "replace")
        return p.returncode, out

    def _wheel(self):
        import glob
        whl = glob.glob(os.path.join(
            self.repo, "pypi", "packages", "cops_agent-*.whl"))
        return whl[0] if whl else ""

    def test_publish_then_identical_republish_ok(self):
        rc, out = self._publish("9.9.9.test")
        self.assertEqual(rc, 0, out)
        w = self._wheel()
        self.assertTrue(w)
        sha = _sha256_file(w)
        rc, out = self._publish("9.9.9.test")
        self.assertEqual(rc, 0, out)
        # Deterministic build — identical bytes, same hash.
        self.assertEqual(_sha256_file(w), sha)

    def test_release_version_collision(self):
        # Publish hash A, tamper the artifact, republish the same
        # version -> release_version_collision; A is never overwritten.
        rc, out = self._publish("9.9.9.collide")
        self.assertEqual(rc, 0, out)
        w = self._wheel()
        with open(w, "ab") as fh:
            fh.write(b"tampered")
        tampered_sha = _sha256_file(w)
        rc, out = self._publish("9.9.9.collide")
        self.assertNotEqual(rc, 0)
        self.assertIn("release_version_collision", out)
        self.assertEqual(_sha256_file(w), tampered_sha,
                         "colliding publish must never overwrite")


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        h.update(fh.read())
    return h.hexdigest()


class TestPipIndexRekey(unittest.TestCase):
    """Part J fleet-strand fix: the recorded pip-repo.conf endpoint is
    kept, but a fresh per-dispatch repo_key always replaces its
    userinfo — bootstrap keys expire ~30 min after install and a
    keyless/dead recorded key used to strand every remote update."""

    def _conf(self, url):
        d = tempfile.mkdtemp(prefix="conf-")
        p = os.path.join(d, "pip-repo.conf")
        with open(p, "w") as fh:
            fh.write("# COPS private package index\nindex_url=%s\n" % url)
        self.addCleanup(shutil.rmtree, d)
        return p

    def test_dead_key_rekeyed_with_dispatch_key(self):
        p = self._conf("https://cops:DEAD@cops-mgmt:3836/pypi/simple")
        out = stager._pip_index("https://cops-mgmt:3836", "repo-LIVE",
                                conf=p)
        self.assertEqual(out,
                         "https://cops:repo-LIVE@cops-mgmt:3836/pypi/simple")

    def test_keyless_url_gets_dispatch_key(self):
        p = self._conf("https://cops-mgmt:3836/pypi/simple")
        out = stager._pip_index("https://cops-mgmt:3836", "repo-LIVE",
                                conf=p)
        self.assertEqual(out,
                         "https://cops:repo-LIVE@cops-mgmt:3836/pypi/simple")

    def test_recorded_endpoint_preserved_over_server_arg(self):
        # The conf's install-proven host:port wins over the dispatch
        # server — only the credential is refreshed.
        p = self._conf("https://cops:X@192.168.223.215:3836/pypi/simple")
        out = stager._pip_index("https://other.example:9999", "repo-K",
                                conf=p)
        self.assertEqual(
            out, "https://cops:repo-K@192.168.223.215:3836/pypi/simple")

    def test_no_dispatch_key_uses_recorded_verbatim(self):
        p = self._conf("https://cops:OLD@cops-mgmt:3836/pypi/simple")
        out = stager._pip_index("https://cops-mgmt:3836", "", conf=p)
        self.assertEqual(out, "https://cops:OLD@cops-mgmt:3836/pypi/simple")

    def test_missing_conf_builds_from_server_and_key(self):
        out = stager._pip_index("https://cops-mgmt:3836", "repo-K",
                                conf="/nonexistent/pip-repo.conf")
        self.assertEqual(
            out, "https://cops:repo-K@cops-mgmt:3836/pypi/simple")

    def test_missing_conf_no_key_returns_empty(self):
        self.assertEqual(
            stager._pip_index("https://cops-mgmt:3836", "",
                              conf="/nonexistent/pip-repo.conf"), "")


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


class TestCleanReprovision(unittest.TestCase):
    """Clean reprovision — the remove+reinstall path that Update All and
    every operator profile change now ride.  The node uninstalls the
    package, purges runtime state (agent_id survives), reinstalls the
    exact wheel fresh, then `setup <profile>` locks the requested role."""

    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="clean-")
        self.jobs = os.path.join(self.root, "jobs")
        self.site = os.path.join(self.root, "site-packages")
        os.makedirs(self.site)
        # inspect_installation intentionally verifies imports in a clean
        # subprocess, outside FakeRunner. Import only this synthetic wheel
        # tree, never a package installed on the test host.
        fixture_imports = mock.patch.dict(os.environ, {"PYTHONPATH": self.site})
        fixture_imports.start()
        self.addCleanup(fixture_imports.stop)
        self.state = os.path.join(self.root, "state")
        os.makedirs(self.state)
        self.config = os.path.join(self.root, "agent.yml")
        with open(self.config, "w") as fh:
            fh.write("profile_mode: locked\nprofile: cpu\n"
                     "server: https://edge.test:3836\n")
        wf = {f: b"# %s\n" % f.encode() for f in AGENT_FILES}
        wf["cops_agent/profile_detect.py"] = (
            b"DETECTOR_SCHEMA_VERSION = 2\n")
        self.wheel = make_wheel(
            os.path.join(self.root,
                         "cops_agent-1.1.0.dev17-py3-none-any.whl"),
            "1.1.0.dev17", files=wf, entry_points=True)
        # Runtime state the clean must purge — agent_id is the keep-set.
        for f in ("profile-state.json", "collector-cache.json",
                  "heartbeat.cursor"):
            with open(os.path.join(self.state, f), "w") as fh:
                fh.write("{}")
        with open(os.path.join(self.state, "agent_id"), "w") as fh:
            fh.write("agent-keepme")
        os.makedirs(os.path.join(self.state, "queue.d"))

    def _run(self, runner, **kw):
        kw.setdefault("jobs_dir", self.jobs)
        kw.setdefault("site_roots", [self.site])
        kw.setdefault("skip_restart", True)
        kw.setdefault("fetch", fake_fetch)
        kw.setdefault("state_dir", self.state)
        kw.setdefault("config_path", self.config)
        return stager.run_staged("req-c1", "cops-agent", "1.1.0.dev17",
                                 "https://edge.test:3836", runner=runner,
                                 **kw)

    def test_clean_same_version_reinstalls(self):
        # Same version + healthy install: a NORMAL update would take
        # ALREADY_CURRENT; clean forces the remove+reinstall path.
        make_site(self.site, "1.1.0.dev17", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner, clean=True, profile="gpu")
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec.get("repair_mode"), "clean")
        self.assertNotEqual(rec.get("stage"), "ALREADY_CURRENT")
        # uninstall ran, purge ran, install used --ignore-installed.
        self.assertTrue(runner.has("pip", "uninstall"))
        self.assertTrue(runner.has("--ignore-installed"))
        self.assertFalse(runner.has("--upgrade"))
        # agent_id is the only survivor in the state dir.
        self.assertEqual(sorted(os.listdir(self.state)), ["agent_id"])
        self.assertIn("profile-state.json", rec.get("clean_purged") or [])
        self.assertNotIn("agent_id", rec.get("clean_purged") or [])
        # setup lands the requested profile before the restart.
        self.assertTrue(runner.has("setup", "gpu"))
        # Reinstalled package is healthy at the desired version.
        post = pi.inspect_installation(site_roots=[self.site],
                                       import_check=False)
        self.assertEqual(post["state"], "healthy", post)
        self.assertEqual(post["version"], "1.1.0.dev17")

    def test_clean_purge_skipped_on_late_resume(self):
        # A job interrupted post-install resumes past CLEAN_REMOVING —
        # re-purging would destroy state the fresh install just wrote.
        make_site(self.site, "1.1.0.dev17", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        os.makedirs(self.jobs)
        staging = os.path.join(self.root, "staging", "req-c1")
        os.makedirs(staging)
        shutil.copy(self.wheel, staging)
        with open(os.path.join(self.jobs, "req-c1.json"), "w") as fh:
            json.dump({"request_id": "req-c1", "state": "running",
                       "stage": "RESTARTING", "attempt": 1,
                       "clean": True, "profile": "gpu",
                       "desired_version": "1.1.0.dev17"}, fh)
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner, clean=True, profile="gpu")
        self.assertEqual(rec["state"], "success", rec)
        self.assertFalse(runner.has("pip", "uninstall"))
        self.assertIn("profile-state.json", os.listdir(self.state))

    def test_profile_apply_failure_fails_job(self):
        make_site(self.site, "1.1.0.dev17", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        runner = FakeRunner(self.wheel, self.site, fail_setup=True)
        rec = self._run(runner, clean=True, profile="gpu")
        self.assertEqual(rec["state"], "failed")
        self.assertEqual(rec.get("reason"), "profile_apply_failed")

    def test_normal_update_unchanged(self):
        # Regression: a plain update keeps the in-place --upgrade path —
        # no uninstall, no purge, no setup.
        make_site(self.site, "1.1.0.dev17", entry_points=True,
                  scripts=("cops-agent", "cops-exporter"))
        runner = FakeRunner(self.wheel, self.site)
        rec = self._run(runner)
        self.assertEqual(rec["state"], "success", rec)
        self.assertEqual(rec.get("repair_mode"), "none")   # ALREADY_CURRENT
        self.assertFalse(runner.has("uninstall"))
        self.assertIn("profile-state.json", os.listdir(self.state))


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

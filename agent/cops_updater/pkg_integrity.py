"""Generic installed-package integrity inspection and repair helpers.

This module exists because of the node303 failure class: an interrupted
pip uninstall/install leaves a HALF package behind — RECORD still lists
files that are gone (``cops_agent/scheduler.py``), pip's rename-based
uninstall leaves ``~``-prefixed remnants (``~ops_agent``,
``~~ps_agent``), and every subsequent install inherits the damage.

Nothing here special-cases a module name: the check is RECORD-driven,
so ANY missing file the distribution claims to ship is corruption.

Layering note: this lives in ``cops_updater`` on purpose — the repairer
must not import the possibly-broken patient package to diagnose it.

Python 3.6 compatible (no importlib.metadata, no dataclasses).
"""

import ast
import base64
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

# Modules the agent cannot START without — the minimum the stager's
# post-download integrity check may demand.  CONTRACT:
#  * Entries must be startup-critical, not merely "shipped".  Payload
#   completeness is already covered by RECORD hash verification and the
#   wheel_imports_ok() isolated-import check, so listing optional modules
#   here adds nothing but fragility.
#  * NEVER remove entries once a release shipping this list is in the
#   field: an older updater verifies NEW wheels against ITS OWN frozen
#   copy of this list, so a module deleted from the package while it is
#   still listed here makes self-update fail with
#   "critical_modules_missing" on every node running that updater —
#   exactly the 1.3.0 profile_detect.py incident.  Module removal from
#   cops_agent must wait until the fleet's minimum updater no longer
#   requires it, or ship an inert stub for one transition release.
REQUIRED_MODULES = (
    "cops_agent/__init__.py",
    "cops_agent/cli.py",
    "cops_agent/config.py",
    "cops_agent/server.py",
    "cops_agent/scheduler.py",
    "cops_agent/netselect.py",
    "cops_agent/heartbeat.py",
)

DIST_PACKAGES = {"cops-agent": "cops_agent", "cops-updater": "cops_updater"}


def wheel_startup_modules(path, package="cops_agent",
                          fallback=REQUIRED_MODULES):
    """Read the payload's self-declared startup-module contract
    (``<pkg>/required_modules.py`` -> ``STARTUP_MODULES``).  When the
    wheel ships it, that list wins over this verifier's frozen
    REQUIRED_MODULES — a future release that removes a module declares
    it gone instead of tripping ``critical_modules_missing`` on every
    node running this updater.  AST-literal parse only; anything
    unreadable falls back to the frozen list."""
    rel = "%s/required_modules.py" % package
    try:
        import zipfile
        with zipfile.ZipFile(path) as zf:
            if rel not in zf.namelist():
                return fallback
            src = zf.read(rel).decode("utf-8", "replace")
        for node in ast.parse(src).body:
            if not isinstance(node, ast.Assign):
                continue
            if not any(getattr(t, "id", "") == "STARTUP_MODULES"
                       for t in node.targets):
                continue
            val = ast.literal_eval(node.value)
            if isinstance(val, (list, tuple)) and \
                    all(isinstance(v, str) for v in val):
                return tuple(val)
    except Exception:
        pass
    return fallback


def _norm_pkg(dist):
    """'cops-agent' -> 'cops_agent' (wheel filename normalization)."""
    return re.sub(r"[-_.]+", "_", dist).lower()


def _same_dir(a, b):
    """True when two spellings resolve to the same directory — covers
    symlinked roots (/usr/local/lib64 -> lib) and bind mounts."""
    try:
        return os.path.samefile(a, b)
    except OSError:
        return os.path.realpath(a) == os.path.realpath(b)


def _dedupe_dirs(paths):
    """Drop alias duplicates (symlink/bind) preserving first-seen order."""
    out = []
    for p in paths:
        if not any(_same_dir(p, q) for q in out):
            out.append(p)
    return out


def site_dirs(extra=None):
    """site-package roots that may hold the distribution.

    ``sys.path`` covers venv + user-site installs; the fleet's root pip
    lands in /usr/local/lib*/python*/site-packages which IS on sys.path
    for the system interpreter.  ``extra`` appends additional roots.
    Roots are deduped by identity — a symlinked lib64->lib alias must
    not double-count the same dist-info (the retire-live-dist-info
    regression on shared-NFS fleet nodes).
    Callers that need CONFINEMENT (fixtures, alternate prefixes) pass
    ``site_roots`` to inspect_installation() instead — see below.
    """
    out = []
    for p in list(sys.path) + list(extra or []):
        if p and os.path.isdir(p) and p not in out:
            out.append(p)
    return _dedupe_dirs(out)


def _find_dist_infos(dist, roots):
    """All <norm>-<ver>.dist-info dirs across roots, newest-mtime first.

    Hits are deduped by identity: on hosts where site roots alias each
    other (/usr/local/lib64 -> lib, NFS-shared prefixes) the same
    dist-info would otherwise appear twice and land in
    ``extra_dist_infos`` — which DISTINFO_RECONCILING then retires,
    self-corrupting a healthy install.
    """
    norm = _norm_pkg(dist)
    found = []
    for root in roots:
        for di in glob.glob(os.path.join(root, norm + "-*.dist-info")):
            if os.path.isdir(di):
                found.append(di)
        for di in glob.glob(os.path.join(root, norm + "-*.egg-info")):
            if os.path.isdir(di):
                found.append(di)
    def _mt(d):
        try:
            return os.path.getmtime(d)
        except OSError:
            return 0.0
    found = _dedupe_dirs(found)
    found.sort(key=_mt, reverse=True)
    return found


def _dist_version(di):
    """Version from dist-info METADATA, falling back to the dir name."""
    try:
        with open(os.path.join(di, "METADATA"),
                  "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("Version:"):
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    base = os.path.basename(di)
    m = re.match(r"^[A-Za-z0-9_.]+?-([0-9][A-Za-z0-9.]*)\."
                 r"(?:dist|egg)-info$", base)
    return m.group(1) if m else ""


def _parse_record(path):
    """Parse a wheel RECORD: {arcname: {"sha256": b64, "size": int}}.

    Returns (entries, error).  Malformed lines are collected rather than
    silently skipped — a RECORD that cannot be trusted is itself
    corruption evidence.
    """
    entries = {}
    bad = []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                parts = line.split(",")
                arc = parts[0]
                rec = {"sha256": "", "size": -1}
                if len(parts) >= 2 and parts[1].startswith("sha256="):
                    rec["sha256"] = parts[1][len("sha256="):]
                if len(parts) >= 3 and parts[2] != "":
                    try:
                        rec["size"] = int(parts[2])
                    except ValueError:
                        bad.append(line)
                if arc:
                    entries[arc] = rec
                else:
                    bad.append(line)
    except OSError as e:
        return {}, "record_unreadable: %s" % e
    return entries, ("record_malformed: %d lines" % len(bad) if bad else "")


def _record_hash_ok(data, b64):
    digest = hashlib.sha256(data).digest()
    want = base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")
    return want == b64


def _is_orphan(name, package):
    """True when ``name`` is a pip-remnant of THIS package.

    pip's interrupted rename leaves ``~`` + name[1:] (``cops_agent`` ->
    ``~ops_agent``, ``~~ps_agent`` on a second generation).  Only
    ``~``-prefixed entries whose stripped form is a suffix of the
    package name (or of a ``<pkg>-X.dist-info/egg-info`` dir) count —
    an unrelated ``~something`` is never touched.
    """
    if not name.startswith("~"):
        return False
    stripped = name.lstrip("~")
    if not stripped:
        return False
    if package.endswith(stripped):
        return True
    if stripped.endswith((".dist-info", ".egg-info")):
        stem = stripped.split("-", 1)[0]
        if stem and package.endswith(stem):
            return True
    return False


def _find_orphans(roots, package):
    """Orphan pip-remnant dirs belonging to ``package`` across roots."""
    out = []
    for root in roots:
        try:
            names = os.listdir(root)
        except OSError:
            continue
        for n in names:
            if _is_orphan(n, package):
                out.append(os.path.join(root, n))
    return sorted(_dedupe_dirs(out))


def _find_package_dir(roots, package):
    for root in roots:
        cand = os.path.join(root, package)
        if os.path.isdir(cand):
            return cand
    return ""


def _importable(package):
    """Import check in a CLEAN subprocess — in-process import would
    poison the updater with the old/broken module state."""
    try:
        rc = subprocess.call(
            [sys.executable, "-c", "import %s" % package],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return rc == 0
    except Exception:
        return False


def _console_scripts(dist_info):
    """Console entry-point names the distribution must provide.

    Read from ``<dist-info>/entry_points.txt`` — the same metadata pip
    uses to lay the scripts down.  A missing ``cops-agent`` console
    script is exactly the node298t/300t/302t failure: pip's uninstall of
    a damaged same-version distribution dies looking for it.
    """
    path = os.path.join(dist_info, "entry_points.txt")
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
    except OSError:
        return []
    names = []
    in_cs = False
    for line in lines:
        s = line.strip()
        if s.startswith("["):
            in_cs = s.lower() == "[console_scripts]"
            continue
        if in_cs and s and not s.startswith("#"):
            name = s.split("=", 1)[0].strip()
            if name:
                names.append(name)
    return names


def _script_dirs(roots, include_sysconfig=True):
    """Candidate console-script directories for the given site roots.

    ``sysconfig.get_path('scripts')`` covers the real interpreter
    (/usr/local/bin for a root pip install); each site root also
    contributes its prefix ``bin`` (``.../lib/pythonX.Y/site-packages``
    -> ``<prefix>/bin``) so fixture/venv prefixes resolve correctly.
    ``include_sysconfig=False`` confines checks to the given roots —
    a fixture must never pass because the HOST has the scripts.
    """
    out = []
    if include_sysconfig:
        try:
            import sysconfig
            d = sysconfig.get_path("scripts")
            if d:
                out.append(d)
        except Exception:
            pass
        # The running interpreter's bin dir — the per-host venv
        # (``/<hostname>_cops_agent/bin``) on current installs.
        import sys
        d = os.path.dirname(sys.executable)
        if d and d not in out:
            out.append(d)
        # pip's script target is scheme/platform dependent
        # (posix_prefix -> /usr/bin, posix_local -> /usr/local/bin) —
        # check both canonical locations, never just sysconfig's word.
        for d in ("/usr/local/bin", "/usr/bin"):
            if d not in out:
                out.append(d)
    for root in roots:
        # site-packages -> pythonX.Y -> lib -> <prefix>/bin
        cand = os.path.normpath(os.path.join(root, "..", "..", "..", "bin"))
        if os.path.isdir(cand) and cand not in out:
            out.append(cand)
        # Flat fixture layouts keep bin/ beside the site root.
        sib = os.path.join(os.path.dirname(root.rstrip("/")), "bin")
        if os.path.isdir(sib) and sib not in out:
            out.append(sib)
    return out


def inspect_installation(dist="cops-agent", site_roots=None,
                         import_check=True, script_dirs=None):
    """Structured integrity state for an installed distribution.

    Returns::

        {"state": "healthy"|"degraded"|"corrupt"|"absent",
         "version": "...", "package_dir": "...", "dist_info": "...",
         "missing_files": [...], "mismatched_files": [...],
         "orphan_dirs": [...], "extra_dist_infos": [...],
         "console_scripts": [...], "missing_console_scripts": [...],
         "import_ok": bool, "record_ok": bool, "detail": "..."}

    healthy  — package dir + dist-info + RECORD present, every RECORD
               file exists with matching hash, package imports, no
               orphan remnants.
    degraded — imports and files present but verification metadata is
               incomplete (no RECORD, unreadable RECORD) or orphan
               remnants exist alongside an otherwise working install.
    corrupt  — files RECORD claims are missing/hashed-wrong, the
               package dir is absent while remnants/metadata remain,
               dist-info absent, a declared console entry point is
               missing from the script dir (the node298t class), or
               the package fails to import.
    absent   — no package, no dist-info, no remnants: a fresh node,
               not a damaged one.
    """
    package = DIST_PACKAGES.get(dist, _norm_pkg(dist))
    if site_roots is not None:
        # Explicit roots confine inspection — a fixture/alternate prefix
        # must never see a same-named package on sys.path.
        roots = _dedupe_dirs(
            [p for p in site_roots if p and os.path.isdir(p)])
    else:
        roots = site_dirs()
    pkg_dir = _find_package_dir(roots, package)
    dist_infos = _find_dist_infos(dist, roots)
    di = dist_infos[0] if dist_infos else ""
    orphans = _find_orphans(roots, package)
    missing, mismatched = [], []
    record_ok = True
    detail = []

    version = _dist_version(di) if di else ""

    if di:
        rec_path = os.path.join(di, "RECORD")
        if not os.path.isfile(rec_path):
            record_ok = False
            detail.append("record_missing")
        else:
            entries, err = _parse_record(rec_path)
            if err:
                record_ok = False
                detail.append(err)
            site_root = os.path.dirname(di)
            for arc, rec in entries.items():
                target = os.path.join(site_root, arc)
                if arc.endswith("RECORD") or not os.path.exists(target):
                    # RECORD itself has no hash/size entry; every other
                    # listed file MUST exist on disk.
                    if not arc.endswith("RECORD"):
                        missing.append(arc)
                    continue
                if rec.get("sha256") and not arc.endswith(('.pyc',)):
                    try:
                        with open(target, "rb") as f:
                            data = f.read()
                        if not _record_hash_ok(data, rec["sha256"]):
                            mismatched.append(arc)
                    except OSError:
                        missing.append(arc)
    else:
        detail.append("dist_info_missing")

    # A file the wheel must ship missing on disk is corruption no matter
    # what RECORD says — catches RECORD-less and hand-damaged installs.
    for rel in (REQUIRED_MODULES if dist == "cops-agent" else ()):
        if pkg_dir and not os.path.isfile(
                os.path.join(os.path.dirname(pkg_dir), rel)):
            if rel not in missing:
                missing.append(rel)

    # Console entry points (node298t class): the distribution declares
    # scripts in entry_points.txt — a missing cops-agent/cops-updater
    # binary is corruption even when every cops_*.py file is present,
    # because pip's normal uninstall dies on the absent script.
    eps = _console_scripts(di) if di else []
    if script_dirs is not None:
        sdirs = list(script_dirs)
    elif site_roots is not None:
        # Confined fixture inspection — only script dirs derived from
        # the given roots; the host's real bin dirs are out of scope.
        sdirs = _script_dirs(roots, include_sysconfig=False)
    else:
        sdirs = _script_dirs(roots)
    missing_scripts = [n for n in eps
                       if not any(os.path.isfile(os.path.join(d, n))
                                  for d in sdirs)]
    if missing_scripts:
        detail.append("console_script_missing: %s"
                      % ",".join(missing_scripts))

    imp = _importable(package) if import_check else None

    if not pkg_dir and not di and not orphans:
        state = "absent"      # never installed — nothing to repair
    elif not pkg_dir or not di or missing or missing_scripts or \
            (pkg_dir and imp is False):
        state = "corrupt"
    elif not record_ok or mismatched or orphans:
        state = "degraded"
    else:
        state = "healthy"

    return {"state": state, "version": version,
            "package": package, "dist": dist,
            "package_dir": pkg_dir, "dist_info": di,
            "extra_dist_infos": dist_infos[1:],
            "missing_files": sorted(missing),
            "mismatched_files": sorted(mismatched),
            "orphan_dirs": [os.path.basename(o) for o in orphans],
            "orphan_paths": orphans,
            "console_scripts": eps,
            "missing_console_scripts": missing_scripts,
            "import_ok": imp, "record_ok": record_ok,
            "detail": ";".join(detail)}


def _safe_move(src, dest_dir):
    """Move ``src`` under ``dest_dir`` preserving its name; collision ->
    suffixed.  Returns the destination path."""
    os.makedirs(dest_dir, exist_ok=True)
    base = os.path.basename(src.rstrip("/"))
    dst = os.path.join(dest_dir, base)
    n = 1
    while os.path.exists(dst):
        dst = os.path.join(dest_dir, "%s.%d" % (base, n))
        n += 1
    try:
        os.rename(src, dst)
    except OSError:
        # Cross-device or stubborn dir — copy then remove.
        if os.path.isdir(src):
            shutil.copytree(src, dst, symlinks=True)
            shutil.rmtree(src)
        else:
            shutil.copy2(src, dst)
            os.unlink(src)
    return dst


def quarantine_remnants(paths, quarantine_dir):
    """Move positively-identified remnants into quarantine (A5).

    NEVER deletes — the remnants are evidence and potential rollback
    material.  Only paths the caller passed are touched; nothing glob-
    deletes ``~*``.
    """
    moved = []
    for p in paths:
        if not os.path.exists(p):
            continue
        if not os.path.basename(p.rstrip("/")).startswith("~"):
            continue  # refuse to quarantine non-remnant paths
        moved.append(_safe_move(p, quarantine_dir))
    return moved


def backup_installation(info, backup_dir):
    """Snapshot package dir + dist-info for rollback (A8).

    ``info`` is the inspect_installation() result.  Returns the backup
    root (empty when nothing existed to back up — a fresh install).
    """
    saved = False
    for key, sub in (("package_dir", "package"), ("dist_info", "dist")):
        src = info.get(key) or ""
        if src and os.path.exists(src):
            _safe_move_copy(src, os.path.join(backup_dir, sub))
            saved = True
    return backup_dir if saved else ""


def _safe_move_copy(src, dst):
    if os.path.isdir(src):
        shutil.copytree(src, dst, symlinks=True)
    else:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)


def restore_backup(backup_dir, info):
    """Restore a backup produced by backup_installation().

    Only restores into the site root the backup came from.  Returns
    True when something was restored.  Callers must re-inspect — a
    restored backup that was itself corrupt is still corrupt (A8:
    never restore corruption and call it success).
    """
    restored = False
    pkg_dir = info.get("package_dir") or ""
    di = info.get("dist_info") or ""
    for sub, dst in (("package", pkg_dir), ("dist", di)):
        src = os.path.join(backup_dir, sub)
        if not os.path.isdir(src) or not dst:
            continue
        if os.path.exists(dst):
            shutil.rmtree(dst)
        shutil.copytree(src, dst, symlinks=True)
        restored = True
    return restored


def retire_dist_infos(paths, quarantine_dir):
    """A6: after a verified install, older dist-info entries move to
    quarantine — never deleted, never touching foreign metadata.

    Input is deduped by identity first: the same dist-info reachable
    through aliased roots must move once, not twice."""
    moved = []
    for p in _dedupe_dirs(paths):
        if not os.path.isdir(p):
            continue
        base = os.path.basename(p)
        if not base.endswith((".dist-info", ".egg-info")):
            continue
        moved.append(_safe_move(p, quarantine_dir))
    return moved


def installed_files_ok(info):
    """True when the last inspect shows every RECORD file present and
    every declared console entry point exists."""
    return bool(info) and not info.get("missing_files") and \
        not info.get("missing_console_scripts") and \
        info.get("package_dir") and info.get("dist_info")


def inspect_wheel(path, package="cops_agent", required=REQUIRED_MODULES):
    """Validate a wheel artifact before it becomes a rollout candidate.

    Checks (A1/A2): readable zip, valid RECORD, every RECORD-listed file
    present with matching sha256, and every required module shipped.
    The required list is a MINIMUM, not the whole check — RECORD covers
    every file.  Returns::

        {"ok": bool, "error": "", "files": {arc: {sha256, size}},
         "missing_modules": [...], "wheel_sha256": "...", "size": int}
    """
    import zipfile
    out = {"ok": False, "error": "", "files": {},
           "missing_modules": [], "wheel_sha256": "", "size": 0}
    try:
        with open(path, "rb") as f:
            blob = f.read()
    except OSError as e:
        out["error"] = "wheel_unreadable: %s" % e
        return out
    out["wheel_sha256"] = hashlib.sha256(blob).hexdigest()
    out["size"] = len(blob)
    try:
        zf = zipfile.ZipFile(path)
        names = set(zf.namelist())
    except Exception as e:
        out["error"] = "wheel_not_zip: %s" % e
        return out
    record_names = [n for n in names if n.endswith(".dist-info/RECORD")]
    if not record_names:
        out["error"] = "record_missing"
        return out
    try:
        raw = zf.read(record_names[0]).decode("utf-8", "replace")
    except Exception as e:
        out["error"] = "record_unreadable: %s" % e
        return out
    entries, err = _parse_record_text(raw)
    if err:
        out["error"] = err
        return out
    files = {}
    bad_hash, missing = [], []
    for arc, rec in entries.items():
        if arc not in names:
            missing.append(arc)
            continue
        try:
            data = zf.read(arc)
        except Exception:
            missing.append(arc)
            continue
        files[arc] = {"sha256": hashlib.sha256(data).hexdigest(),
                      "size": len(data)}
        if rec.get("sha256") and not _record_hash_ok(data, rec["sha256"]):
            bad_hash.append(arc)
    for rel in required:
        if package == "cops_agent" and rel not in names:
            out["missing_modules"].append(rel)
    out["files"] = files
    if missing:
        out["error"] = "record_files_missing: %s" % ",".join(missing[:8])
    elif bad_hash:
        out["error"] = "record_hash_mismatch: %s" % ",".join(bad_hash[:8])
    elif out["missing_modules"]:
        out["error"] = "critical_modules_missing: %s" % \
            ",".join(out["missing_modules"])
    else:
        out["ok"] = True
    return out


def wheel_imports_ok(path, modules=None):
    """Extract a wheel into an isolated temp dir and import it there —
    proves the package stands alone (A1: 'cannot be imported from an
    isolated extraction' fails publication).  Returns (ok, detail)."""
    import tempfile
    import zipfile
    modules = modules or ("cops_agent", "cops_agent.scheduler",
                          "cops_agent.server")
    tmp = tempfile.mkdtemp(prefix="cops-whlcheck-")
    try:
        with zipfile.ZipFile(path) as z:
            z.extractall(tmp)
        env = dict(os.environ)
        env["PYTHONPATH"] = tmp
        for mod in modules:
            p = subprocess.run(
                [sys.executable, "-c", "import %s" % mod],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                env=env, timeout=60)
            if p.returncode != 0:
                return False, "isolated import %s failed: %s" % (
                    mod, (p.stdout or b"").decode(
                        "utf-8", "replace")[-200:])
        return True, ""
    except Exception as e:
        return False, "isolated extraction failed: %s" % e
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _parse_record_text(text):
    """RECORD content from an already-opened source (wheel member)."""
    entries = {}
    bad = 0
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(",")
        arc = parts[0]
        rec = {"sha256": "", "size": -1}
        if len(parts) >= 2 and parts[1].startswith("sha256="):
            rec["sha256"] = parts[1][len("sha256="):]
        if len(parts) >= 3 and parts[2] != "":
            try:
                rec["size"] = int(parts[2])
            except ValueError:
                bad += 1
        if arc:
            entries[arc] = rec
        else:
            bad += 1
    return entries, ("record_malformed: %d lines" % bad if bad else "")


def main(argv=None):
    """CLI: ``python3 -m cops_updater.pkg_integrity [dist] [--json]`` —
    used by install.sh preflight and by operators diagnosing a node."""
    import argparse
    ap = argparse.ArgumentParser(prog="pkg_integrity")
    ap.add_argument("dist", nargs="?", default="cops-agent")
    ap.add_argument("--site", action="append", default=[],
                    help="extra site-packages root (fixtures/tests)")
    ap.add_argument("--no-import", action="store_true")
    args = ap.parse_args(argv)
    info = inspect_installation(args.dist, site_roots=args.site,
                                import_check=not args.no_import)
    print(json.dumps(info, indent=2, sort_keys=True))
    return 0 if info["state"] == "healthy" else 1


if __name__ == "__main__":
    sys.exit(main())

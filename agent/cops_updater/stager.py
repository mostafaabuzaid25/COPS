"""Staged package update driver — the reproducible rollout state machine.

Replaces the all-in-shell staged script: systemd-run still detaches the
job (a service restart must never kill the update before it records its
outcome), but the unit now invokes ONE Python entry point::

    python3 -m cops_updater.stager <request_id> <package> <version> <server>

Every stage transition is persisted into the job record, so an
interrupted update resumes from the last safe stage on the next run
instead of starting blind.  All external effects (pip, systemctl,
curl, downloads) go through injectable seams so the whole machine is
fixture-tested without touching a live node.

State machine (G2/Part J):

    STAGING -> PACKAGE_VALIDATING -> EXISTING_INSTALL_CHECK
      -> [CLEAN_REMOVING] -> ALREADY_CURRENT | INSTALLING | REPAIRING
      -> IMPORT_VERIFYING -> DISTINFO_RECONCILING -> [PROFILE_APPLYING]
      -> RESTARTING -> SERVICE_VERIFYING
      -> PROFILE_STATE_RESET -> PROFILE_DETECTING
      -> PROFILE_RECONCILING -> HEARTBEAT_WAITING -> COMPLETED

ALREADY_CURRENT: installed == desired AND integrity healthy — pip is
never invoked (no uninstall of a same-version distribution, the
node298t/300t/302t failure class).  Detection + profile reconciliation
still run.  A ``clean`` job NEVER takes this shortcut — reprovision
means remove-then-reinstall even at the same version.

CLEAN_REMOVING (clean reprovision — how operator profile changes land):
the service stops, ``pip uninstall`` removes the package, and runtime
state under the state dir is purged EXCEPT ``agent_id`` (the identity
binding) — /etc/cops-agent credentials, keys and config are never
touched.  The wheel then installs fresh (--ignore-installed) so the
node comes up exactly on the desired version with no inherited state.

PROFILE_APPLYING runs ``cops-agent setup <profile>`` after install —
the same lock-the-role write the legacy set-profile path performed,
now guaranteed to land on a clean package+state.

PROFILE_STATE_RESET drops AUTO-generated detection state on a detector-
schema change (the false-Matrox-GPU migration); locked profiles,
agent_id, tokens and asset bindings are never touched.

Terminal: FAILED with a machine-readable ``reason`` (G2 list) or
REPAIR_FAILED when even rollback could not produce a healthy install.
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

from . import JOBS_DIR
from . import pkg_integrity

STAGES = ("STAGING", "PACKAGE_VALIDATING", "EXISTING_INSTALL_CHECK",
          "CLEAN_REMOVING", "ALREADY_CURRENT", "INSTALLING", "REPAIRING",
          "IMPORT_VERIFYING", "DISTINFO_RECONCILING", "PROFILE_APPLYING",
          "RESTARTING", "SERVICE_VERIFYING", "PROFILE_STATE_RESET",
          "PROFILE_DETECTING", "PROFILE_RECONCILING",
          "HEARTBEAT_WAITING", "COMPLETED")

# Which package's systemd unit gets restarted after install.
_SERVICE_FOR = {"cops-agent": "cops-agent", "cops-updater": "cops-updater"}


def _norm_ver(v):
    """'1.1.0-0.dev18' ~ '1.1.0.dev18' — RPM-era epoch hyphen and the
    pip-normalized form compare equal (skill note: never fail a same-
    version check on the separator alone)."""
    return re.sub(r"-0\.", ".", str(v or "").strip())


def _default_runner(argv, timeout=300, env=None):
    """Subprocess seam — returns (rc, combined_output)."""
    try:
        p = subprocess.run(argv, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=timeout,
                           env=env)
        return p.returncode, (p.stdout or b"").decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return 124, "timeout after %ss" % timeout
    except OSError as e:
        return 127, str(e)


def _default_fetch(url, dest, timeout=120, headers=None):
    """HTTPS fetch seam — curl -sk (site TLS is upstream-owned; the app
    layer still authenticates) with bounded retries + jitter."""
    import random
    argv = ["curl", "-sfk", "--max-time", str(int(timeout))]
    # Proven-path pin — resolve the URL host:port to the install-proven
    # edge address when the job env carries one (no DNS trust).
    edge_ip = os.environ.get("EDGE_IP") or ""
    m = re.match(r"https?://([^@/]+@)?([^:/]+)(?::(\d+))?", url or "")
    if edge_ip and re.match(r"^\d+\.\d+\.\d+\.\d+$", edge_ip) and m:
        argv += ["--resolve", "%s:%s:%s" %
                 (m.group(2), m.group(3) or "443", edge_ip)]
    for k, v in (headers or {}).items():
        argv += ["-H", "%s: %s" % (k, v)]
    argv += ["-o", dest, url]
    for attempt in range(3):
        rc, out = _default_runner(argv, timeout=timeout + 30)
        if rc == 0 and os.path.isfile(dest):
            return True, out
        if attempt < 2:
            time.sleep(min(8.0, 2.0 ** attempt) +
                       random.uniform(0, 0.5))
    return False, out


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


class _Job(object):
    """Persistent per-request state — every transition lands on disk."""

    def __init__(self, jobs_dir, request_id):
        self.dir = jobs_dir
        self.rid = re.sub(r"[^A-Za-z0-9_.\-]", "_", request_id)
        self.path = os.path.join(jobs_dir, self.rid + ".json")
        self.log = os.path.join(jobs_dir, self.rid + ".log")
        os.makedirs(jobs_dir, exist_ok=True)

    def load(self):
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def save(self, **fields):
        rec = self.load()
        rec.update(fields)
        rec["request_id"] = self.rid
        rec["updated_at"] = time.time()
        tmp = self.path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(rec, f, indent=2)
        os.replace(tmp, self.path)
        return rec

    def step(self, msg):
        with open(os.path.join(self.dir, self.rid + ".detail"),
                  "w", encoding="utf-8") as f:
            f.write(msg + "\n")
        try:
            with open(self.log, "a", encoding="utf-8") as f:
                f.write("cops-updater[%s] %s\n" % (self.rid, msg))
        except OSError:
            pass

    def stage(self, stage, **fields):
        self.step(stage.lower())
        fields["stage"] = stage
        return self.save(**fields)


def _rekey_index(url, repo_key):
    """Replace the index URL's userinfo with the fresh dispatch key.

    The recorded endpoint (host:port/path) stays — it is the
    install-proven route — but the recorded key is untrusted: bootstrap
    keys expire ~30 min after install, and a ``setup`` run without a
    key writes the URL with no userinfo at all.  A fresh per-dispatch
    repo_key always wins over whatever the file holds.
    """
    m = re.match(r"(https?://)(?:[^@/]*@)?(.+)$", url or "")
    if not m:
        return url
    return "%scops:%s@%s" % (m.group(1), repo_key, m.group(2))


def _pip_index(server, repo_key, conf="/etc/cops-agent/pip-repo.conf"):
    """Recorded index endpoint wins (written at setup); the dispatch
    repo_key always re-keys it.  Without a dispatch key the recorded
    URL is used verbatim; absent the file, server+repo_key."""
    try:
        with open(conf, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line.startswith("index_url") or \
                        line.startswith("baseurl"):
                    url = line.split("=", 1)[1].strip()
                    if repo_key:
                        return _rekey_index(url, repo_key)
                    return url
    except OSError:
        pass
    if repo_key and server:
        m = re.match(r"(https?)://([^/]+)", server)
        if m:
            return "%s://cops:%s@%s/pypi/simple" % (
                m.group(1), repo_key, m.group(2))
    return ""


def _edge_host(url):
    m = re.match(r"https?://(?:[^@/]*@)?([^:/]+)", url or "")
    return m.group(1) if m else ""


def _env_with_index(index):
    env = dict(os.environ)
    env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
    # Proven-path pin: the dispatch env file carries the install-proven
    # edge address — dial the index through it so a stale/rotating DNS
    # answer cannot strand the update (same rule as install.sh).
    edge_ip = env.get("EDGE_IP") or ""
    if edge_ip and re.match(r"^\d+\.\d+\.\d+\.\d+$", edge_ip):
        index = re.sub(r"(https?://(?:[^@/]*@)?)[^:/]+",
                       r"\g<1>" + edge_ip, index, count=1)
    env["PIP_INDEX_URL"] = index
    # Upstream owns TLS — pip treats the edge as a trusted host rather
    # than layering a COPS-owned CA requirement on top (Part K).
    host = _edge_host(index)
    if host:
        env["PIP_TRUSTED_HOST"] = host
    # trusted-host's insecure adapter is mounted on "https://<host>/" —
    # a prefix that never matches "<host>:<port>" URLs, so a non-443
    # edge still verifies against public CAs and fails on the COPS CA.
    # Point pip at the staged CA so transport verify actually passes.
    if index.startswith("https:") and \
            os.path.exists("/etc/cops-agent/ca.crt"):
        env["REQUESTS_CA_BUNDLE"] = "/etc/cops-agent/ca.crt"
    return env


def _download_wheel(job, package, version, index, staging, runner,
                    fetch, env):
    """Download the exact-version wheel into staging — pip resolves the
    filename, never a network-stream install (A2)."""
    os.makedirs(staging, exist_ok=True)
    rc, out = runner(
        [sys.executable, "-m", "pip", "download", "--no-deps",
         "--dest", staging, "%s==%s" % (package, version)],
        timeout=600, env=env)
    wheels = [f for f in os.listdir(staging) if f.endswith(".whl")] \
        if os.path.isdir(staging) else []
    if rc != 0 or not wheels:
        # Direct PEP503 fetch fallback — the simple index anchors carry
        # the wheel URL; works when pip itself is too old/broken.
        pkg = package.replace("-", "_")
        url = index.rstrip("/") + "/" + package.replace("_", "-") + "/"
        ok, page = fetch(url, os.path.join(staging, "index.html"))
        if ok:
            try:
                with open(os.path.join(staging, "index.html"),
                          "r", encoding="utf-8") as f:
                    html = f.read()
                for m in re.finditer(r'href="([^"]+\.whl)[^"]*"', html):
                    fname = m.group(1).rsplit("/", 1)[-1]
                    if fname.startswith(pkg) and \
                            ("-%s-" % version) in fname:
                        base = index.rsplit("/simple", 1)[0]
                        ok, out = fetch(
                            "%s/packages/%s" % (base, fname),
                            os.path.join(staging, fname))
                        if ok:
                            wheels = [fname]
                        break
            except OSError:
                pass
    if not wheels:
        return "", "package_not_found"
    return os.path.join(staging, sorted(wheels)[0]), ""


def _agent_bin():
    for cand in (os.path.join(os.path.dirname(sys.executable),
                              "cops-agent"),
                 "/usr/local/bin/cops-agent", "/usr/bin/cops-agent"):
        if os.path.isfile(cand):
            return cand
    return "cops-agent"


def _yml_value(config_path, key):
    """Flat ``key: value`` read from agent.yml (no YAML dependency)."""
    try:
        with open(config_path, "r", encoding="utf-8") as f:
            for line in f:
                s = line.split("#", 1)[0].strip()
                if s.startswith(key + ":"):
                    return s.split(":", 1)[1].strip().strip("\"'")
    except OSError:
        pass
    return ""


def _detector_schema_version(site_roots=None):
    """DETECTOR_SCHEMA_VERSION from the installed profile_detect.py —
    the constant is read, never imported (the updater must not load
    the patient package to inspect it)."""
    roots = [r for r in (site_roots or []) if r]
    if not roots:
        roots = [p for p in sys.path if p]
    for root in roots:
        path = os.path.join(root, "cops_agent", "profile_detect.py")
        try:
            with open(path, "r", encoding="utf-8") as f:
                m = re.search(r"DETECTOR_SCHEMA_VERSION\s*=\s*(\d+)",
                              f.read())
        except OSError:
            continue
        if m:
            return int(m.group(1))
    return None


def _detector_schema_reason(site_roots=None):
    """SCHEMA_CHANGE_REASON from the installed profile_detect.py — the
    migration reason the update job + UI surface (same no-import rule
    as _detector_schema_version)."""
    roots = [r for r in (site_roots or []) if r]
    if not roots:
        roots = [p for p in sys.path if p]
    for root in roots:
        path = os.path.join(root, "cops_agent", "profile_detect.py")
        try:
            with open(path, "r", encoding="utf-8") as f:
                m = re.search(
                    r"SCHEMA_CHANGE_REASON\s*=\s*[\"']([^\"']+)[\"']",
                    f.read())
        except OSError:
            continue
        if m:
            return m.group(1)
    return ""


def _profile_state_reset(state_dir, config_path, site_roots=None):
    """PROFILE_STATE_RESET — drop AUTO-generated detection state.

    Triggered when the persisted detector_schema is stale (the
    detector rules themselves changed — e.g. the Matrox-VGA-as-GPU
    fix).  Only detection-derived keys are removed; agent_id, tokens,
    asset_id, operator locks and history survive.  Locked nodes are
    never reset — the lock is operator intent, not detector state.
    """
    if _yml_value(config_path, "profile_mode") == "locked":
        return {"reset": False, "reason": "locked_profile_preserved"}
    schema_now = _detector_schema_version(site_roots)
    if schema_now is None:
        return {"reset": False, "reason": "schema_unknown"}
    path = os.path.join(state_dir, "profile-state.json")
    try:
        with open(path, "r", encoding="utf-8") as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {}
    if st.get("detector_schema") == schema_now and st.get("detected"):
        return {"reset": False, "reason": "schema_current",
                "schema": schema_now}
    old = {"detected": st.get("detected") or "",
           "effective": st.get("effective") or ""}
    # Identity/history survives — only detection-derived keys reset.
    keep = {k: st[k] for k in
            ("mode", "previous", "previous_configured_profile",
             "legacy_auto_profile", "changed_at")
            if k in st}
    keep["detector_schema"] = schema_now
    keep["schema_reset_reason"] = \
        _detector_schema_reason(site_roots) or \
        "detector_v%d_schema_upgrade" % schema_now
    keep["schema_reset_at"] = time.time()
    try:
        os.makedirs(state_dir, exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(keep, f, indent=2, sort_keys=True)
        os.replace(tmp, path)
    except OSError as e:
        return {"reset": False, "reason": "state_write_failed",
                "error": str(e)}
    out = {"reset": True, "schema": schema_now,
           "reason": keep["schema_reset_reason"]}
    out.update(old)
    return out


def _purge_state(state_dir, keep=("agent_id",)):
    """CLEAN_REMOVING helper — drop runtime state, keep identity.

    Removes every entry under ``state_dir`` except the ``keep`` names
    (``agent_id`` — the node's identity binding — must survive a clean
    reprovision or the next heartbeat registers a duplicate asset).
    Returns the list of removed basenames.
    """
    removed = []
    try:
        names = os.listdir(state_dir)
    except OSError:
        return removed
    for name in names:
        if name in keep:
            continue
        path = os.path.join(state_dir, name)
        try:
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.remove(path)
            removed.append(name)
        except OSError:
            pass
    return removed


def _ensure_freeipmi(runner, env=None):
    """Best-effort freeipmi toolset on the node — operator-directed uniform
    tooling.  The agent itself NEVER invokes IPMI (in-band IPMI is purged);
    the binaries serve the management-side OOB plane and operator use only.
    Never fatal — returns (rc, detail) purely for the job journal.
    """
    rc, _out = runner(["sh", "-c", "command -v ipmipower >/dev/null 2>&1 || command -v ipmi-power >/dev/null 2>&1"],
                      timeout=20)
    if rc == 0:
        return 0, "already present"
    # Primary path: the freeipmi-tools wheel from the edge pip index —
    # one distribution channel with the agent itself, no OS-repo
    # dependency.  pip's script handling does not reliably preserve the
    # exec bit across versions — chmod is unconditional afterwards.
    pipbin = sys.executable
    rc, out = runner([pipbin, "-m", "pip", "install", "freeipmi-tools",
                      "--quiet", "--no-input"], timeout=600, env=env)
    if rc == 0:
        runner(["sh", "-c",
                "chmod +x $(dirname $(command -v pip3 2>/dev/null || echo /usr/bin/pip3))/ipmi* 2>/dev/null; "
                "chmod +x /usr/local/bin/ipmi* 2>/dev/null; true"], timeout=30)
        rc2, _o = runner(["sh", "-c", "command -v ipmi-sel >/dev/null 2>&1 || command -v ipmipower >/dev/null 2>&1 || ls /usr/local/bin/ipmi-sel >/dev/null 2>&1"], timeout=15)
        if rc2 == 0:
            return 0, "installed via pip wheel freeipmi-tools"
    # Fallback: OS package manager (original path).
    for tool, cmd in (
        ("dnf", ["dnf", "install", "-y", "freeipmi"]),
        ("yum", ["yum", "install", "-y", "freeipmi"]),
        ("apt-get", ["env", "DEBIAN_FRONTEND=noninteractive",
                     "apt-get", "install", "-y", "freeipmi"]),
        ("zypper", ["zypper", "-n", "install", "-y", "freeipmi"]),
    ):
        rc, _out = runner(["sh", "-c",
                           "command -v %s >/dev/null 2>&1" % tool], timeout=15)
        if rc != 0:
            continue
        rc, out = runner(cmd, timeout=300)
        if rc == 0:
            return 0, "installed via %s" % tool
    return 1, "no working package-manager path (non-fatal)"


def run_staged(request_id, package, desired_version, server,
               jobs_dir=JOBS_DIR, repo_key="", runner=None,
               fetch=None, site_roots=None, skip_restart=False,
               skip_heartbeat=False, state_dir=None, config_path=None,
               clean=False, profile=""):
    """Execute the full staged update.  Returns the final job record.

    ``runner``/``fetch`` inject fakes for fixtures; ``site_roots``
    confines integrity checks to a fixture site-packages; ``skip_*``
    flag the stages that need a live service (tests assert the state
    transitions happened without requiring systemd).  ``state_dir`` /
    ``config_path`` locate profile-state.json and agent.yml for the
    PROFILE_STATE_RESET stage (fixture-injectable).

    ``clean`` runs CLEAN_REMOVING — uninstall + state purge (agent_id
    survives) — and forces a fresh install even at the same version;
    ``profile`` runs ``setup <profile>`` at PROFILE_APPLYING so the
    node lands locked on the requested role.
    """
    runner = runner or _default_runner
    fetch = fetch or _default_fetch
    clean = bool(clean)
    profile = str(profile or "").strip()
    config_path = config_path or os.environ.get(
        "COPS_AGENT_CONFIG", "/etc/cops-agent/agent.yml")
    state_dir = state_dir or os.environ.get(
        "COPS_AGENT_STATE_DIR", "/var/lib/cops-agent")
    job = _Job(jobs_dir, request_id)
    rec = job.load()

    # --- resume / idempotency -----------------------------------------
    # A completed job for this request is returned verbatim — the same
    # request_id never re-runs an install (G4).  An interrupted job
    # resumes at its last persisted stage (H1).
    if rec.get("state") == "success" and rec.get("stage") == "COMPLETED":
        return rec
    resume_at = rec.get("stage") or ""
    attempt = int(rec.get("attempt") or 0) + (1 if not rec else 0)
    dist = package
    pkg_name = pkg_integrity.DIST_PACKAGES.get(dist, dist.replace("-", "_"))
    staging = os.path.join(os.path.dirname(jobs_dir.rstrip("/")),
                           "staging", request_id)
    quarantine = os.path.join(os.path.dirname(jobs_dir.rstrip("/")),
                              "quarantine", request_id)
    backup = os.path.join(os.path.dirname(jobs_dir.rstrip("/")),
                          "backup", request_id)

    job.stage("STAGING", state="running", op=dist + ".update",
              attempt=attempt, desired_version=desired_version,
              previous_version=rec.get("previous_version") or "",
              release_id=rec.get("release_id") or desired_version,
              clean=clean, profile=profile,
              resumed_from=resume_at or "")

    # --- STAGING: exact wheel on disk first ----------------------------
    index = _pip_index(server, repo_key)
    env = _env_with_index(index) if index else dict(os.environ)
    wheel = ""
    if resume_at in STAGES[:STAGES.index("PACKAGE_VALIDATING") + 1] or \
            not resume_at or resume_at == "STAGING":
        wheel, err = _download_wheel(job, package, desired_version,
                                     index, staging, runner, fetch, env)
        if not wheel:
            return job.save(state="failed", stage="FAILED",
                            reason="package_not_found",
                            detail="could not stage %s==%s" %
                            (package, desired_version))
    else:
        # Resumed past staging — reuse the already-staged wheel.
        staged = [os.path.join(staging, f) for f in
                  os.listdir(staging) if f.endswith(".whl")] \
            if os.path.isdir(staging) else []
        wheel = staged[0] if staged else ""
        if not wheel:
            job.step("staged wheel lost — restaging")
            wheel, err = _download_wheel(
                job, package, desired_version, index, staging,
                runner, fetch, env)
            if not wheel:
                return job.save(state="failed", stage="FAILED",
                                reason="package_not_found")

    # --- PACKAGE_VALIDATING -------------------------------------------
    job.stage("PACKAGE_VALIDATING")
    wc = pkg_integrity.inspect_wheel(
        wheel, package=pkg_name,
        required=(pkg_integrity.wheel_startup_modules(wheel, pkg_name)
                  if dist == "cops-agent" else ()))
    if not wc["ok"]:
        return job.save(state="failed", stage="FAILED",
                        reason="package_incomplete",
                        detail=wc["error"], wheel=wheel)
    job.save(wheel_sha256=wc["wheel_sha256"], wheel=wheel)

    # Optional release manifest — when fetchable, the wheel hash MUST
    # match its entry (A2 manifest verification).
    manifest_path = os.path.join(staging, "release-manifest.json")
    manifest_sha = ""
    if server:
        ok, _o = fetch(server.rstrip("/") +
                       "/pypi/files/release-manifest.json",
                       manifest_path)
        if ok:
            try:
                with open(manifest_path, "r", encoding="utf-8") as f:
                    manifest = json.load(f)
                manifest_sha = _sha256(manifest_path)
                entry = (manifest.get("wheels") or {}).get(
                    os.path.basename(wheel)) or {}
                if entry and entry.get("sha256") and \
                        entry["sha256"] != wc["wheel_sha256"]:
                    return job.save(
                        state="failed", stage="FAILED",
                        reason="package_hash_mismatch",
                        detail="manifest %s != wheel %s" %
                        (entry["sha256"][:16], wc["wheel_sha256"][:16]),
                        package_manifest_sha256=manifest_sha)
            except (OSError, ValueError):
                manifest_sha = ""
    if manifest_sha:
        job.save(package_manifest_sha256=manifest_sha)

    # --- EXISTING_INSTALL_CHECK ---------------------------------------
    job.stage("EXISTING_INSTALL_CHECK")
    pre = pkg_integrity.inspect_installation(
        dist, site_roots=site_roots)
    job.save(existing_state=pre["state"],
             previous_version=pre.get("version") or "",
             missing_files=pre.get("missing_files") or [],
             missing_console_scripts=
             pre.get("missing_console_scripts") or [],
             orphan_dirs=pre.get("orphan_dirs") or [])

    # --- CLEAN_REMOVING (reprovision) ---------------------------------
    # Remove-then-reinstall: the operator asked for a clean node —
    # service stopped, package uninstalled, runtime state purged
    # (agent_id + /etc/cops-agent survive).  Runs on the first pass or
    # a resume from BEFORE this stage — a later resume must not purge
    # state the fresh install already wrote.  ``resume_at`` is the prior
    # record's stage value; "QUEUED" (the pre-run marker) and any
    # non-stage value count as "before", not "past".
    if clean and dist == "cops-agent" and \
            resume_at not in STAGES[STAGES.index("CLEAN_REMOVING"):]:
        job.stage("CLEAN_REMOVING")
        svc = _SERVICE_FOR.get(dist, "")
        if svc and not skip_restart:
            runner(["systemctl", "stop", svc], timeout=60)
        rc, out = runner([sys.executable, "-m", "pip", "uninstall",
                          "-y", dist], timeout=300, env=env)
        job.step("pip uninstall rc=%d %.200s" % (rc, out or ""))
        purged = _purge_state(state_dir)
        job.save(clean_purged=purged)
        job.step("state purged: %s" % (",".join(purged) or "empty"))
        # The tree is now absent/partial by definition — re-inspect and
        # force the install path (never ALREADY_CURRENT on a clean job).
        pre = pkg_integrity.inspect_installation(
            dist, site_roots=site_roots)
        job.save(existing_state=pre["state"])

    # ALREADY_CURRENT (Part J): installed == desired AND integrity
    # healthy — pip is NEVER invoked.  A same-version --upgrade makes
    # pip uninstall the existing distribution first, which is exactly
    # what kills node298t/300t/302t-class nodes (missing console script
    # -> uninstall dies mid-flight).  Detection + reconciliation below
    # still run.  A clean/reprofile job always reinstalls.
    already_current = (
        not clean and not profile and
        pre["state"] == "healthy" and bool(desired_version) and
        _norm_ver(pre.get("version")) == _norm_ver(desired_version))
    if already_current:
        job.stage("ALREADY_CURRENT", repair_mode="none",
                  detail="installed %s == desired %s (healthy) — "
                         "no package uninstall/install" %
                         (pre.get("version") or desired_version,
                          desired_version))

    # --- INSTALLING / REPAIRING ----------------------------------------
    repair = pre["state"] in ("degraded", "corrupt")
    backup_root = ""
    if not repair and not already_current:
        job.stage("INSTALLING", repair_mode="clean" if clean else "normal")
        # Clean jobs always --ignore-installed: after the explicit
        # uninstall, residual dist-info/RECORD markers must not let pip
        # skip a file the fresh wheel owns.
        rc, out = runner(
            [sys.executable, "-m", "pip", "install",
             "--ignore-installed" if clean else "--upgrade",
             "--no-deps", wheel], timeout=900, env=env)
        if rc != 0:
            job.step("pip install failed: %s" % out[-400:])
            # An uninstall/installed-file error on a previously-healthy
            # tree escalates to repair ONCE (G8 — never a retry loop).
            repair = True
        else:
            job.step("pip install ok")
    if repair:
        job.stage("REPAIRING", repair_mode="repair",
                  reason_detail="installed_package_corrupt"
                  if pre["state"] != "healthy" else "pip_install_failed")
        svc = _SERVICE_FOR.get(dist, "")
        if svc and not skip_restart:
            runner(["systemctl", "stop", svc], timeout=60)
        try:
            backup_root = pkg_integrity.backup_installation(
                pre, os.path.join(backup, "pre"))
        except OSError as e:
            job.step("backup failed — repair continues without "
                     "rollback material: %s" % e)
            backup_root = ""
        if pre.get("orphan_paths"):
            moved = pkg_integrity.quarantine_remnants(
                pre["orphan_paths"], quarantine)
            job.step("quarantined %d remnants" % len(moved))
            job.save(quarantined=[os.path.basename(m)
                                  for m in moved])
        rc, out = runner(
            [sys.executable, "-m", "pip", "install",
             "--ignore-installed", "--no-deps", "--no-index",
             wheel], timeout=900, env=env)
        if rc != 0:
            job.step("repair pip failed: %s" % out[-400:])
            if backup_root:
                try:
                    pkg_integrity.restore_backup(backup_root, pre)
                except OSError as e:
                    job.step("rollback restore failed: %s" % e)
            return job.save(state="failed", stage="FAILED",
                            reason="repair_failed",
                            detail=out[-300:])

    # --- IMPORT_VERIFYING ----------------------------------------------
    # Skipped on ALREADY_CURRENT — nothing was installed; the healthy
    # verdict already covers files, imports, and console entry points.
    post = pre
    if not already_current:
        job.stage("IMPORT_VERIFYING")
        mods = ("cops_agent", "cops_agent.scheduler",
                "cops_agent.server") \
            if dist == "cops-agent" else (pkg_name,)
        bad = []
        for mod in mods:
            rc, out = runner([sys.executable, "-c", "import %s" % mod],
                             timeout=60)
            if rc != 0:
                bad.append(mod)
        post = pkg_integrity.inspect_installation(
            dist, site_roots=site_roots)
        ver_ok = _norm_ver(post.get("version")) == \
            _norm_ver(desired_version) or not desired_version
        integrity_ok = post["state"] == "healthy" and \
            pkg_integrity.installed_files_ok(post)
        if bad or not integrity_ok or not ver_ok:
            # Rollback ONLY when the backup itself verifies healthy
            # (A8 — never restore corruption and call it success).
            rolled = False
            if backup_root:
                try:
                    pkg_integrity.restore_backup(backup_root, pre)
                    chk = pkg_integrity.inspect_installation(
                        dist, site_roots=site_roots, import_check=False)
                    rolled = chk["state"] == "healthy"
                except OSError as e:
                    job.step("rollback restore failed: %s" % e)
            return job.save(
                state="failed",
                stage="ROLLED_BACK" if rolled else "FAILED",
                reason=("repair_failed" if (repair and not rolled)
                        else "import_verify_failed"),
                rolled_back=rolled,
                detail=("imports failed: %s; integrity=%s version=%s" %
                        (",".join(bad), post["state"],
                         post.get("version")))[:300])

    # --- DISTINFO_RECONCILING (A6) -------------------------------------
    job.stage("DISTINFO_RECONCILING")
    stale_di = [p for p in (post.get("extra_dist_infos") or [])
                if os.path.isdir(p)]
    if stale_di:
        moved = pkg_integrity.retire_dist_infos(stale_di, quarantine)
        if moved:
            job.step("retired %d old dist-infos" % len(moved))

    # --- PROFILE_APPLYING ------------------------------------------------
    # An operator profile assignment lands as `setup <profile>` on the
    # FRESH install — the same lock-the-role write the legacy set-profile
    # path ran, now guaranteed to configure a clean package+state.
    # `auto` is a valid target: it clears the lock and re-opens
    # detection.
    if profile and dist == "cops-agent":
        job.stage("PROFILE_APPLYING")
        rc, out = runner([_agent_bin(), "setup", profile], timeout=300)
        job.step("setup %s rc=%d" % (profile, rc))
        if rc != 0:
            return job.save(state="failed", stage="FAILED",
                            reason="profile_apply_failed",
                            detail=(out or "")[-300:])

    # --- RESTARTING / SERVICE_VERIFYING ---------------------------------
    svc = _SERVICE_FOR.get(dist, "")
    if svc and not skip_restart:
        # ALREADY_CURRENT restarts only when the service is actually
        # down — a healthy same-version node is not bounced.  Clean and
        # profile jobs always restart (the service was stopped for
        # removal, or the config was rewritten by setup).
        need_restart = not already_current or clean or bool(profile)
        if already_current:
            rc, _o = runner(["systemctl", "is-active", "--quiet", svc],
                            timeout=30)
            need_restart = rc != 0
        if need_restart:
            job.stage("RESTARTING")
            runner(["systemctl", "restart", svc], timeout=120)
            job.stage("SERVICE_VERIFYING")
            alive = False
            for i in range(12):
                time.sleep(5)
                rc, _o = runner(["systemctl", "is-active", "--quiet",
                                 svc], timeout=30)
                if rc == 0:
                    alive = True
                    break
                if i == 6:
                    job.step("service still starting; retrying restart")
                    runner(["systemctl", "restart", svc], timeout=120)
            if not alive:
                return job.save(state="failed", stage="FAILED",
                                reason="service_restart_failed",
                                detail="%s did not recover" % svc)

    # --- PROFILE_STATE_RESET / DETECTING / RECONCILING (Part J) --------
    if dist == "cops-agent":
        job.stage("PROFILE_STATE_RESET")
        reset = _profile_state_reset(state_dir, config_path,
                                     site_roots=site_roots)
        job.save(profile_state_reset=bool(reset.get("reset")),
                 profile_reset_reason=reset.get("reason") or "",
                 profile_old=(reset.get("effective") or
                              reset.get("detected") or ""))
        job.step("profile state reset: %s" % (reset.get("reason") or "?"))

        job.stage("PROFILE_RECONCILING")
        rc, out = runner([_agent_bin(), "profile-reconcile"],
                         timeout=120)
        try:
            rep = json.loads(out[out.index("{"):]) if "{" in out else {}
        except (ValueError, KeyError):
            rep = {}
        effective = rep.get("effective_profile") or \
            rep.get("profile") or ""
        previous = rep.get("previous_profile") or ""
        if not effective:
            return job.save(
                state="failed", stage="FAILED",
                reason="profile_reconciliation_failed",
                detail="agent resolved no effective profile")
        job.save(profile_effective=effective,
                 profile_mode=rep.get("profile_mode") or "",
                 profile_previous=previous,
                 profile_new=effective,
                 profile_source=rep.get("profile_source") or "")
        job.step("profile: effective=%s configured=%s source=%s" %
                 (effective or "?",
                  rep.get("configured_profile") or "?",
                  rep.get("profile_source") or "?"))

    # --- HEARTBEAT_WAITING ----------------------------------------------
    if dist == "cops-agent" and not skip_heartbeat:
        job.stage("HEARTBEAT_WAITING")
        rc, out = runner([_agent_bin(), "heartbeat"], timeout=60)
        if rc != 0:
            job.step("heartbeat-once unavailable/failed — "
                     "agent will report on its cadence")

    job.stage("COMPLETED", state="success", rc=0, detail="done")
    return job.load()


def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser(prog="cops_updater.stager")
    ap.add_argument("request_id")
    ap.add_argument("package")
    ap.add_argument("desired_version")
    ap.add_argument("server")
    ap.add_argument("--repo-key", default="")
    ap.add_argument("--jobs-dir", default=JOBS_DIR)
    ap.add_argument("--profile", default="",
                    help="lock this profile via `setup` after install")
    ap.add_argument("--clean", action="store_true",
                    help="uninstall + purge runtime state first "
                         "(agent_id survives)")
    args = ap.parse_args(argv)
    rec = run_staged(args.request_id, args.package,
                     args.desired_version, args.server,
                     jobs_dir=args.jobs_dir, repo_key=args.repo_key,
                     clean=args.clean, profile=args.profile)
    print(json.dumps(rec, indent=2, sort_keys=True))
    return 0 if rec.get("state") == "success" else 1


if __name__ == "__main__":
    sys.exit(main())

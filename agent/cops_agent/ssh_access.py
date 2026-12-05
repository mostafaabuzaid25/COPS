"""SSH certificate exchange — the COPS-signed SSH access lane.

Bidirectional trust, mirroring the mTLS enrollment pattern:

  * management -> node: the heartbeat reply's ``ssh.user_ca`` public key
    installs as a ``TrustedUserCAKeys`` anchor, so the management host
    authenticates to sshd with certificates signed by the COPS SSH *user*
    CA instead of per-node operator key distribution.
  * node -> management: the agent reports its ssh host PUBLIC keys; the
    management side signs them with the COPS SSH *host* CA and returns
    ``HostCertificate`` material, so ssh clients verify node identity
    through the CA rather than per-host known_hosts pinning.

Transport: both directions ride the CA/mTLS-verified heartbeat — the
agent sends an ``ssh_access`` request block (host pubkeys + the serial
of the material it last applied) and the reply carries the material to
install.  A plaintext enrollment-pending beat must never push sshd
configuration: the apply path is gated on ``cfg.has_mtls()``, the same
gate the edge-advertisement converger uses.

Honest degrade: a node with no sshd, no host keys, or an unverifiable
reply applies nothing and keeps reporting its request — enrollment and
heartbeats are never blocked on SSH access.
"""

import fcntl
import glob
import hashlib
import json
import os
import re
import stat
import sys
import tempfile

from .util import have, now_iso, read_text, run

STATE_FILE = "ssh_access.json"
LOCK_FILE = "ssh_access.lock"

SSH_DIR = "/etc/ssh"
SSHD_CONFIG = "/etc/ssh/sshd_config"
DROPIN_DIR = "/etc/ssh/sshd_config.d"
DROPIN_NAME = "60-cops-access.conf"
# Agent-owned directory for the trusted user-CA anchor and signed host
# certificates — kept out of /etc/ssh itself so the lane's material is
# trivially distinguishable from operator-owned configuration.
AGENT_SSH_DIR = "/etc/cops-agent/ssh"
USER_CA_NAME = "user_ca.pub"

MARK_BEGIN = "# >>> cops-agent ssh-access"
MARK_END = "# <<< cops-agent ssh-access"

_PUBKEY_TYPES = (
    "ssh-ed25519", "ssh-rsa",
    "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
    "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com",
)
_PUBKEY_RE = re.compile(r"^(%s)\s+(AAAA[0-9A-Za-z+/=_-]+)\s*(\S.*)?$"
                        % "|".join(re.escape(t) for t in _PUBKEY_TYPES))
_CERT_RE = re.compile(
    r"^([a-z0-9-]+-cert-v01@openssh\.com)\s+(AAAA[0-9A-Za-z+/=_-]+)"
    r"\s*(\S.*)?$")
_HOSTKEY_FILE_RE = re.compile(r"^ssh_host_[A-Za-z0-9_]+_key\.pub$")
_SERIAL_RE = re.compile(r"^[0-9a-f]{16,64}$")


def _state_path(cfg):
    d = getattr(cfg, "state_dir", None) or "/var/lib/cops-agent"
    return os.path.join(d, STATE_FILE)


def _read_state(cfg):
    try:
        with open(_state_path(cfg), "r", encoding="utf-8") as fh:
            rec = json.load(fh)
        return rec if isinstance(rec, dict) else {}
    except Exception:
        return {}


def _write_state(cfg, rec):
    path = _state_path(cfg)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(rec, fh)
    os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR)
    os.replace(tmp, path)


def host_public_keys(ssh_dir=SSH_DIR):
    """The node's ssh host PUBLIC keys as request entries — private key
    material is never opened, same contract as the identity collector's
    fingerprint report."""
    keys = []
    for pub in sorted(glob.glob(os.path.join(ssh_dir, "ssh_host_*_key.pub"))):
        line = read_text(pub).splitlines()
        if not line:
            continue
        m = _PUBKEY_RE.match(line[0].strip())
        if not m:
            continue
        keys.append({"file": os.path.basename(pub), "type": m.group(1),
                     "key": "%s %s" % (m.group(1), m.group(2))})
    return keys


def _cert_name(key_file):
    """OpenSSH host-cert naming: ssh_host_ed25519_key.pub ->
    ssh_host_ed25519_key-cert.pub."""
    return re.sub(r"\.pub$", "", key_file) + "-cert.pub"


def applied_serial(cfg):
    """Serial of the material currently in force, "" when none is.

    Self-healing: the serial is reported only while every file the apply
    recorded still exists — a node whose COPS drop-in/certs were removed
    falls back to "" so the next reply re-delivers the material."""
    rec = _read_state(cfg)
    serial = str(rec.get("applied_serial") or "")
    if not serial:
        return ""
    files = rec.get("files") or []
    for path in files:
        if not os.path.isfile(path):
            return ""
    return serial


def request(cfg):
    """The ``ssh_access`` heartbeat request block, or None when this node
    has no sshd/host keys (SSH access is impossible — reports honestly by
    absence, matching the bmc_account lane's degrade)."""
    if not (have("sshd") or os.path.isfile(SSHD_CONFIG)):
        return None
    keys = host_public_keys(SSH_DIR)
    if not keys:
        return None
    # The apply outcome rides the request so management can see failures
    # it otherwise could not (silent-by-design apply — a bad sshd config
    # is rolled back, not reported by crashing the beat).
    st = _read_state(cfg)
    out = {"applied_serial": applied_serial(cfg),
           "host_keys": keys}
    if st.get("result") or st.get("error"):
        out["apply_result"] = str(st.get("result") or "")[:64]
        out["apply_error"] = str(st.get("error") or "")[:200]
    return out


def _validate_material(ssh):
    """Structural validation of a reply's ssh block.  Returns
    (user_ca_line, certs{key_file: cert_line}, serial) or None."""
    if not isinstance(ssh, dict):
        return None
    serial = str(ssh.get("serial") or "")
    if not _SERIAL_RE.match(serial):
        return None
    m = _PUBKEY_RE.match(str(ssh.get("user_ca") or "").strip())
    if not m:
        return None
    user_ca = "%s %s" % (m.group(1), m.group(2))
    certs = {}
    for k, v in (ssh.get("host_certificates") or {}).items():
        if not _HOSTKEY_FILE_RE.match(str(k)):
            return None
        cm = _CERT_RE.match(str(v or "").strip())
        if not cm:
            return None
        certs[str(k)] = "%s %s" % (cm.group(1), cm.group(2))
    return user_ca, certs, serial


def _write_file(path, body, mode):
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".cops-", dir=d or None)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(body)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _config_block(user_ca_path, cert_paths):
    lines = [MARK_BEGIN,
             "# Managed by cops-agent — COPS SSH access lane; do not edit.",
             "TrustedUserCAKeys %s" % user_ca_path]
    for cp in cert_paths:
        lines.append("HostCertificate %s" % cp)
    lines.append(MARK_END)
    return "\n".join(lines) + "\n"


def _include_covers_dropin(cfg_text):
    """True when sshd_config already Includes the drop-in directory
    from the GLOBAL section.  Include is legal inside a Match block,
    and a file read there is match-scoped — HostCertificate would be
    rejected — so an Include seen after a Match does not count."""
    for line in cfg_text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if re.match(r"(?i)^match\b", line):
            return False
        m = re.match(r"(?i)^include\s+(.+)$", line)
        if not m:
            continue
        for pat in m.group(1).split():
            pat = pat.strip().strip('"')
            if "sshd_config.d" in pat:
                return True
    return False


def _install_sshd_config(block):
    """Install the COPS config block: prefer the drop-in directory when
    sshd_config Includes it; otherwise maintain a marked managed block
    appended to sshd_config (which we own end to end between markers)."""
    cfg_text = read_text(SSHD_CONFIG)
    dropin = os.path.join(DROPIN_DIR, DROPIN_NAME)
    # Strip any prior managed block from sshd_config first — a stale
    # block plus a drop-in would double-define directives (first-match
    # wins in sshd, so the wrong entry could silently win).
    kept, skipping = [], False
    for line in cfg_text.splitlines():
        if line.strip() == MARK_BEGIN:
            skipping = True
            continue
        if line.strip() == MARK_END:
            skipping = False
            continue
        if not skipping:
            kept.append(line)
    stripped = "\n".join(kept).rstrip("\n") + "\n"
    if _include_covers_dropin(cfg_text):
        if stripped != cfg_text and cfg_text:
            _write_file(SSHD_CONFIG, stripped, 0o600)
        os.makedirs(DROPIN_DIR, exist_ok=True)
        _write_file(dropin, block, 0o644)
        return dropin
    # No Include covers the drop-in directory — the block lives inside
    # sshd_config itself between the markers, and any stale drop-in is
    # removed so it can never shadow the managed block.  Insert at the
    # END OF THE GLOBAL SECTION (before the first Match line): every
    # directive below a Match is match-scoped and global-only directives
    # like HostCertificate/TrustedUserCAKeys are rejected there.
    out, inserted = [], False
    for line in stripped.splitlines():
        if not inserted and re.match(r"(?i)^\s*match\b", line):
            out.append(block.rstrip("\n"))
            inserted = True
        out.append(line)
    if not inserted:
        out.append(block.rstrip("\n"))
    _write_file(SSHD_CONFIG, "\n".join(out) + "\n", 0o600)
    if os.path.isfile(dropin):
        try:
            os.unlink(dropin)
        except OSError:
            pass
    return SSHD_CONFIG


def _remove_sshd_material():
    """Roll back COPS sshd config after a failed validation."""
    dropin = os.path.join(DROPIN_DIR, DROPIN_NAME)
    try:
        if os.path.isfile(dropin):
            os.unlink(dropin)
    except OSError:
        pass
    cfg_text = read_text(SSHD_CONFIG)
    if MARK_BEGIN in cfg_text:
        kept, skipping = [], False
        for line in cfg_text.splitlines():
            if line.strip() == MARK_BEGIN:
                skipping = True
                continue
            if line.strip() == MARK_END:
                skipping = False
                continue
            if not skipping:
                kept.append(line)
        try:
            _write_file(SSHD_CONFIG, "\n".join(kept).rstrip("\n") + "\n",
                        0o600)
        except Exception:
            pass


def _reload_sshd():
    """Non-disruptive reload of the active sshd unit — NEVER a restart.
    Returns 'reloaded', 'skipped' (no live daemon to signal — config is
    still in place for the next start), or 'failed'."""
    if have("systemctl"):
        for unit in ("sshd.service", "ssh.service"):
            rc, out, _ = run(["systemctl", "is-active", unit], timeout=8)
            if rc == 0 and out.strip() == "active":
                rc, _, err = run(["systemctl", "reload", unit], timeout=15)
                return "reloaded" if rc == 0 else "failed"
        # Socket-activated sshd reads config per connection — no signal
        # needed; any other arrangement leaves the files for next start.
        rc, out, _ = run(["systemctl", "is-active", "sshd.socket"],
                         timeout=8)
        if rc == 0 and out.strip() == "active":
            return "skipped"
    if have("service"):
        rc, _, _ = run(["service", "sshd", "reload"], timeout=15)
        if rc == 0:
            return "reloaded"
    return "skipped"


def apply_reply(cfg, ssh):
    """Apply the heartbeat reply's ssh block.  mTLS-gated — material
    arriving on an unverified channel is ignored (a plaintext beat must
    never write sshd configuration).  Returns True when the serial's
    material is in force.  Never raises."""
    try:
        try:
            if not cfg.has_mtls():
                return False
        except Exception:
            return False
        parsed = _validate_material(ssh)
        if not parsed:
            sys.stderr.write(
                "ssh_access: reply material failed validation\n")
            return False
        user_ca, certs, serial = parsed
        if applied_serial(cfg) == serial:
            return True
        lock_path = os.path.join(os.path.dirname(_state_path(cfg)),
                                 LOCK_FILE)
        os.makedirs(os.path.dirname(lock_path), exist_ok=True)
        with open(lock_path, "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                return _apply_locked(cfg, user_ca, certs, serial)
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)
    except Exception as e:
        sys.stderr.write("ssh_access: apply failed: %s\n" % e)
        return False


def _apply_locked(cfg, user_ca, certs, serial):
    os.makedirs(AGENT_SSH_DIR, exist_ok=True)
    os.chmod(AGENT_SSH_DIR, 0o700)
    files = []
    ca_path = os.path.join(AGENT_SSH_DIR, USER_CA_NAME)
    _write_file(ca_path, user_ca + "\n", 0o644)
    files.append(ca_path)
    cert_paths = []
    for key_file, cert_line in sorted(certs.items()):
        cp = os.path.join(AGENT_SSH_DIR, _cert_name(key_file))
        _write_file(cp, cert_line + "\n", 0o644)
        files.append(cp)
        cert_paths.append(cp)
    block = _config_block(ca_path, cert_paths)
    cfg_path = _install_sshd_config(block)
    files.append(cfg_path)
    # Validate the FULL effective config (the drop-in is already in
    # place); a rejected config is rolled back so sshd is never left
    # pointing at material it cannot parse.
    rc, _out, err = run(["sshd", "-t"], timeout=15)
    if rc != 0:
        _remove_sshd_material()
        _write_state(cfg, {"applied_serial": "", "result": "config_invalid",
                           "error": (err or "").strip()[:200],
                           "attempted_at": now_iso()})
        return False
    reload_result = _reload_sshd()
    _write_state(cfg, {
        "applied_serial": serial,
        "user_ca_fp": "sha256:" + hashlib.sha256(
            user_ca.encode("utf-8")).hexdigest(),
        "files": files,
        "sshd_config": cfg_path,
        "sshd_reload": reload_result,
        "result": "applied",
        "applied_at": now_iso()})
    return True

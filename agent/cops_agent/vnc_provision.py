"""In-band BMC VNC provisioning for the VNC console lane.

Companion to ``bmc_provision``: once the dedicated ``cops`` IPMI account
exists, the agent enables the BMC's own VNC server with a per-node
random password via a LOCAL provisioning tool — never network IPMI:

  * ``racadm`` (Dell iDRAC): ``iDRAC.VNCServer.*`` on iDRAC9-style
    firmware, ``cfgVncServer*`` on legacy generations.  The password
    travels inside a 0600 ``racadm -f`` command file — never on argv.
  * In-band IPMI cannot configure VNC: the IPMI 2.0 spec defines no
    VNC/KVM settings, and vendor OEM extensions are non-portable — a
    node without a racadm-capable iDRAC records an honest ``unsupported``
    reason rather than fabricating success.

The generated VNC password rides the same mTLS heartbeat inside the
``bmc_account`` record's ``vnc`` block — the management side stores it
on the node's credential record, where ``cops_oob_vnc_lookup`` resolves
it for the VNC console launcher.  Never raises: enrollment and service
start must not fail on VNC provisioning.
"""

import fcntl
import os
import secrets
import stat
import tempfile

from . import bmc_provision
from .util import have, now_iso, run

# iDRAC VNC passwords are capped at 8 chars by the firmware — the RFB
# protocol itself truncates longer secrets.
PASSWORD_LEN = 8
DEFAULT_PORT = 5901

_RACADM_CANDIDATES = (
    "/opt/dell/srvadmin/sbin/racadm",
    "/opt/dell/srvadmin/bin/racadm",
    "/opt/dell/srvadmin/iDRAC/racadm",
)


def _racadm():
    """Local racadm binary — PATH first, then the srvadmin layout."""
    if have("racadm"):
        return "racadm"
    for path in _RACADM_CANDIDATES:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def _get_group(provider):
    """{key: value} for the BMC's VNC group, or None."""
    if provider == "idrac9":
        rc, out, _ = run([_racadm(), "get", "iDRAC.VNCServer"], timeout=20)
    else:
        rc, out, _ = run([_racadm(), "getconfig", "-g", "cfgVncServer"],
                         timeout=20)
    if rc != 0:
        return None
    rec = {}
    for line in out.splitlines():
        line = line.strip()
        if "=" in line:
            k, v = line.split("=", 1)
            rec[k.strip()] = v.strip()
    return rec


def _provider():
    """'idrac9' | 'idrac_legacy' | None — the local provisioning tool
    that answers for this node's BMC, if any."""
    rac = _racadm()
    if not rac:
        return None
    rc, out, _ = run([rac, "get", "iDRAC.VNCServer.Enable"], timeout=15)
    if rc == 0 and "=" in out:
        return "idrac9"
    rc, out, _ = run([rac, "getconfig", "-g", "cfgVncServer"], timeout=15)
    if rc == 0:
        return "idrac_legacy"
    return None


def _apply(lines):
    """Commit commands through a 0600 ``racadm -f`` file — the password
    never appears on argv (``/proc/*/cmdline``), matching the
    ipmi-config commit-file convention in bmc_provision."""
    rac = _racadm()
    fd, path = tempfile.mkstemp(prefix="cops-vnc-", dir="/run"
                                if os.path.isdir("/run") else None)
    try:
        os.fchmod(fd, stat.S_IRUSR | stat.S_IWUSR)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")
        rc, _out, _err = run([rac, "-f", path], timeout=30)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    return rc == 0


def _set_lines(provider, port, password):
    if provider == "idrac9":
        return ["set iDRAC.VNCServer.Enable Enabled",
                "set iDRAC.VNCServer.Port %d" % port,
                "set iDRAC.VNCServer.Password %s" % password]
    return ["config -g cfgVncServer -o cfgVncServerEnable 1",
            "config -g cfgVncServer -o cfgVncServerPort %d" % port,
            "config -g cfgVncServer -o cfgVncServerPassword %s"
            % password]


def _enabled(group, provider):
    if provider == "idrac9":
        return group.get("iDRAC.VNCServer.Enable", "").lower() \
            in ("enabled", "1", "yes", "true")
    return group.get("cfgVncServerEnable", "") == "1"


def _current_port(group, provider):
    key = "iDRAC.VNCServer.Port" if provider == "idrac9" \
        else "cfgVncServerPort"
    try:
        p = int(str(group.get(key) or ""))
        return p if 1 <= p <= 65535 else None
    except (TypeError, ValueError):
        return None


def provision_vnc(cfg, _locked=False):
    """Provision BMC VNC and merge the result into the bmc_account state
    record's ``vnc`` block.  Standalone callers take the shared
    provision lock; ``bmc_provision`` calls ``_locked=True`` while it
    already holds the lock.  Returns the vnc block or None."""
    if _locked:
        return _provision_vnc_locked(cfg)
    try:
        lock_path = os.path.join(os.path.dirname(
            bmc_provision._state_path(cfg)), bmc_provision.LOCK_FILE)
        os.makedirs(os.path.dirname(lock_path), exist_ok=True)
        with open(lock_path, "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                return _provision_vnc_locked(cfg)
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)
    except Exception:
        return None


def _record_vnc(cfg, vnc):
    """Merge ``vnc`` into the account state record atomically and refresh
    account_id so the credential-bound ack covers the VNC secret too.
    Any changed vnc block re-arms send-until-acked — an already-reported
    record must re-send so the management store sees the VNC outcome
    (credential or honest disabled-reason), never a stranded local
    secret."""
    path = bmc_provision._state_path(cfg)
    try:
        import json
        with open(path, "r", encoding="utf-8") as fh:
            rec = json.load(fh)
    except Exception:
        return None
    # VNC is a companion to a committed IPMI account — a failure record
    # (reason-coded, credential-less) has no account to attach to.
    if not (rec.get("username") and rec.get("password")):
        return None
    if rec.get("vnc") == vnc:
        return rec.get("vnc")
    rec["vnc"] = vnc
    rec["account_id"] = bmc_provision._account_id(rec)
    rec["reported"] = False
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(rec, fh)
    os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR)
    os.replace(tmp, path)
    return rec.get("vnc")


def _provision_vnc_locked(cfg):
    try:
        provider = _provider()
        if provider is None:
            rac = _racadm()
            reason = "vnc_no_provisioning_tool" if not rac \
                else "vnc_no_provider"
            return _record_vnc(cfg, {"enabled": False, "reason": reason,
                                     "attempted_at": now_iso()})
        group = _get_group(provider) or {}
        # An already-configured port is preserved; absent/invalid gets
        # the documented default.
        port = _current_port(group, provider) or DEFAULT_PORT
        password = secrets.token_hex(PASSWORD_LEN // 2)
        if not _apply(_set_lines(provider, port, password)):
            return _record_vnc(cfg, {"enabled": False,
                                     "reason": "vnc_provision_failed",
                                     "provider": provider,
                                     "attempted_at": now_iso()})
        check = _get_group(provider) or {}
        if not _enabled(check, provider) or \
                _current_port(check, provider) != port:
            return _record_vnc(cfg, {"enabled": False,
                                     "reason": "vnc_verify_failed",
                                     "provider": provider,
                                     "attempted_at": now_iso()})
        return _record_vnc(cfg, {"enabled": True, "port": port,
                                 "password": password,
                                 "provider": provider,
                                 "provisioned_at": now_iso()})
    except Exception:
        return None


def needs_vnc(cfg):
    """True when an account record exists but carries no ``vnc`` block —
    the service-start gate's companion to bmc_provision.has_account().
    A recorded failure block counts as provisioned-attempted: nodes
    without a VNC-capable BMC don't retry every start."""
    try:
        import json
        with open(bmc_provision._state_path(cfg), "r",
                  encoding="utf-8") as fh:
            rec = json.load(fh)
        return bool(rec.get("username") and rec.get("password")
                    and "vnc" not in rec)
    except Exception:
        return False

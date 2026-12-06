"""In-band BMC account provisioning for the COPS OOB credential lane.

Runs once per agent install/update (best-effort, never fatal): creates or
refreshes a dedicated ``cops`` BMC user with administrator privilege on
the node's LAN channel, using ONLY the local in-band IPMI driver
(``ipmi-config`` or ``ipmitool`` over ``/dev/ipmi*``) — no network IPMI,
no shared credential profile.

The generated per-node password is reported to management inside the
agent's mTLS-bound heartbeat as ``bmc_account`` (send-until-acked — the
reply's ``bmc_account_stored`` flag flips the record's ``reported``
state, so the secret leaves the beat once management has it and returns
only if the store loses it).  The management side stores it in the
root-only BMC credential store and the OOB FreeIPMI lane
(ipmipower/ipmi-sensors/ipmi-sel/ipmiconsole) then authenticates with
the node's own account.  Password rotation happens on every
re-provision (install or update).

Honest degrade: a node without a usable local IPMI driver or a
working in-band path still reports — the state file records the
failure with a machine-readable reason (``no_inband_device``,
``enumerate_failed``, ``no_user_slot``, ``commit_failed``;
``ipmi_config_missing`` was retired when the raw device lane landed —
no userspace tools no longer blocks provisioning on a driver-loaded
node) and the heartbeat carries it as ``bmc_provision``
status, so management can distinguish "unsupported/failed — fix this"
from "not yet attempted".  ``no_user_slot`` fires only when a user
table was actually enumerated and every slot holds a live account —
a rejected commit reports ``commit_failed``, a table that cannot be
read at all reports ``enumerate_failed``.  Reusable slots include the
existing ``cops`` account, empty/placeholder-named slots, and named
stubs that are disabled with NO ACCESS privilege (cannot authenticate
over LAN — reclaiming one takes nothing from the operator).

Fallback ladder: the kernel modules are modprobed before declaring
``no_inband_device``; when ``ipmi-config`` is absent or its commit is
rejected (non-Dell firmwares refuse the bundled User<slot>:Password
key as "Invalid/Unsupported Config"), the same account is committed
via ``ipmitool`` (password on argv with the ``16`` byte selector).
When neither tool exists the raw kernel device lane (``ipmi_kcs`` —
the ``/dev/ipmi*`` ioctl interface) drives the identical command
sequence, so ``ipmi_config_missing`` is no longer terminal on a node
whose driver is loaded.  Failure records carry no credential, so a
later service restart retries transient causes (e.g. the IPMI driver
loading late); the OOB lane stays ``credential_missing`` for that node
until a commit lands.
"""

import fcntl
import glob
import hashlib
import json
import os
import re
import secrets
import stat
import tempfile

from .util import have, now_iso, run

STATE_FILE = "bmc_account.json"
LOCK_FILE = "bmc_provision.lock"
ACCOUNT_NAME = "cops"
LAN_CHANNEL = "1"
USER_SLOTS = range(2, 17)

# Keys committed inside a 0600 config file (never argv — the password
# must not appear in /proc/*/cmdline, matching the OOB adapter's
# per-execution 0600 freeipmi.conf convention).  Keys a BMC rejects are
# tolerated individually; the post-commit checkout verifies the account
# landed before it is reported.
COMMIT_KEYS = (
    "Username", "Password", "Enable_User", "Lan_Enable_IPMI_Msgs",
    "Lan_Enable_Link_Auth", "Lan_Privilege_Limit", "SOL_Payload_Access",
)


def _state_path(cfg):
    d = getattr(cfg, "state_dir", None) or "/var/lib/cops-agent"
    return os.path.join(d, STATE_FILE)


def _checkout_user(slot):
    """Return {key: value} for a User<N> section on the LAN channel."""
    rc, out, err = run(
        ["ipmi-config", "--checkout", "--section=User%d" % slot,
         "--lan-channel-number=%s" % LAN_CHANNEL],
        timeout=15)
    if rc != 0:
        return None
    rec = {}
    for line in out.splitlines():
        line = line.strip()
        if line.startswith("Section") or line.startswith("EndSection"):
            continue
        m = re.match(r"^([A-Za-z_]+)\s+(.*)$", line)
        if m:
            rec[m.group(1)] = m.group(2).strip()
    return rec


def _slot_reusable(rec):
    """A slot is reusable when its name is empty or a firmware
    placeholder (``(Empty User)`` etc.) — or when it is a named stub
    that cannot authenticate anything: disabled AND carrying NO ACCESS
    channel privilege.  Repurposing an inert stub takes nothing from the
    operator; a disabled account that still holds a privilege stays
    operator property."""
    name = (rec.get("Username") or "").strip()
    if not name or name.startswith("("):
        return True
    priv = (rec.get("Lan_Privilege_Limit") or "").strip().lower()
    enabled = (rec.get("Enable_User") or "").strip().lower()
    return enabled in ("no", "false", "0") and priv == "no access"


def _find_slot():
    """(slot, rec, table) — the existing ``cops`` account, else the
    first reusable slot (see ``_slot_reusable``).  ``table`` maps
    slot→checkout (None when a section could not be read) so callers
    can distinguish "enumerated and genuinely full" from "could not
    enumerate at all".  User1 is the factory/root slot — never
    touched."""
    table = {}
    for slot in USER_SLOTS:
        table[slot] = _checkout_user(slot)
    for slot in USER_SLOTS:
        rec = table.get(slot)
        # Case-fold: firmware echoes vary (cops/COPS) — a case-sensitive
        # match would mint a duplicate account in a second slot.
        if rec is not None and \
                rec.get("Username", "").lower() == ACCOUNT_NAME:
            return slot, rec, table
    for slot in USER_SLOTS:
        rec = table.get(slot)
        if rec is not None and _slot_reusable(rec):
            return slot, rec, table
    return None, None, table


def _commit_file(lines):
    """Stage lines to a 0600 config file (password never on argv),
    commit it, unlink it.  Returns (rc, stderr text).  Stages in /run
    (volatile tmpfs — the plaintext commit file never touches a
    persistent disk).  Nodes do ship with /run read-only or unwritable
    (production-verified: EROFS on compt360); fall back to the system
    temp — the file is 0600 root-only, exists only for the commit
    duration, and the account password already persists in the
    root-only state file, so the fallback exposes nothing new.  When
    both fail the OSError propagates into the provision_error detail,
    which is the honest outcome."""
    try:
        fd, path = tempfile.mkstemp(prefix="cops-bmcconf-", dir="/run" if
                                    os.path.isdir("/run") else None)
    except OSError:
        fd, path = tempfile.mkstemp(prefix="cops-bmcconf-", dir=None)
    try:
        os.fchmod(fd, stat.S_IRUSR | stat.S_IWUSR)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")
        rc, _out, err = run(
            ["ipmi-config", "--commit", "--filename=%s" % path,
             "--lan-channel-number=%s" % LAN_CHANNEL], timeout=20)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    return rc, err or ""


def _scrub(err, password, cap=90):
    tail = " ".join((err or "").split())[:cap]
    if password:
        tail = tail.replace(password, "***")
    return tail


def _verify(slot, password):
    """(True, "") when the post-commit checkout shows Username and
    Enable_User=Yes — and, on BMCs that echo Password back, the
    committed password; otherwise (False, detail) naming the failing
    verify key."""
    rec = _checkout_user(slot)
    if not rec or rec.get("Username") != ACCOUNT_NAME:
        return False, "post-commit checkout shows no cops user"
    if rec.get("Enable_User", "").lower() not in ("yes", "true", "1"):
        return False, "post-commit Enable_User not Yes"
    # Privilege echo: when the firmware reports it, it must be
    # Administrator — a committed-but-Operator user would authenticate
    # yet fail every OOB action as insufficient_privilege while the UI
    # reads "configured".  An absent/blank key is tolerated (firmwares
    # that omit it still honored the commit).
    priv = (rec.get("Lan_Privilege_Limit") or "").strip()
    if priv and priv.lower() != "administrator":
        return False, "privilege echo %s not Administrator" % priv
    # Password echo: many firmwares blank or mask it ("", "*****") in
    # checkouts — only a different PLAINTEXT echo is a real failure.
    # Rejecting masked echoes would loop: the commit landed but provision
    # reports None, no state file is written, and every service start
    # rotates a never-reported password.
    echoed = (rec.get("Password") or "").strip()
    if echoed and echoed.strip("*") and echoed != password:
        return False, "password echo mismatch"
    return True, ""


# -- ipmitool fallback lane -------------------------------------------------
# Some firmwares (Supermicro/AMI observed on rds*/sdle* nodes) reject
# ipmi-config's bundled Password commit as "Invalid/Unsupported Config";
# ipmitool's per-key sequence commits on them.  The password rides argv
# with the explicit ``16`` byte-size selector — see _commit_ipmitool.


def _ipmitool_users():
    """Parse `ipmitool user list` — {slot: {name, ipmi, priv, enabled}}.
    Rows run `ID  Name  Callin  Link Auth  IPMI Msg  Channel Priv Limit`
    split on 2+ spaces; an empty name leaves 5 columns (name elided)."""
    rc, out, _err = run(["ipmitool", "user", "list", LAN_CHANNEL],
                        timeout=15)
    if rc != 0:
        return None
    users = {}
    for line in out.splitlines():
        parts = re.split(r"\s{2,}", line.strip())
        if not parts or not re.match(r"^\d+$", parts[0]):
            continue
        slot = int(parts[0])
        if len(parts) >= 6:
            _id, name, callin, link, ipmi, priv = parts[:6]
        elif len(parts) == 5:
            name, callin, link, ipmi, priv = "", *parts[1:5]
        else:
            continue
        users[slot] = {
            "name": name.strip(),
            "ipmi": ipmi.strip().lower() == "true",
            "priv": priv.strip(),
            "callin": callin.strip().lower() == "true",
        }
    return users


def _slot_reusable_ipmitool(rec):
    """ipmitool-lane equivalent of ``_slot_reusable``: empty or
    placeholder name, or a named stub that cannot authenticate — NO
    ACCESS channel privilege with IPMI messaging off.  The user list
    exposes no enabled flag; ``ipmi`` is the closest read."""
    name = (rec.get("name") or "").strip()
    if not name or name.startswith("("):
        return True
    priv = (rec.get("priv") or "").strip().lower()
    return priv == "no access" and not rec.get("ipmi")


def _find_slot_ipmitool(users):
    """Existing cops account, else first reusable slot in 2-16 —
    same contract as the ipmi-config path.  User1 (factory/root) and
    accounts holding any privilege are never repurposed."""
    for slot in USER_SLOTS:
        rec = users.get(slot)
        if rec and rec["name"].lower() == ACCOUNT_NAME:
            return slot
    for slot in USER_SLOTS:
        rec = users.get(slot)
        if rec is None or _slot_reusable_ipmitool(rec):
            return slot
    return None


def _ipmitool_cmds(cmds):
    """Run an ipmitool command sequence; return (rc, stderr) of the
    first failure or (0, "") when all succeed."""
    for cmd in cmds:
        rc, _out, err = run(cmd, timeout=15)
        if rc != 0:
            return rc, err or ""
    return 0, ""


def _commit_ipmitool(slot, password):
    """Commit + verify via ipmitool.  The password rides argv with the
    explicit ``16`` byte-size selector: the interactive/stdin form
    defaults to the 20-byte IPMI 2.0 packet, which firmwares enforcing
    the 16-byte IPMI 1.5 field reject with ``Request data field length
    limit exceeded`` (fleet-verified on the Supermicro rds* units — the
    same boundary that rejects ipmi-config's Password key as
    ``Invalid/Unsupported Config``).  argv exposure is bounded: the
    credential is node-local, generated per-node, and readable only by
    the root user who can already read the 0600 state record."""
    setpw = run(["ipmitool", "user", "set", "password", str(slot),
                 password, "16"], timeout=15)
    if setpw[0] != 0:
        return False, "ipmitool set password rc=%d %s" % (
            setpw[0], _scrub(setpw[2], password, cap=60))
    rc, err = _ipmitool_cmds([
        ["ipmitool", "user", "set", "name", str(slot), ACCOUNT_NAME],
        ["ipmitool", "channel", "setaccess", LAN_CHANNEL, str(slot),
         "callin=on", "ipmi=on", "link=on", "privilege=4"],
        ["ipmitool", "sol", "payload", "enable", LAN_CHANNEL, str(slot)],
        ["ipmitool", "user", "enable", str(slot)],
    ])
    if rc != 0:
        return False, "ipmitool rc=%d %s" % (
            rc, _scrub(err, password, cap=60))
    rec = (_ipmitool_users() or {}).get(slot)
    if not rec or rec["name"].lower() != ACCOUNT_NAME:
        return False, "ipmitool verify: cops user absent"
    if not rec["ipmi"]:
        return False, "ipmitool verify: ipmi msg off"
    if "admin" not in rec["priv"].lower():
        return False, "ipmitool verify: priv %s" % (rec["priv"] or "?")
    return True, ""


# -- raw kernel device (KCS) lane --------------------------------------------
# No userspace tools: /dev/ipmi* is present but both ipmi-config and
# ipmitool are absent (fleet-verified on the cradle* nodes — driver
# loaded, zero IPMI packages).  ipmi_kcs drives the same command
# sequence ipmitool emits, so slot choice, verify and failure reasons
# stay identical.


_KCS_PRIV_NAMES = {0x01: "CALLBACK", 0x02: "USER", 0x03: "OPERATOR",
                   0x04: "ADMINISTRATOR", 0x05: "OEM Proprietary",
                   0x0F: "NO ACCESS"}


def _kcs_dev():
    devs = sorted(glob.glob("/dev/ipmi*"))
    return devs[0] if devs else "/dev/ipmi0"


def _kcs_users():
    """(users|None, err) — the same {slot: {name, ipmi, priv, callin}}
    shape `ipmitool user list` parses into, built from raw Get User
    Name / Get User Access replies.  Slots whose name-read says "not
    present" (cc 0xcc) are left absent — same reusable semantics as an
    elided row in `user list`.  None means enumeration itself failed:
    no slot produced a successful read."""
    from . import ipmi_kcs
    try:
        k = ipmi_kcs.Kcs(_kcs_dev())
    except OSError as e:
        return None, "kcs open %s: %s" % (_kcs_dev(), e)
    users = {}
    read_ok = 0
    try:
        for slot in USER_SLOTS:
            try:
                name = ipmi_kcs.get_user_name(k, slot)
                access = ipmi_kcs.get_user_access(k, int(LAN_CHANNEL),
                                                  slot)
            except ipmi_kcs.KcsError as e:
                return None, "kcs enumerate slot %d: %s" % (slot, e)
            if name is None and access is None:
                continue  # BMC reports no user on this slot
            read_ok += 1
            pv = (access or {}).get("priv")
            users[slot] = {
                "name": (name or "").strip(),
                "ipmi": bool((access or {}).get("ipmi")),
                "priv": _KCS_PRIV_NAMES.get(pv, "Unknown"),
                "callin": bool((access or {}).get("callin")),
            }
    finally:
        k.close()
    if not read_ok:
        return None, "kcs: no user slot answered a read"
    return users, ""


def _commit_kcs(slot, password):
    """Commit + verify over the raw device — mirrors _commit_ipmitool's
    verb sequence (set name, set password, setaccess admin, sol
    payload, enable, re-read).  Returns (True, "") or (False, detail)."""
    from . import ipmi_kcs
    ch = int(LAN_CHANNEL)
    try:
        with ipmi_kcs.Kcs(_kcs_dev()) as k:
            # Name BEFORE password — a slot the BMC treats as "not
            # present" (empty name) rejects Set User Password cc=0xcc
            # until it holds a name (fleet-verified on cradle3215t).
            ipmi_kcs.set_user_name(k, slot, ACCOUNT_NAME)
            ipmi_kcs.set_user_password(k, slot, password)
            ipmi_kcs.set_user_access(k, ch, slot)
            ipmi_kcs.sol_payload_enable(k, ch, slot)  # best-effort
            ipmi_kcs.user_enable(k, slot)
            name = ipmi_kcs.get_user_name(k, slot)
            access = ipmi_kcs.get_user_access(k, ch, slot) or {}
            if (name or "").strip().lower() != ACCOUNT_NAME:
                return False, "kcs verify: cops user absent"
            if not access.get("enabled"):
                return False, "kcs verify: user disabled"
            if not access.get("ipmi"):
                return False, "kcs verify: ipmi msg off"
            if access.get("priv") != ipmi_kcs.PRIV_ADMIN:
                return False, "kcs verify: priv %s" % (
                    _KCS_PRIV_NAMES.get(access.get("priv"), "?"))
            # No password self-test — the TEST sub-op (0x47 op=3) is
            # unimplemented fleet-wide (cc=0xcc on AMI and Supermicro
            # alike; ipmitool never emits it).  Verify depth matches
            # the ipmitool lane: name + priv + ipmi flag.
            return True, ""
    except ipmi_kcs.KcsError as e:
        return False, "kcs: %s" % e


def _ensure_ipmi_device():
    """Best-effort load of the in-band IPMI modules before declaring
    no_inband_device — the driver is present-but-unloaded on many fleet
    images (modules ship in kernel-modules-extra; nothing loads them at
    boot until something asks)."""
    if not have("modprobe"):
        return
    run(["modprobe", "ipmi_devintf"], timeout=10)
    run(["modprobe", "ipmi_si"], timeout=10)
    run(["modprobe", "ipmi_msghandler"], timeout=10)


def _commit(slot, password):
    """Commit the account.  Returns (True, "") on verified success,
    otherwise (False, detail) naming the failing key or the ipmi-config
    stderr tail, so a commit_failed report is actionable; the password
    is scrubbed defensively even though ipmi-config never echoes file
    content."""
    section = "User%d" % slot
    values = {
        "Username": ACCOUNT_NAME,
        "Password": password,
        "Enable_User": "Yes",
        "Lan_Enable_IPMI_Msgs": "Yes",
        "Lan_Enable_Link_Auth": "Yes",
        "Lan_Privilege_Limit": "Administrator",
        "SOL_Payload_Access": "Yes",
    }
    lines = ["Section %s" % section]
    for key in COMMIT_KEYS:
        lines.append("\t%s\t\t%s" % (key, values[key]))
    lines.append("EndSection")
    rc, err = _commit_file(lines)
    err_tail = _scrub(err, password)
    # A nonzero commit rc means at least one key was rejected —
    # firmwares differ on whether a rejected key aborts the commit or
    # just skips the key, so verify before trusting anything.
    if rc != 0:
        detail = "ipmi-config rc=%d %s" % (rc, err_tail)
        if "Enable_User" not in err_tail:
            return False, detail
        # Dell iDRAC firmware rejects the Enable_User write when it
        # rides in the same commit as the password batch, yet applies
        # every other key — fleet-verified Dec 2026 on compt303, where
        # rc=1 left Username/privilege/SOL committed and only
        # Enable_User=No behind.  Fall through to the isolated enable.
        ok, vdetail = _verify(slot, password)
        if ok:
            return True, ""
        if "Enable_User" not in vdetail:
            return False, "%s; %s" % (detail, vdetail)
    else:
        ok, vdetail = _verify(slot, password)
        if ok:
            return True, ""
        if "Enable_User" not in vdetail:
            return False, vdetail
        detail = vdetail
    # Enable-only fallback — also covers firmwares that accept the file
    # (rc=0) yet leave the user disabled.  Verified over LAN and in-band:
    # the standalone enable commits cleanly where the bundled one is
    # rejected as Invalid/Unsupported Config.
    erc, eerr = _commit_file(
        ["Section %s" % section, "\tEnable_User\t\tYes", "EndSection"])
    if erc != 0:
        return False, "%s; enable-phase rc=%d %s" % (
            detail, erc, _scrub(eerr, password, cap=60))
    ok, vdetail = _verify(slot, password)
    if ok:
        return True, ""
    return False, "%s; post-enable %s" % (detail, vdetail)


def _occupant_detail(table, users):
    """slot:name listing for a genuinely-full user table — the operator
    needs to see WHAT occupies User2-16 before freeing one.  Prefers
    the ipmitool listing when both lanes ran (its names match what
    `ipmitool user list` shows the operator)."""
    if users is not None:
        src = {s: (u.get("name") or "") for s, u in users.items()}
    else:
        src = {s: ((r or {}).get("Username") or "")
               for s, r in (table or {}).items()}
    return ",".join("%d:%s" % (s, (src.get(s) or "").strip() or "?")
                    for s in USER_SLOTS)


def provision(cfg):
    """Provision the dedicated BMC account.  Returns the account record
    (with the password) or None when in-band provisioning is impossible.
    Serialized by a state-dir lock so the installer hook and the
    service-start check can never interleave commits.  Never raises —
    enrollment must never fail on BMC provisioning."""
    try:
        lock_path = os.path.join(
            os.path.dirname(_state_path(cfg)), LOCK_FILE)
        os.makedirs(os.path.dirname(lock_path), exist_ok=True)
        with open(lock_path, "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                return _provision_locked(cfg)
            except Exception as e:
                # Unexpected mid-flow failure — record it rather than
                # leave the state file absent, which the panel would
                # misread as "never attempted".  The exception signature
                # is the actionable part (missing binary, broken library,
                # driver ioctl error) — sanitized, length-capped.
                return _fail(cfg, "provision_error",
                             "%s: %s" % (type(e).__name__, e))
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)
    except Exception:
        return None


def _account_id(rec):
    """Credential-bound ack token: sha256 over the record's secret(s).
    A record that also carries a provisioned ``vnc.password`` binds it —
    management echoes the STORED record's account_id in
    bmc_account_stored, so an ack that races a rotation can never mark a
    different secret reported.  Bare-password records keep the deployed
    1.3.6 digest so their acks stay valid."""
    pw = str(rec.get("password") or "")
    vpw = str((rec.get("vnc") or {}).get("password") or "")
    seed = pw + ":" + vpw if vpw else pw
    return hashlib.sha256(seed.encode("utf-8")).hexdigest()[:12]


def _write_state(path, rec):
    """Atomic 0600 state-file write (tmp + replace).  Shared by the
    success record and failure records; callers hold the provision
    lock."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(rec, fh)
    os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR)
    os.replace(tmp, path)


def _fail(cfg, reason, detail=""):
    """Record a reason-coded provisioning failure and return None (no
    credential).  The record carries no username/password, so
    has_account() stays False and a later service start retries —
    transient causes (driver loaded late, tools installed after first
    boot) heal without a reinstall.  ``detail`` is the sanitized
    exception signature for the catch-all reason (class + short message —
    never secret material: the password travels in a 0600 file, so no
    exception text can contain it).  Never raises."""
    try:
        rec = {"provisioned": False, "reason": reason,
               "attempted_at": now_iso()}
        detail = re.sub(r"[^ -~]", " ", str(detail))[:120].strip()
        if detail:
            rec["detail"] = detail
        _write_state(_state_path(cfg), rec)
    except Exception:
        pass
    return None


def _provision_locked(cfg):
    if not glob.glob("/dev/ipmi*"):
        _ensure_ipmi_device()
        if not glob.glob("/dev/ipmi*"):
            return _fail(cfg, "no_inband_device")
    use_config = have("ipmi-config")
    use_ipmitool = have("ipmitool")
    # 16 chars of hex — 64 bits, and under the 16-byte cap some firmwares
    # silently enforce despite the IPMI 2.0 20-byte maximum.
    password = secrets.token_hex(8)
    committed, why = False, ""
    slot = None
    table, users = {}, None
    if use_config:
        slot, _rec, table = _find_slot()
        if slot is not None:
            committed, why = _commit(slot, password)
    full_table = slot is None and table and all(
        table.get(s) is not None for s in USER_SLOTS)
    # ipmitool takes over when ipmi-config was absent, or retries when
    # its commit was rejected — but never when ipmi-config already read
    # every slot and found the table genuinely full (both tools see the
    # same BMC user list; a partially-read table still leaves ipmitool
    # slots worth probing).
    if not committed and use_ipmitool and not full_table:
        users = _ipmitool_users()
        if users is not None:
            islot = _find_slot_ipmitool(users)
            if islot is not None:
                slot = islot
                ok, itwhy = _commit_ipmitool(islot, password)
                if ok:
                    committed = True
                else:
                    why = "%s; ipmitool: %s" % (why, itwhy) if why \
                        else "ipmitool: %s" % itwhy
    # Raw kernel device lane — the only lane when BOTH userspace tools
    # are absent (the former ipmi_config_missing class), and a commit
    # fallback whenever a userspace lane chose a slot but its write was
    # rejected: a tool-level write failure is NOT proof the BMC refuses
    # the command — fleet-verified on sdle3102t, where
    # `ipmitool user set password` returns "Unspecified error" while
    # the identical bytes over the raw device land cleanly.  A real
    # BMC-side rejection still reports commit_failed.
    if not committed:
        enumerated = users is not None or \
            any(r is not None for r in table.values())
        if not enumerated:
            # No lane produced a table yet (tools absent or every read
            # rejected) — the raw device gets the enumeration turn.
            users, kerr = _kcs_users()
            if users is None:
                if slot is not None:
                    return _fail(cfg, "commit_failed", why)
                return _fail(cfg, "enumerate_failed",
                             kerr or "kcs: no BMC user table readable")
            slot = _find_slot_ipmitool(users)
        if slot is not None:
            ok, kwhy = _commit_kcs(slot, password)
            if ok:
                committed = True
            else:
                why = "%s; %s" % (why, kwhy) if why else kwhy
    if slot is not None and not committed:
        # A slot was chosen but the account could not be committed —
        # report the real failure, never no_user_slot (the table was
        # NOT full; the commit itself was rejected).
        return _fail(cfg, "commit_failed", why)
    if slot is None:
        enumerated = users is not None or \
            any(r is not None for r in table.values())
        if not enumerated:
            # Both lanes failed to read the user table at all —
            # "no free slot" would be a lie: nothing was enumerated.
            return _fail(cfg, "enumerate_failed",
                         "in-band tools present but no BMC user table "
                         "could be enumerated")
        return _fail(cfg, "no_user_slot",
                     "user table full: " + _occupant_detail(table, users))
    rec = {
        "username": ACCOUNT_NAME,
        "password": password,
        # Credential-bound ack token: management echoes the STORED
        # record's account_id in bmc_account_stored, so an ack that races
        # a rotation can never mark a different password as reported.
        "account_id": _account_id({"password": password}),
        "slot": slot,
        "channel": int(LAN_CHANNEL),
        "provisioned_at": now_iso(),
        "reported": False,
    }
    _write_state(_state_path(cfg), rec)
    # VNC companion lane — runs under the SAME provision lock so the
    # record merge can never interleave with this write.  Best-effort:
    # a node without a VNC-capable BMC still reports its account.
    try:
        from . import vnc_provision
        vnc_provision._provision_vnc_locked(cfg)
        fresh = pending_account(cfg)
        if fresh is not None:
            rec = fresh
    except Exception:
        pass
    return rec


def has_account(cfg):
    """True when a provisioned account record exists (acked or not).

    Distinct from pending_account: an acked record still counts — a
    service restart must not rotate the password just because the beat
    stopped carrying it.  Re-provisioning is an install/update act.
    """
    try:
        with open(_state_path(cfg), "r", encoding="utf-8") as fh:
            rec = json.load(fh)
        return bool(rec.get("username") and rec.get("password"))
    except Exception:
        return False


def pending_account(cfg):
    """The provisioned account still awaiting mgmt acknowledgment, or
    None.  Send-until-acked: once the mgmt reply carries
    ``bmc_account_stored`` the account stops riding the beat — the edge
    fast path should only queue beats that actually changed."""
    try:
        with open(_state_path(cfg), "r", encoding="utf-8") as fh:
            rec = json.load(fh)
        if rec.get("username") and rec.get("password") and \
                not rec.get("reported"):
            return rec
    except Exception:
        pass
    return None


def provision_status(cfg):
    """Heartbeat-visible provisioning status — the honest-negative
    companion to ``pending_account``.  Secret-free in every branch.

    Returns None when provisioning was never attempted (no state file:
    a pre-feature agent, or a start gate that has not run yet) —
    management counts silence as pending.  Otherwise reflects the
    current record: ``{"state": "provisioned", ...}`` for a committed
    account, or ``{"state": "failed", "reason": ...}`` for a recorded
    failure, so the panel can tell actionable failures apart from nodes
    that simply have not run the lane yet."""
    try:
        with open(_state_path(cfg), "r", encoding="utf-8") as fh:
            rec = json.load(fh)
    except Exception:
        return None
    if rec.get("username") and rec.get("password"):
        return {"state": "provisioned",
                "slot": rec.get("slot"),
                "channel": rec.get("channel"),
                "provisioned_at": rec.get("provisioned_at") or ""}
    reason = str(rec.get("reason") or "")
    if reason:
        out = {"state": "failed", "reason": reason,
               "attempted_at": rec.get("attempted_at") or ""}
        detail = str(rec.get("detail") or "")
        if detail:
            out["detail"] = detail
        return out
    return None


def sync_reported(cfg, stored):
    """Apply the mgmt-side ``bmc_account_stored`` reply to the state
    file.  ``stored`` is the store's copy of the credential's
    ``account_id`` (truthy legacy flags coerce to "stored"): the record
    is acked only when that id matches THIS record's — a reply that
    raced a rotation acknowledges the old password and must not mark
    the new one reported.  A wiped/rotated store echoes "" -> reported
    stays False -> the account keeps riding the beat (self-healing).
    Flock-serialized against provision's whole-file replace."""
    path = _state_path(cfg)
    try:
        lock_path = os.path.join(os.path.dirname(path), LOCK_FILE)
        with open(lock_path, "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    rec = json.load(fh)
                # Failure records carry no credential — there is nothing
                # to ack; writing ``reported`` into them would only
                # noise the status file the heartbeat mirrors.
                if not rec.get("password"):
                    return
                if stored is True:
                    stored = rec.get("account_id") or ""
                elif not isinstance(stored, str):
                    stored = ""
                acked = bool(stored) and stored == rec.get("account_id")
                if rec.get("reported") is acked:
                    return
                rec["reported"] = acked
                tmp = path + ".tmp"
                with open(tmp, "w", encoding="utf-8") as fh:
                    json.dump(rec, fh)
                os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR)
                os.replace(tmp, path)
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)
    except Exception:
        pass

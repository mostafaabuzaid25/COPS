"""Read-only local identity lookup for the user accountability engine.

Runs the same NSS/SSSD-resolved commands an operator would run on the
node — ``getent passwd``, ``id``, ``id -nG`` — and returns the parsed
account record.  The collector deliberately NEVER reports passwords,
shadow data, home-directory contents, environment variables, or any
directory write surface.  It performs no enumeration: lookups are
single-user only, keyed by an exact, syntax-validated username.

Access requires the ``user.activity.read`` capability on the COPS side
(same privacy domain as the login user-activity feed); the agent only
exposes the endpoint on profiles where the ``user_activity`` collector
is enabled.
"""

import re
import pwd

from ..util import api, now_iso, run

# POSIX usernames (plus trailing '$' for machine accounts).  No shell
# metacharacters can pass this filter, so the value is safe to pass as
# an argv element.
_USERNAME_RE = re.compile(r"^[a-zA-Z0-9._-]{1,64}\$?$")
_NAME_RE = re.compile(r"^[a-zA-Z0-9._-]{1,64}\$?$")


def valid_username(username):
    return bool(isinstance(username, str) and _USERNAME_RE.match(username))


def _pw_record(username):
    """`getent passwd USERNAME` via the NSS database (pwd module is the
    same resolution path — SSSD/LDAP-backed on configured nodes)."""
    try:
        ent = pwd.getpwnam(username)
    except KeyError:
        return None
    gecos = (ent.pw_gecos or "").split(",")[0].strip()
    return {
        "username": ent.pw_name,
        "uid": ent.pw_uid,
        "gid": ent.pw_gid,
        "gecos": ent.pw_gecos or "",
        "display_name": gecos or ent.pw_name,
        "home": ent.pw_dir,
        "shell": ent.pw_shell,
    }


def _id_groups(username):
    """`id USERNAME` — primary group + supplementary groups (`id -nG`)."""
    rc, out, _ = run(["id", username], timeout=10)
    if rc != 0:
        return None
    result = {"primary_group": None, "groups": []}
    m = re.search(r"gid=\d+\(([^)]+)\)", out)
    if m:
        result["primary_group"] = m.group(1)
    rc2, out2, _ = run(["id", "-nG", username], timeout=10)
    if rc2 == 0:
        result["groups"] = [
            g for g in out2.split() if _NAME_RE.match(g)][:64]
    else:
        # Fall back to the group names embedded in `id` output.
        names = re.findall(r"\d+\(([^)]+)\)", out)
        result["groups"] = [g for g in names if _NAME_RE.match(g)][:64]
    return result


def collect_user_lookup(cfg, username):
    """``GET /api/v1/agent/user-lookup?username=USER`` payload."""
    if not valid_username(username):
        return {
            "ok": False, "status": "invalid_request",
            "error": "invalid username syntax", "user": None,
            "collected_at": now_iso(),
        }
    rec = _pw_record(username)
    if rec is None:
        return {
            "ok": True, "status": "not_found",
            "user": None, "username": username,
            "source": "nss",
            "collected_at": now_iso(),
        }
    idrec = _id_groups(username) or {}
    rec["primary_group"] = idrec.get("primary_group")
    rec["groups"] = idrec.get("groups", [])
    # NSS exposes name/uid/gid/groups only.  Mail/title/department are
    # never guessed — the backend treats missing attributes as
    # unverified rather than synthesizing them.
    rec["email"] = None
    rec["title"] = None
    rec["department"] = None
    return {
        "ok": True, "status": "ok",
        "user": rec,
        "source": "nss",
        "collected_at": now_iso(),
    }


def api_user_lookup(cfg, username):
    payload = collect_user_lookup(cfg, username)
    ok = bool(payload.get("ok")) and payload.get("status") != "invalid_request"
    data = {k: v for k, v in payload.items() if k not in ("ok", "error")}
    return api(ok, data,
               status=payload.get("status", "backend_failure"),
               message=payload.get("error") or "")

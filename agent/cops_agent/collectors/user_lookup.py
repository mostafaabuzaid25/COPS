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
import shutil

from ..util import api, now_iso, run

# POSIX usernames (plus trailing '$' for machine accounts).  No shell
# metacharacters can pass this filter, so the value is safe to pass as
# an argv element.
_USERNAME_RE = re.compile(r"^[a-zA-Z0-9._-]{1,64}\$?$")
_NAME_RE = re.compile(r"^[a-zA-Z0-9._-]{1,64}\$?$")
# ldap[s]://host[:port] — the caller picks the directory endpoint, the
# scheme/host grammar is pinned so nothing else can reach argv.
_URI_RE = re.compile(
    r"^ldaps?://[a-zA-Z0-9._-]+(:[0-9]{1,5})?/?$")
# base DN — attribute=value pairs only, comma separated.
_BASE_RE = re.compile(
    r"^[a-zA-Z]+=[^,=]+(,[a-zA-Z]+=[^,=]+)*$")
_ATTR_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9;.-]{0,63}$")
# Fixed directory allowlist — the endpoint never returns attributes
# outside this set regardless of what the caller asks for.
_DIRECTORY_ATTRS = (
    "uid", "cn", "displayName", "givenName", "sn",
    "mail", "title", "department", "ou")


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


def _parse_ldif(text):
    """Minimal LDIF attribute parser — `attr: value`, `attr:: base64`,
    and line continuations.  Returns {attr: [values]}, plus `dn`."""
    import base64
    out, last = {}, None
    for raw in (text or "").splitlines():
        if raw.startswith(" ") and last:
            out[last][-1] += raw[1:]
            continue
        line = raw.strip()
        if not line or line.startswith("#"):
            last = None
            continue
        m = re.match(r"^([a-zA-Z][a-zA-Z0-9;.-]*)::?\s+(.*)$", line)
        if not m:
            last = None
            continue
        key, val = m.group(1), m.group(2).strip()
        if line[len(key):len(key) + 2] == "::":
            try:
                val = base64.b64decode(val).decode("utf-8", "replace")
            except Exception:
                val = ""
        out.setdefault(key, []).append(val)
        last = key
    return out


def _pick(attrs, *keys):
    for k in keys:
        vals = attrs.get(k)
        if vals and vals[0]:
            return vals[0]
    return None


def collect_directory_lookup(cfg, username, uri, base, attrs=""):
    """``GET /api/v1/agent/directory-lookup`` — run the read-only LDAP
    search from THIS node (login nodes reach the institutional directory
    even where the management host cannot).  Anonymous bind only: the
    endpoint never accepts or forwards bind credentials.

    `uri`/`base` come from the trusted COPS caller (its site `directory:`
    block) and are grammar-pinned before reaching argv; attribute names
    are clamped to a fixed allowlist."""
    if not valid_username(username):
        return {"ok": False, "status": "invalid_request",
                "error": "invalid username syntax", "user": None,
                "collected_at": now_iso()}
    uri = (uri or "").strip()
    base = (base or "").strip()
    if not _URI_RE.match(uri) or not _BASE_RE.match(base):
        return {"ok": False, "status": "invalid_request",
                "error": "invalid directory uri or base", "user": None,
                "collected_at": now_iso()}
    want = [a for a in (attrs or "").split(",")
            if a in _DIRECTORY_ATTRS] or list(_DIRECTORY_ATTRS)
    binary = shutil.which("ldapsearch")
    if not binary:
        # Honest unavailability — the backend falls back to its local
        # ldapsearch path rather than treating this as "not found".
        return {"ok": True, "status": "provider_unavailable",
                "error": "ldapsearch not installed on node",
                "user": None, "source": "node_ldap",
                "collected_at": now_iso()}
    filt = "(uid=%s)" % username
    rc, out, err = run(
        [binary, "-x", "-LLL", "-o", "nettimeout=3",
         "-H", uri, "-b", base, "-s", "sub", filt] + want,
        timeout=10)
    if rc != 0:
        low = (err or "").lower()
        code = ("directory_unreachable"
                if any(t in low for t in
                       ("can't contact", "connection", "timed out",
                        "timeout"))
                else "directory_error")
        return {"ok": True, "status": code,
                "error": (err or "ldapsearch failed").strip()[:200],
                "user": None, "source": "node_ldap",
                "collected_at": now_iso()}
    attrs_parsed = _parse_ldif(out)
    dn = _pick(attrs_parsed, "dn")
    if not dn:
        return {"ok": True, "status": "not_found",
                "user": None, "username": username,
                "source": "node_ldap", "collected_at": now_iso()}
    rec = {
        "username": _pick(attrs_parsed, "uid") or username,
        "display_name": _pick(attrs_parsed, "displayName", "cn")
        or username,
        "email": _pick(attrs_parsed, "mail"),
        "title": _pick(attrs_parsed, "title"),
        "department": _pick(attrs_parsed, "department", "ou"),
        "ldap_dn": dn,
    }
    return {"ok": True, "status": "ok", "user": rec,
            "source": "node_ldap", "collected_at": now_iso()}


def api_directory_lookup(cfg, username, uri, base, attrs=""):
    payload = collect_directory_lookup(cfg, username, uri, base, attrs)
    ok = bool(payload.get("ok")) and \
        payload.get("status") != "invalid_request"
    data = {k: v for k, v in payload.items() if k not in ("ok", "error")}
    return api(ok, data,
               status=payload.get("status", "backend_failure"),
               message=payload.get("error") or "")

"""``cops-agent setup`` — interactive + non-interactive enrollment.

Bootstrap flow:

    dnf install cops-target-agent
    cops-agent setup --profile compute \
        --server https://copmgmt --enrollment-token <one-time>

The agent generates a private key + CSR locally (key never leaves the host),
posts the CSR with the one-time enrollment token to the COPS enrollment API,
receives a signed target certificate + CA cert, writes them under
/etc/cops-agent/, and persists the chosen profile/server to agent.yml.

The RPM %post never depends on this — it is safe for configuration
management to run fully non-interactive.
"""

import getpass
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import urllib.request

from .config import PROFILES, DEFAULT_CONFIG_PATH

CONFIG_DIR = "/etc/cops-agent"

PROFILE_MENU = [
    ("1", "compute", "Compute Node"),
    ("2", "cpu", "CPU Node"),
    ("3", "gpu", "GPU Node"),
    ("4", "storage", "Storage Node"),
    ("5", "management", "Management Node"),
    ("6", "cluster-head", "Cluster Head / Slurm Controller"),
    ("7", "cluster-login", "Cluster Login Node"),
    ("8", "generic", "Generic Linux"),
]

REPO_KEY_FILE = os.path.join(CONFIG_DIR, "repo.key")


def _load_repo_key(args):
    """Enrollment credential: --key flag > COPS_REPO_KEY > the repo.key
    file install.sh drops next to agent.yml > legacy --enrollment-token /
    COPS_AGENT_ENROLLMENT_TOKEN."""
    for v in (getattr(args, "key", None),
              os.environ.get("COPS_REPO_KEY"),
              None):  # sentinel: file read below
        if v:
            return v.strip()
    try:
        with open(REPO_KEY_FILE, "r", encoding="utf-8") as f:
            v = f.read().strip()
            if v:
                return v
    except OSError:
        pass
    return (args.enrollment_token or
            os.environ.get("COPS_AGENT_ENROLLMENT_TOKEN", ""))


def _run(cmd, **kw):
    return subprocess.run(cmd, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, **kw)


_IP_RE = re.compile(r"^\d+\.\d+\.\d+\.\d+$")


def _local_ips():
    """IPv4 addresses on this host — added as IP SANs so COPS can dial the
    agent by address when a DNS route resolves to the wrong subnet."""
    try:
        out = _run(["hostname", "-I"]).stdout.decode("utf-8", "replace")
    except OSError:
        return []
    return [ip for ip in out.split() if _IP_RE.match(ip)]


def _gen_key_and_csr(key_path, csr_path, cn, sans=()):
    """Generate key+CSR.  ``sans`` are extra subjectAltNames (DNS names and
    IP: addresses) so the certificate verifies for every route COPS may
    dial — the route host is not necessarily the CN."""
    names = []
    for n in [cn] + list(sans) + _local_ips():
        if n and n not in names:
            names.append(n)
    cmd = ["/usr/bin/openssl", "req", "-new", "-newkey", "rsa:3072",
           "-nodes", "-keyout", key_path, "-out", csr_path,
           "-subj", "/CN=%s/O=COPS/OU=TargetAgent" % cn]
    if names:
        cmd += ["-addext",
                "subjectAltName=" + ",".join(
                    ("IP:%s" if _IP_RE.match(n) else "DNS:%s") % n
                    for n in names)]
    p = _run(cmd)
    return p.returncode == 0


def _post_enroll(server, token, payload, ca_file=None, insecure=False):
    url = server.rstrip("/") + "/api/v1/agents/enroll"
    headers = {"Content-Type": "application/json",
               "Authorization": "Bearer " + token}
    ctx = None
    if url.startswith("https://"):
        if ca_file and os.path.isfile(ca_file):
            ctx = ssl.create_default_context(cafile=ca_file)
        elif insecure:
            sys.stderr.write(
                "warning: --insecure disables enrollment TLS verification "
                "(token-authenticated only)\n")
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        else:
            # Default: verify against the system trust store.  Private COPS
            # CA endpoints need --ca-cert (fetch /api/v1/agents/ca first) —
            # there is no silent CERT_NONE bootstrap.
            ctx = ssl.create_default_context()
    req = urllib.request.Request(url, data=json.dumps(payload).encode(),
                                 headers=headers, method="POST")
    opener = urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=ctx)) if ctx else \
        urllib.request.build_opener()
    with opener.open(req, timeout=30) as resp:
        raw = resp.read().decode("utf-8")
    return json.loads(raw)


def _write_yum_repo(server, key=""):
    """Install the cops-agent dnf repo pointing at this management server.

    cops-privd's fixed agent.update op resolves the `cops-agent` repo id;
    enrollment is the moment the server URL is known, so the repo file is
    written here.  The repo is key-gated: the key travels in the baseurl's
    userinfo so dnf/curl authenticate transparently.
    """
    if not server:
        return
    scheme, _, hostport = server.rstrip("/").partition("://")
    if key:
        baseurl = "%s://cops:%s@%s/repo" % (scheme, key, hostport)
    else:
        baseurl = server.rstrip("/") + "/repo"
    tls = server.startswith("https://")
    body = ("[cops-agent]\n"
            "name=COPS Target Agent repository\n"
            "baseurl=%s\n"
            "enabled=1\n"
            "gpgcheck=0\n" % baseurl)
    if tls:
        # The enrollment CA doubles as the repo trust anchor; it is the
        # same service cert chain the agent already trusts.
        body += ("sslverify=1\n"
                 "sslcacert=%s\n" % os.path.join(CONFIG_DIR, "ca.crt"))
    path = "/etc/yum.repos.d/cops-agent.repo"
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write(body)
        os.chmod(path, 0o644)
    except OSError as e:
        sys.stderr.write("warning: could not write %s: %s\n" % (path, e))


def _service_group():
    """GID of the legacy cops-agent group, when it exists (upgraded nodes).

    The agent and privd both run as root — no service account is created —
    so this only matters on hosts upgraded from the unprivileged layout."""
    try:
        import grp
        return grp.getgrnam("cops-agent").gr_gid
    except (KeyError, ImportError):
        return None


def _service_readable(path, mode):
    """Make a credential/config file readable by the agent service.

    The agent runs as root, so root:root is sufficient; on hosts upgraded
    from the unprivileged layout the files are still group-chowned to the
    legacy cops-agent group when it exists."""
    os.chmod(path, mode)
    gid = _service_group()
    if gid is not None and os.geteuid() == 0:
        try:
            os.chown(path, 0, gid)
        except OSError:
            pass


def _write_agent_yml(path, profile, server):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write("# COPS Target Agent configuration\n")
        f.write("profile: %s\n" % profile)
        if server:
            f.write("server: %s\n" % server)
        f.write("heartbeat_sec: 300\n")
    _service_readable(path, 0o640)


def _interactive_profile():
    print("Select profile:\n")
    for num, key, label in PROFILE_MENU:
        print("  %s. %s" % (num, label))
    while True:
        try:
            choice = input("\nProfile [1]: ").strip() or "1"
        except EOFError:
            return "compute"
        for num, key, _ in PROFILE_MENU:
            if choice in (num, key):
                return key
        print("Invalid selection — choose 1-6.")


def cmd_setup(args):
    profile = getattr(args, "role", None) or args.profile
    server = (args.server or "").rstrip("/")
    token = _load_repo_key(args)
    config_path = args.config or DEFAULT_CONFIG_PATH

    if not args.non_interactive:
        if not profile:
            profile = _interactive_profile()
        if not server:
            try:
                server = input("COPS server URL [https://copmgmt]: ").strip() \
                    or "https://copmgmt"
            except EOFError:
                server = "https://copmgmt"
        if not token:
            try:
                token = getpass.getpass(
                    "Repo key (blank = local setup only): "
                ).strip()
            except EOFError:
                token = ""
    if not profile:
        profile = "compute"
    if profile not in PROFILES and profile != "auto":
        sys.stderr.write("error: unknown profile %r (choose from %s)\n"
                         % (profile, ", ".join(PROFILES)))
        return 2

    os.makedirs(CONFIG_DIR, exist_ok=True)
    _write_agent_yml(config_path, profile, server)
    print("wrote %s (profile=%s)" % (config_path, profile))

    if not token or not server:
        print("no enrollment token/server — local profile configured only.")
        print("re-run with --enrollment-token to complete mTLS enrollment.")
        return 0

    key_path = os.path.join(CONFIG_DIR, "agent.key")
    csr_path = os.path.join(CONFIG_DIR, "agent.csr")
    cert_path = os.path.join(CONFIG_DIR, "agent.crt")
    ca_path = os.path.join(CONFIG_DIR, "ca.crt")
    # --ca-cert pins the CA used to verify the enrollment endpoint, closing
    # the CERT_NONE bootstrap gap.  It is installed as ca.crt so heartbeats
    # and mTLS reuse the same trust anchor.
    ca_arg = getattr(args, "ca_cert", None)
    if ca_arg:
        if not os.path.isfile(ca_arg):
            sys.stderr.write("error: --ca-cert file not found: %s\n" % ca_arg)
            return 65
        os.makedirs(CONFIG_DIR, exist_ok=True)
        if os.path.abspath(ca_arg) != os.path.abspath(ca_path):
            with open(ca_arg, "rb") as src:
                pem = src.read()
            with open(ca_path, "wb") as dst:
                dst.write(pem)
        _service_readable(ca_path, 0o644)
    cn = socket.gethostname()
    fqdn = socket.getfqdn()
    sans = [fqdn]
    if "." in fqdn:
        short = fqdn.split(".", 1)[0]
        if short != cn:
            sans.append(short)
    if not _gen_key_and_csr(key_path, csr_path, cn, sans=sans):
        sys.stderr.write("error: openssl key/CSR generation failed\n")
        return 70
    _service_readable(key_path, 0o640)
    csr = open(csr_path).read()

    payload = {
        "csr": csr,
        "profile": profile,
        "hostname": cn,
        "fqdn": socket.getfqdn(),
        "agent_version": args.version or "",
    }
    try:
        reply = _post_enroll(server, token, payload,
                             ca_file=ca_path if os.path.isfile(ca_path)
                             else None,
                             insecure=getattr(args, "insecure", False))
    except Exception as e:
        sys.stderr.write("error: enrollment request failed: %s\n" % e)
        if isinstance(e, ssl.SSLError) or "CERTIFICATE_VERIFY_FAILED" \
                in str(e):
            sys.stderr.write(
                "hint: fetch the CA with 'curl -o ca.crt "
                "%s/api/v1/agents/ca' and pass --ca-cert ca.crt, or use "
                "--insecure to opt out of verification\n" % server)
        return 69
    if not reply.get("ok"):
        err = reply.get("error") or {}
        sys.stderr.write("error: enrollment refused: %s\n"
                         % (err.get("message") or reply))
        return 78
    data = reply.get("data") or {}
    cert = data.get("certificate")
    ca = data.get("ca_certificate")
    if not cert:
        sys.stderr.write("error: enrollment reply missing certificate\n")
        return 79
    with open(cert_path, "w", encoding="utf-8") as f:
        f.write(cert)
    _service_readable(cert_path, 0o644)
    if ca:
        with open(ca_path, "w", encoding="utf-8") as f:
            f.write(ca)
        _service_readable(ca_path, 0o644)
    agent_id = data.get("agent_id")
    if agent_id:
        state_dir = os.path.dirname(args.agent_id_file or
                                    "/var/lib/cops-agent/agent_id")
        os.makedirs(state_dir, exist_ok=True)
        with open(args.agent_id_file or "/var/lib/cops-agent/agent_id",
                  "w", encoding="utf-8") as f:
            f.write(str(agent_id) + "\n")
    try:
        os.unlink(csr_path)
    except OSError:
        pass
    _write_yum_repo(server, key=token)
    # The server may resolve an "auto"/generic role to the inventory-known
    # profile (compute/gpu/storage/cluster-head/...).  Adopt it so the
    # local endpoint surface matches what management recorded.
    resolved = data.get("profile")
    if resolved and resolved != profile and resolved in PROFILES:
        _write_agent_yml(config_path, resolved, server)
        print("profile resolved: %s -> %s" % (profile, resolved))
        profile = resolved
    print("enrolled: agent_id=%s serial=%s" %
          (agent_id or "?", data.get("certificate_serial", "?")))
    print("next: systemctl enable --now cops-agent cops-privd")
    return 0

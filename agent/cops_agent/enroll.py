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
import socket
import ssl
import subprocess
import sys
import urllib.request

from .config import PROFILES, DEFAULT_CONFIG_PATH

CONFIG_DIR = "/etc/cops-agent"

PROFILE_MENU = [
    ("1", "compute", "Compute Node"),
    ("2", "login", "Login Node"),
    ("3", "controller", "Slurm Controller"),
    ("4", "vm-guest", "VM Guest"),
    ("5", "hypervisor", "Hypervisor"),
    ("6", "generic", "Generic Linux"),
]


def _run(cmd, **kw):
    return subprocess.run(cmd, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, **kw)


def _gen_key_and_csr(key_path, csr_path, cn, sans=()):
    """Generate key+CSR.  ``sans`` are extra DNS subjectAltNames so the
    certificate verifies for every route COPS may dial (hostname, FQDN,
    short names) — the route host is not necessarily the CN."""
    names = []
    for n in [cn] + list(sans):
        if n and n not in names:
            names.append(n)
    cmd = ["/usr/bin/openssl", "req", "-new", "-newkey", "rsa:3072",
           "-nodes", "-keyout", key_path, "-out", csr_path,
           "-subj", "/CN=%s/O=COPS/OU=TargetAgent" % cn]
    if names:
        cmd += ["-addext",
                "subjectAltName=" + ",".join("DNS:%s" % n for n in names)]
    p = _run(cmd)
    return p.returncode == 0


def _post_enroll(server, token, payload, ca_file=None):
    url = server.rstrip("/") + "/api/v1/agents/enroll"
    headers = {"Content-Type": "application/json",
               "Authorization": "Bearer " + token}
    ctx = None
    if url.startswith("https://"):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        if ca_file and os.path.isfile(ca_file):
            ctx.load_verify_locations(ca_file)
        else:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE  # bootstrap: token is the auth
    req = urllib.request.Request(url, data=json.dumps(payload).encode(),
                                 headers=headers, method="POST")
    opener = urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=ctx)) if ctx else \
        urllib.request.build_opener()
    with opener.open(req, timeout=30) as resp:
        raw = resp.read().decode("utf-8")
    return json.loads(raw)


def _service_group():
    """GID of the unprivileged runtime group, when it exists (RPM install)."""
    try:
        import grp
        return grp.getgrnam("cops-agent").gr_gid
    except (KeyError, ImportError):
        return None


def _service_readable(path, mode):
    """Make a credential/config file readable by the cops-agent service group.

    setup runs as root but `cops-agent serve` runs as the unprivileged
    cops-agent user, so files it must read (agent.yml, ca.crt, agent.crt,
    agent.key) are group-chowned to cops-agent when that group exists."""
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
        f.write("heartbeat_sec: 60\n")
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
    profile = args.profile
    server = (args.server or "").rstrip("/")
    token = args.enrollment_token or os.environ.get(
        "COPS_AGENT_ENROLLMENT_TOKEN", "")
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
                    "One-time enrollment token (blank = local setup only): "
                ).strip()
            except EOFError:
                token = ""
    if not profile:
        profile = "compute"
    if profile not in PROFILES:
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
        with open(ca_arg, "rb") as src, open(ca_path, "wb") as dst:
            dst.write(src.read())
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
                             ca_file=ca_path if os.path.isfile(ca_path) else None)
    except Exception as e:
        sys.stderr.write("error: enrollment request failed: %s\n" % e)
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
    print("enrolled: agent_id=%s serial=%s" %
          (agent_id or "?", data.get("certificate_serial", "?")))
    print("next: systemctl enable --now cops-agent cops-privd")
    return 0

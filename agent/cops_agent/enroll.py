"""``cops-agent setup`` — interactive + non-interactive enrollment.

Bootstrap flow (the pip install itself carries no enrollment):

    pip install --index-url https://cops:<repo-key>@<mgmt>:3836/pypi/simple \
        cops-agent cops-updater
    cops-agent setup auto --server https://<mgmt>:3836

The agent generates a private key + CSR locally (key never leaves the host),
posts the CSR with an enrollment token (separate from the repo key — a
package credential carries no enrollment authority) to the COPS
enrollment API, receives a signed target certificate + CA cert, writes them
under /etc/cops-agent/, persists the chosen profile/server to agent.yml,
writes the systemd units, and records the pip index URL in
/etc/cops-agent/pip-repo.conf for cops-updater.

Safe to run fully non-interactive from install.sh or config management.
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

from .config import PROFILES, PROFILE_ALIASES, DEFAULT_CONFIG_PATH

CONFIG_DIR = "/etc/cops-agent"

# Canonical vocabulary only — legacy tokens are accepted through
# PROFILE_ALIASES but never offered.  `auto` (hardware detection) is the
# recommended default.
PROFILE_MENU = [
    ("1", "auto", "Auto (hardware detection — recommended)"),
    ("2", "cpu", "CPU Node"),
    ("3", "gpu", "GPU Node"),
    ("4", "smp", "SMP Node"),
    ("5", "storage", "Storage Node"),
    ("6", "management", "Management Node"),
    ("7", "cluster-head", "Cluster Head / Slurm Controller"),
    ("8", "cluster-login", "Cluster Login Node"),
    ("9", "controller", "Controller"),
    ("10", "dtn", "Data Transfer Node"),
    ("11", "oob", "Out-of-Band / Infrastructure"),
    # Retired (profile/virt separation): vm-guest/hypervisor/generic are
    # no longer roles — virtualization identity is discovery evidence.
]

def _repo_key_file():
    return os.path.join(CONFIG_DIR, "repo.key")


def _enroll_token_file():
    return os.path.join(CONFIG_DIR, "enrollment.token")


def _load_repo_key(args):
    """Package-repository credential ONLY: --key flag > COPS_REPO_KEY >
    the repo.key file install.sh drops next to agent.yml.  This key
    unlocks the pip index — it carries NO enrollment authority and is
    never presented to /api/v1/agents/enroll."""
    for v in (getattr(args, "key", None),
              os.environ.get("COPS_REPO_KEY"),
              None):  # sentinel: file read below
        if v:
            return v.strip()
    try:
        with open(_repo_key_file(), "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def _load_enroll_token(args):
    """Enrollment credential ONLY: --enrollment-token flag >
    COPS_AGENT_ENROLLMENT_TOKEN > an enrollment.token file install.sh or
    an operator stages that file next to agent.yml.  Never falls back to
    the repo key — package access and enrollment are separate authority
    classes."""
    for v in (getattr(args, "enrollment_token", None),
              os.environ.get("COPS_AGENT_ENROLLMENT_TOKEN"),
              None):  # sentinel: file read below
        if v:
            return v.strip()
    try:
        with open(_enroll_token_file(), "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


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


def _post_enroll(server, token, payload, ca_file=None):
    url = server.rstrip("/") + "/api/v1/agents/enroll"
    headers = {"Content-Type": "application/json",
               "Authorization": "Bearer " + token}
    ctx = None
    if url.startswith("https://"):
        if ca_file and os.path.isfile(ca_file):
            ctx = ssl.create_default_context(cafile=ca_file)
        else:
            # Verify against the system trust store.  Private COPS CA
            # endpoints need --ca-cert (fetch /api/v1/agents/ca and verify
            # its SHA-256 fingerprint) — there is no insecure opt-out.
            ctx = ssl.create_default_context()
    # No-DNS installs: COPS_MGMT_RESOLVE_IP pins the TCP destination while
    # SNI/verification still use the URL hostname — the equivalent of
    # curl --resolve, with no /etc/hosts write.  COPS_AGENT_EDGE_IP is the
    # persisted proven-path pin (agent.yml edge_ip) for re-runs.
    resolve_ip = os.environ.get("COPS_MGMT_RESOLVE_IP", "").strip() or \
        os.environ.get("COPS_AGENT_EDGE_IP", "").strip()
    if not resolve_ip:
        # Standalone re-enroll (operator re-run): the install-persisted
        # edge_ip in agent.yml is the proven path — reuse it.
        from .config import load_config_file, DEFAULT_CONFIG_PATH
        cfg_file = os.environ.get("COPS_AGENT_CONFIG", DEFAULT_CONFIG_PATH)
        resolve_ip = str(load_config_file(cfg_file).get("edge_ip") or "")
        if not _IP_RE.match(resolve_ip):
            resolve_ip = ""
    req = urllib.request.Request(url, data=json.dumps(payload).encode(),
                                 headers=headers, method="POST")
    if resolve_ip and url.startswith("https://"):
        body = json.dumps(payload).encode()
        host = url.split("://", 1)[-1].split("/", 1)[0]
        port = 443
        if ":" in host:
            host, _, p = host.rpartition(":")
            try:
                port = int(p)
            except ValueError:
                port = 443
        return _post_enroll_resolved(host, port, resolve_ip, ctx, body,
                                     headers)
    opener = urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=ctx)) if ctx else \
        urllib.request.build_opener()
    with opener.open(req, timeout=30) as resp:
        raw = resp.read().decode("utf-8")
    return json.loads(raw)


def _post_enroll_resolved(host, port, ip, ctx, body, headers):
    """POST to `host` connecting to `ip` — TLS SNI + cert verification
    stay bound to `host`.  Used when the management name is not in the
    node resolver; equivalent to `curl --resolve host:port:ip`."""
    import socket as _sock
    conn = _sock.create_connection((ip, port), timeout=30)
    try:
        tls = ctx.wrap_socket(conn, server_hostname=host)
        path = "/api/v1/agents/enroll"
        req = ("POST %s HTTP/1.1\r\nHost: %s:%d\r\n" % (path, host, port) +
               "".join("%s: %s\r\n" % (k, v) for k, v in headers.items()) +
               "Content-Length: %d\r\nConnection: close\r\n\r\n"
               % len(body)).encode() + body
        tls.sendall(req)
        raw = b""
        while True:
            chunk = tls.recv(65536)
            if not chunk:
                break
            raw += chunk
    finally:
        try:
            conn.close()
        except OSError:
            pass
    head, _, payload_b = raw.partition(b"\r\n\r\n")
    status_line = head.split(b"\r\n", 1)[0].decode("utf-8", "replace")
    try:
        code = int(status_line.split()[1])
    except (IndexError, ValueError):
        code = 0
    if not (200 <= code < 300):
        raise OSError("enroll HTTP %s" % status_line.strip())
    # Chunked transfer-encoding fallback (simple content-length parse).
    if b"chunked" in head.lower():
        out = b""
        rest = payload_b
        while rest:
            line, _, rest = rest.partition(b"\r\n")
            try:
                n = int(line.strip(), 16)
            except ValueError:
                break
            if n == 0:
                break
            out += rest[:n]
            rest = rest[n + 2:]
        payload_b = out
    return json.loads(payload_b.decode("utf-8"))


def _pip_repo_key(path):
    """Userinfo password of the recorded index_url, when present."""
    try:
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line.startswith("index_url"):
                    m = re.match(r"https?://[^:/@]*:([^@/]*)@",
                                 line.split("=", 1)[1].strip())
                    if m:
                        return m.group(1)
    except OSError:
        pass
    return ""


def _write_pip_repo(server, key=""):
    """Record the private pip index URL for this management server.

    cops-updater's staged update script reads ``index_url`` here (the key
    travels in the userinfo so pip authenticates transparently); the
    heartbeat's edge fallback parses the same file when agent.yml carries
    a stale ``server:`` value.  Enrollment is the moment the server URL
    is known, so the file is written here.  Mode 0600 — it holds the key.

    Never downgrade the credential: a ``setup`` re-run without a fresh
    key keeps the recorded userinfo rather than writing a keyless URL or
    replacing a live key with an expired one.
    """
    if not server:
        return
    scheme, _, hostport = server.rstrip("/").partition("://")
    path = os.path.join(CONFIG_DIR, "pip-repo.conf")
    if not key:
        key = _pip_repo_key(path)
    if key:
        index = "%s://cops:%s@%s/pypi/simple" % (scheme, key, hostport)
    else:
        index = server.rstrip("/") + "/pypi/simple"
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("# COPS private package index — consumed by\n"
                    "# cops-updater (PIP_INDEX_URL) and the heartbeat\n"
                    "# edge fallback.\nindex_url=%s\n" % index)
        os.chmod(path, 0o600)
    except OSError as e:
        sys.stderr.write("warning: could not write %s: %s\n" % (path, e))


def _service_group():
    """GID of the legacy cops-agent group, when it exists (upgraded nodes).

    The agent and updater both run as root — no service account is created —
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
        # Identity lifecycle and profile lifecycle are separate: this
        # file records ONLY the mode (+ an explicit lock), never the
        # detector's current answer.  `setup auto` -> hardware-authoritative
        # detection; `setup <profile>` -> an explicit operator lock.
        if profile == "auto":
            f.write("profile_mode: auto\n")
        else:
            f.write("profile_mode: locked\n")
            f.write("profile: %s\n" % profile)
        if server:
            f.write("server: %s\n" % server)
        f.write("heartbeat_sec: 300\n")
    _service_readable(path, 0o640)


def _redetect_profile(config_path):
    """Re-run detection + reconcile the effective profile.

    Used on the identity-reuse path: agent_id/certs/asset binding are
    kept, but the profile is NEVER inherited from a stale config or an
    older detector — it is re-derived from live hardware facts now.
    """
    try:
        from .config import AgentConfig
        cfg = AgentConfig(path=config_path)
        cfg.refresh_profile()
        print("profile mode: %s" % (cfg.profile_mode or "auto"))
        print("profile detected: %s (%s)" % (
            cfg.detected_profile or "unknown",
            cfg.detection_confidence or "?"))
        print("profile effective: %s" % (cfg.profile or "unknown"))
    except Exception as e:
        sys.stderr.write("warning: profile re-detection failed: %s\n" % e)


def _interactive_profile():
    print("Select profile:\n")
    for num, key, label in PROFILE_MENU:
        print("  %s. %s" % (num, label))
    while True:
        try:
            choice = input("\nProfile [1]: ").strip() or "1"
        except EOFError:
            return "auto"
        for num, key, _ in PROFILE_MENU:
            if choice in (num, key):
                return key
        print("Invalid selection - choose 1-%d." % len(PROFILE_MENU))


def cmd_setup(args):
    profile = getattr(args, "role", None) or args.profile
    server = (args.server or "").rstrip("/")
    # Two separate credential classes: the repo key unlocks the package
    # index (pip_repo.conf); the enrollment token authorizes enrollment.
    # Neither substitutes for the other.
    repo_key = _load_repo_key(args)
    token = _load_enroll_token(args)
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
                    "Enrollment token (blank = local setup only): "
                ).strip()
            except EOFError:
                token = ""
    if not profile:
        profile = "auto"
    # CLI boundary normalization — a legacy token (compute, login,
    # headnode, …) resolves to its canonical key before it is written.
    profile = PROFILE_ALIASES.get(profile, profile)
    if profile not in PROFILES and profile != "auto":
        sys.stderr.write("error: unknown profile %r (choose from %s)\n"
                         % (profile, ", ".join(PROFILES)))
        return 2
    if getattr(args, "lock", False) and profile == "auto":
        sys.stderr.write("error: 'setup auto --lock' is contradictory — "
                         "auto means hardware detection is authoritative; "
                         "lock a specific profile instead "
                         "(e.g. 'setup cpu --lock')\n")
        return 2

    os.makedirs(CONFIG_DIR, exist_ok=True)
    _write_agent_yml(config_path, profile, server)
    print("wrote %s (profile=%s)" % (config_path, profile))
    # Units exist regardless of enrollment state — install.sh enables the
    # services even on the deferred-enrollment path, so they must be on
    # disk before any early return below.
    try:
        from .units import ensure_units
        written = ensure_units()
        if written:
            print("units written: %s" % ", ".join(written))
    except Exception as e:
        sys.stderr.write("warning: could not write unit files: %s\n" % e)

    # Persist a repo key passed via --key/COPS_REPO_KEY so the staged
    # update script's flat-file fallback works on standalone setups too
    # (install.sh already stages it; keep the two paths symmetric).
    if repo_key:
        try:
            with open(_repo_key_file(), "w", encoding="utf-8") as f:
                f.write(repo_key + "\n")
            _service_readable(_repo_key_file(), 0o600)
        except OSError as e:
            sys.stderr.write("warning: could not persist repo key: %s\n"
                             % e)

    if not token or not server:
        print("no enrollment token/server - local profile configured only.")
        print("re-run with --enrollment-token to complete mTLS enrollment.")
        return 0

    key_path = os.path.join(CONFIG_DIR, "agent.key")
    csr_path = os.path.join(CONFIG_DIR, "agent.csr")
    cert_path = os.path.join(CONFIG_DIR, "agent.crt")
    ca_path = os.path.join(CONFIG_DIR, "ca.crt")
    agent_id_path = args.agent_id_file or "/var/lib/cops-agent/agent_id"

    # Idempotent re-run: a node that already holds a complete enrolled
    # identity (key + cert + CA + agent_id) reuses it — re-enrolling would
    # mint a new identity and would FAIL anyway once the single-use enr-*
    # token is consumed.  Re-running install.sh on a fully enrolled node
    # must be a no-op, not a re-enrollment.  The pair must also MATCH:
    # a stale key/cert combination (KEY_VALUES_MISMATCH — the agent
    # crash-loops while systemd shows it restarting "active") means the
    # credential material is corrupt, not enrolled, and falls through to
    # a fresh key+CSR submission bound to the existing agent_id.
    try:
        with open(cert_path, "r", encoding="utf-8") as f:
            _cert_ok = "BEGIN CERTIFICATE" in f.read()
    except OSError:
        _cert_ok = False
    if _cert_ok and os.path.isfile(key_path):
        try:
            _cp = subprocess.check_output(
                ["openssl", "x509", "-in", cert_path, "-noout", "-pubkey"],
                stderr=subprocess.DEVNULL)
            _kp = subprocess.check_output(
                ["openssl", "pkey", "-in", key_path, "-pubout"],
                stderr=subprocess.DEVNULL)
            _cert_ok = (_cp.strip() == _kp.strip())
        except (OSError, subprocess.CalledProcessError):
            _cert_ok = False
    if (_cert_ok and os.path.isfile(key_path) and os.path.isfile(ca_path)
            and os.path.isfile(agent_id_path)):
        # Identity reuse ONLY: agent_id + certs + asset binding survive.
        # The detected/effective profile is never inherited from the
        # previous install — it is re-derived from hardware facts now.
        print("existing identity found - reusing agent_id")
        print("profile will be re-detected")
        _write_pip_repo(server, key=repo_key)
        _redetect_profile(config_path)
        return 0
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

    from . import agent_version
    from .profile_detect import detect_hardware_profile
    from .netselect import route_facts, resolve_host
    # Detection runs at enrollment regardless of the requested profile —
    # the evidence record lets management compare detected vs effective.
    try:
        det = detect_hardware_profile()
    except Exception:
        det = {}
    try:
        from .bmc_detect import detect_bmc_ip
        bmc = detect_bmc_ip(
            getattr(args, "state_dir", None) or None) or ("", "", "")
        bmc = tuple(x or "" for x in bmc)
    except Exception:
        bmc = ("", "", "")
    try:
        hostport = server.split("://")[-1].split("/")[0]
        host, _, _p = hostport.rpartition(":")
        host = (host or hostport).strip("[]")
        eport = int(_p) if _p.isdigit() else (
            443 if server.startswith("https://") else 80)
        # The installer's proven edge address — re-proved here so the
        # enrollment facts carry the real path, not a DNS guess.
        pin = os.environ.get("COPS_AGENT_EDGE_IP", "").strip() or \
            os.environ.get("COPS_MGMT_RESOLVE_IP", "").strip()
        import ipaddress
        try:
            ipaddress.ip_address(host)
            ips = [host]
        except ValueError:
            ips = resolve_host(host)
        mgmt_ip = pin or (ips[0] if ips else "")
        net_facts = route_facts(
            mgmt_ip, mgmt_hostname=host,
            port=eport, prefer_ip=pin, extra_ips=ips)
    except Exception:
        net_facts = {}
    payload = {
        "csr": csr,
        # `profile` is the REQUESTED setup mode ("auto" or the locked
        # role) — profile dimensions ride their own fields so `role`
        # semantics never overload hardware detection (Part J).
        "profile": profile,
        "profile_mode": "auto" if profile == "auto" else "locked",
        "detected_profile": det.get("detected_profile", ""),
        "effective_profile": (det.get("detected_profile", "")
                              if profile == "auto" else profile),
        "detection_confidence": det.get("confidence", ""),
        "detection_evidence": det.get("evidence", {}),
        "detection_gpu": det.get("gpu", {}),
        "detector_schema": det.get("detector_schema", 0),
        "operational_role": det.get("operational_role", ""),
        "network_facts": net_facts,
        "hostname": cn,
        "fqdn": socket.getfqdn(),
        # BMC-IP canonical identity — local in-band detection, never a
        # hostname-derived guess.
        "bmc_ip": bmc[0],
        "bmc_ip_source": bmc[1],
        "bmc_ip_detected_at": bmc[2],
        # The build actually installed — the registry uses this as version
        # evidence, so report it even when the caller passes no --version.
        "agent_version": args.version or agent_version(),
    }
    try:
        reply = _post_enroll(server, token, payload,
                             ca_file=ca_path if os.path.isfile(ca_path)
                             else None)
    except Exception as e:
        sys.stderr.write("error: enrollment request failed: %s\n" % e)
        if isinstance(e, ssl.SSLError) or "CERTIFICATE_VERIFY_FAILED" \
                in str(e):
            sys.stderr.write(
                "hint: fetch the CA from %s/api/v1/agents/ca, verify its "
                "SHA-256 fingerprint against Agent Management, then pass "
                "--ca-cert ca.crt\n" % server)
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
    # The management CA is a separate trust root for the operator-side
    # mTLS identity; cops-updater loads it to classify management-role
    # peers.  Distributed here (and via GET /api/v1/agents/mgmt-ca).
    mgmt_ca = data.get("mgmt_ca_certificate")
    if mgmt_ca and "BEGIN CERTIFICATE" in mgmt_ca:
        mgmt_ca_path = os.path.join(CONFIG_DIR, "mgmt-ca.crt")
        with open(mgmt_ca_path, "w", encoding="utf-8") as f:
            f.write(mgmt_ca)
        _service_readable(mgmt_ca_path, 0o644)
    agent_id = data.get("agent_id")
    if agent_id:
        state_dir = os.path.dirname(agent_id_path)
        os.makedirs(state_dir, exist_ok=True)
        with open(agent_id_path, "w", encoding="utf-8") as f:
            f.write(str(agent_id) + "\n")
    try:
        os.unlink(csr_path)
    except OSError:
        pass
    _write_pip_repo(server, key=repo_key)
    # Management may resolve the classification to an inventory-known
    # value — that is REGISTRY metadata only.  It never rewrites the
    # local config: `profile_mode: auto` stays auto, and an explicit
    # operator profile stays exactly what the operator set.
    resolved = data.get("profile")
    if resolved and resolved != profile and resolved in PROFILES:
        print("management recorded profile: %s" % resolved)
        if profile == "auto":
            print("profile mode remains auto")
    print("enrolled: agent_id=%s serial=%s" %
          (agent_id or "?", data.get("certificate_serial", "?")))
    print("next: systemctl enable --now cops-agent cops-updater")
    return 0

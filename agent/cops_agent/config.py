"""Agent configuration: environment variables + /etc/cops-agent/agent.yml.

One binary, one RPM — the *profile* selects which collectors and endpoints
are enabled.  Profiles:

    compute      telemetry + identity + local Slurm node identity
    login        compute + privacy-bounded user activity
    controller   compute + authoritative Slurm identity-map APIs
    vm-guest     compute minus in-band IPMI assumptions + guest facts
    hypervisor   compute + VM inventory through the virt provider
    generic      minimal telemetry + identity only

The YAML reader accepts the small ``key: value`` subset we write ourselves;
JSON is also accepted so configuration-management can emit either.
"""

import json
import os
import socket

PROFILES = ("compute", "login", "controller", "vm-guest", "hypervisor",
            "generic",
            # Operator-facing node roles (map onto the same collector sets)
            "management", "cluster-head", "cluster-login",
            "cpu", "gpu", "storage", "smp", "oob", "dtn",
            # Device roles — inventory classification merged into profile
            # (switches, PDUs and rack infrastructure can carry an agent).
            "network", "pdu", "rack_pdu", "infrastructure", "headnode")

# Role name -> collector profile (setup accepts either form; the stored
# profile is the role name so the fleet UI shows the operator's intent).
ROLE_PROFILE = {
    "management": "generic",
    "cluster-head": "controller",
    "cluster-login": "login",
    "cpu": "compute", "gpu": "compute", "storage": "compute",
    "smp": "compute", "auto": "generic",
    # Device roles run the out-of-band collector surface (host health +
    # SEL only — no workload/scheduler data).
    "network": "oob", "pdu": "oob", "rack_pdu": "oob",
    "infrastructure": "oob", "headnode": "controller",
}

# Collectors each profile enables.  "base" is implicit for all profiles.
PROFILE_COLLECTORS = {
    "compute": ("system", "cpu", "memory", "storage", "network", "gpu",
                "services", "processes", "users", "utilization",
                "inventory", "ipmi", "identity", "policy", "slurm_local",
                "telemetry", "hardware"),
    "login": ("system", "cpu", "memory", "storage", "network", "gpu",
              "services", "processes", "users", "utilization",
              "inventory", "identity", "policy", "telemetry",
              "user_activity", "hardware"),
    "controller": ("system", "cpu", "memory", "storage", "network",
                   "services", "processes", "utilization", "inventory",
                   "identity", "telemetry", "slurm_controller",
                   "hardware"),
    # vm-guest = compute minus the in-band IPMI assumption + guest facts.
    # A virtualized Slurm worker still needs slurm_local/policy/gpu; the
    # os-native hardware collector degrades honestly on guests, and the
    # absent /dev/ipmi surface reports device_missing rather than failing.
    "vm-guest": ("system", "cpu", "memory", "storage", "network", "gpu",
                 "services", "processes", "users", "utilization",
                 "inventory", "identity", "policy", "slurm_local",
                 "telemetry", "hardware", "virt_guest"),
    "hypervisor": ("system", "cpu", "memory", "storage", "network",
                   "services", "processes", "utilization", "inventory",
                   "identity", "telemetry", "virt_host", "hardware"),
    # generic = exporter-parity floor: everything the old exporter exposed
    # except scheduler/VM/user-activity specializations.  Unconfigured agents
    # therefore keep serving the same endpoint surface they always did.
    "generic": ("system", "cpu", "memory", "storage", "network", "gpu",
                "services", "processes", "users", "utilization",
                "inventory", "identity", "policy", "telemetry", "ipmi",
                "slurm_local", "hardware"),
    # oob = out-of-band/management fabric nodes: host health + SEL only,
    # no workload, user, or scheduler surface.
    "oob": ("system", "network", "inventory", "identity", "telemetry",
            "ipmi", "hardware"),
    # dtn = data transfer nodes (Globus/GridFTP movers): network/storage-
    # heavy surface, no scheduler, no interactive user-activity tracking.
    "dtn": ("system", "cpu", "memory", "storage", "network", "services",
            "processes", "users", "utilization", "inventory", "identity",
            "policy", "telemetry", "hardware"),
}
# Role aliases resolve onto the same collector sets.
PROFILE_COLLECTORS.update({r: PROFILE_COLLECTORS[p]
                           for r, p in ROLE_PROFILE.items()})

# Endpoint -> required collector capability.  Anything not listed is always on.
ENDPOINT_COLLECTOR = {
    "/api/v1/gpu": "gpu",
    "/api/v1/services": "services",
    "/api/v1/processes": "processes",
    "/api/v1/users": "users",
    "/api/v1/utilization": "utilization",
    "/api/v1/inventory": "inventory",
    "/api/v1/policy/violations": "policy",
    "/api/v1/sel": "ipmi",
    "/api/v1/slurm/health": "slurm_controller",
    "/api/v1/slurm/cluster_name": "slurm_controller",
    "/api/v1/slurm/nodes": "slurm_controller",
    "/api/v1/slurm/partitions": "slurm_controller",
    "/api/v1/slurm/jobs": "slurm_controller",
    "/api/v1/slurm/users": "slurm_controller",
    "/api/v1/slurm/utilization": "slurm_controller",
    "/api/v1/slurm/accounting": "slurm_controller",
    "/api/v1/slurm/identity": "slurm_controller",
    "/api/v1/slurm/identity-map": "slurm_controller",
    "/api/v1/agent/user-activity": "user_activity",
    "/api/v1/vms": "virt_host",
    "/api/v1/hardware": "hardware",
    "/slurm": "slurm_controller",
}
for _hw_sub in ("health", "inventory", "sensors", "thermal", "power",
                "firmware", "sel", "fru", "management"):
    ENDPOINT_COLLECTOR["/api/v1/hardware/" + _hw_sub] = "hardware"
del _hw_sub

DEFAULT_CONFIG_PATH = "/etc/cops-agent/agent.yml"
DEFAULT_STATE_DIR = "/var/lib/cops-agent"
DEFAULT_RUNTIME_DIR = "/run/cops"
DEFAULT_UPDATER_PORT = 3837
DEFAULT_CA_FILE = "/etc/cops-agent/ca.crt"
DEFAULT_CERT_FILE = "/etc/cops-agent/agent.crt"
DEFAULT_KEY_FILE = "/etc/cops-agent/agent.key"
DEFAULT_AGENT_ID_FILE = "/var/lib/cops-agent/agent_id"


def _parse_simple_yaml(text):
    """Parse the flat ``key: value`` subset used for agent.yml.

    Supports comments, blank lines, and one-level ``section:`` nesting so the
    file can hold ``agent:`` / ``enrollment:`` groups.  Values may be plain
    scalars or JSON arrays/objects.  Anything fancier should use JSON config.
    """
    out = {}
    section = None
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        if ":" not in line:
            continue
        key, _, value = line.partition(":")
        key = key.strip()
        value = value.strip()
        if not raw[:1].isspace() and not value:
            section = key
            out.setdefault(section, {})
            continue
        if value[:1] in ("[", "{"):
            try:
                value = json.loads(value)
            except ValueError:
                pass
        elif value.lower() in ("true", "false"):
            value = value.lower() == "true"
        elif len(value) >= 2 and value[:1] in "\"'" \
                and value[-1:] == value[:1]:
            value = value[1:-1]
        elif value and value == value.strip("\"'"):
            try:
                value = int(value)
            except ValueError:
                try:
                    value = float(value)
                except ValueError:
                    pass
        if section and raw[:1].isspace():
            out.setdefault(section, {})[key] = value
        else:
            out[key] = value
    return out


def load_config_file(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return {}
    try:
        parsed = json.loads(text)
        return parsed if isinstance(parsed, dict) else {}
    except ValueError:
        return _parse_simple_yaml(text)


class AgentConfig(object):
    """Resolved agent configuration (plain attributes, py3.6-safe)."""

    def __init__(self, path=None, environ=None, file_cfg=None):
        env = os.environ if environ is None else environ
        from . import agent_version
        self.version = agent_version()
        self.config_path = path or env.get("COPS_AGENT_CONFIG",
                                           DEFAULT_CONFIG_PATH)
        cfg = load_config_file(self.config_path) if file_cfg is None else file_cfg

        def pick(env_names, keys, default=None):
            for name in env_names:
                v = env.get(name, "")
                if v:
                    return v
            for k in keys:
                if k in cfg and cfg[k] not in (None, ""):
                    return cfg[k]
            return default

        # Profile — explicit configured profile ALWAYS wins over
        # detection.  "auto" (or unset) runs the deterministic rules
        # engine once at startup and stores its evidence.
        profile = pick(["COPS_AGENT_PROFILE"], ["profile"], "auto")
        if profile not in PROFILES and profile != "auto":
            profile = "generic"
        self.configured_profile = "" if profile == "auto" else profile
        self.profile_detected = profile == "auto"
        self.detected_profile = ""
        self.detection_evidence = {}
        self.detection_confidence = ""
        self.operational_role = ""
        if self.profile_detected:
            from .profile_detect import detect_hardware_profile
            rep = detect_hardware_profile(
                environ=env, sys_root=str(env.get("COPS_SYS_ROOT", "/")),
                marker=str(env.get("COPS_AGENT_PROFILE_MARKER",
                                   "/etc/cops-agent/profile")))
            self.detected_profile = rep["detected_profile"]
            self.detection_evidence = rep.get("evidence") or {}
            self.detection_confidence = rep.get("confidence") or ""
            self.operational_role = rep.get("operational_role") or ""
            self.profile = rep["detected_profile"]
        else:
            self.profile = self.configured_profile

        # Management-network policy — agent communication is restricted
        # to an allowed interface AND allowed destination CIDR; both
        # constraints apply when both are configured, and there is no
        # fallback to another fabric or the default route.
        self.mgmt_interfaces = parse_policy_list(
            pick(["COPS_MGMT_INTERFACES"], ["mgmt_interfaces"], ""))
        self.mgmt_cidrs = parse_policy_list(
            pick(["COPS_MGMT_CIDRS"], ["mgmt_cidrs"], ""))
        # Proven management-edge address pinned at install/refresh time —
        # edge calls connect to it directly while SNI/verification stay on
        # the configured server name (per-request --resolve equivalent).
        # Prevents multi-fabric DNS rotation from stranding the agent.
        self.edge_ip = str(pick(["COPS_AGENT_EDGE_IP"], ["edge_ip"], "")
                           or "")
        try:
            self.storage_min_tb = float(
                pick(["COPS_STORAGE_PROFILE_MIN_TB"],
                     ["storage_profile_min_tb"], 15) or 15)
        except (TypeError, ValueError):
            self.storage_min_tb = 15.0
        self.network_facts = {}

        # Listen address — exporter env names remain accepted for compat.
        self.port = int(pick(["COPS_AGENT_PORT", "COPS_EXPORTER_PORT"],
                             ["port"], 3835))
        self.address = str(pick(["COPS_AGENT_ADDRESS", "COPS_EXPORTER_ADDRESS"],
                                ["address"], "0.0.0.0"))

        # Management server + enrollment material.  A URL with no port can
        # never reach the edge (it would hit 443) — default to the agent
        # edge port so 'server: https://name' alone is still usable.
        self.server = str(pick(["COPS_AGENT_SERVER"], ["server"], "")).rstrip("/")
        if self.server:
            _hostpart = self.server.split("://", 1)[-1].split("/", 1)[0]
            if ":" not in _hostpart.strip("[]"):
                self.server = self.server + ":3836"
        self.enrollment_token = pick(["COPS_AGENT_ENROLLMENT_TOKEN"],
                                     ["enrollment_token"], "")

        # Action-token auth (shared with legacy exporter behavior).
        self.token = pick(["COPS_AGENT_TOKEN", "COPS_EXPORTER_TOKEN"],
                          ["token"], "")
        token_file = pick(["COPS_AGENT_TOKEN_FILE", "COPS_EXPORTER_TOKEN_FILE"],
                          ["token_file"], "/etc/cops-hpc-ops/exporter.token")
        if not self.token and token_file:
            try:
                with open(token_file, "r", encoding="utf-8") as f:
                    self.token = f.readline().strip()
            except OSError:
                pass
        if not self.token:
            for cand in ("/etc/cops-hpc-ops/exporter.token",
                         "/etc/cops-agent/exporter.token"):
                try:
                    with open(cand, "r", encoding="utf-8") as f:
                        self.token = f.readline().strip()
                    if self.token:
                        break
                except OSError:
                    continue

        # Allowlist of management networks (same semantics as exporter).
        allow = pick(["COPS_AGENT_ALLOW", "COPS_EXPORTER_ALLOW"],
                     ["allow"], "")
        allow_file = pick(["COPS_AGENT_ALLOW_FILE", "COPS_EXPORTER_ALLOW_FILE"],
                          ["allow_file"], "")
        if isinstance(allow, (list, tuple)):
            nets = [str(n).strip() for n in allow if str(n).strip()]
        else:
            nets = [n.strip() for n in str(allow).split(",") if n.strip()]
        if not nets and allow_file:
            try:
                with open(allow_file, "r", encoding="utf-8") as f:
                    nets = [ln.strip() for ln in f
                            if ln.strip() and not ln.lstrip().startswith("#")]
            except OSError:
                pass
        if not nets:
            for cand in ("/etc/cops-hpc-ops/exporter.allow",
                         "/etc/cops-agent/exporter.allow"):
                try:
                    with open(cand, "r", encoding="utf-8") as f:
                        nets = [ln.strip() for ln in f
                                if ln.strip() and not ln.lstrip().startswith("#")]
                    if nets:
                        break
                except OSError:
                    continue
        self.allow_nets = nets

        # TLS / mTLS material (post-enrollment).
        self.ca_file = pick(["COPS_AGENT_CA_FILE"], ["ca_file"], DEFAULT_CA_FILE)
        self.cert_file = pick(["COPS_AGENT_CERT_FILE"], ["cert_file"],
                              DEFAULT_CERT_FILE)
        self.key_file = pick(["COPS_AGENT_KEY_FILE"], ["key_file"],
                             DEFAULT_KEY_FILE)
        tls_mode = str(pick(["COPS_AGENT_TLS"], ["tls"], "auto")).lower()
        self.tls = tls_mode in ("1", "true", "yes", "on", "require", "auto")
        self.tls_required = tls_mode in ("require", "required", "mtls")

        # Identity / state.
        self.state_dir = str(pick(["COPS_AGENT_STATE_DIR"], ["state_dir"],
                                  DEFAULT_STATE_DIR))
        self.runtime_dir = str(pick(["COPS_AGENT_RUNTIME_DIR"],
                                    ["runtime_dir"], DEFAULT_RUNTIME_DIR))
        self.agent_id_file = str(pick(["COPS_AGENT_AGENT_ID_FILE"],
                                      ["agent_id_file"], DEFAULT_AGENT_ID_FILE))
        # cops-updater endpoint (loopback HTTPS; same API is exposed on the
        # node address for the management backend).
        self.updater_port = int(pick(["COPS_UPDATER_PORT"],
                                     ["updater_port"],
                                     DEFAULT_UPDATER_PORT) or
                                DEFAULT_UPDATER_PORT)

        # Update policy.
        self.update_channel = str(pick(["COPS_AGENT_UPDATE_CHANNEL"],
                                       ["update_channel"], "production"))
        self.package_name = "cops-agent"

        # Heartbeat.  300s default keeps a multi-hundred-node fleet at ~2
        # beats/sec on the edge; the management reply can advise a different
        # interval (see heartbeat.py), so this is only the boot default.
        hb = pick(["COPS_AGENT_HEARTBEAT_SEC"], ["heartbeat_sec"], 300)
        try:
            self.heartbeat_sec = int(hb)
        except (TypeError, ValueError):
            self.heartbeat_sec = 300

        # Legacy policy thresholds (login profile process accounting).
        self.head_cpu_pct = int(pick(["COPS_AGENT_HEAD_CPU_PCT",
                                      "COPS_EXPORTER_HEAD_CPU_PCT"],
                                     ["head_cpu_pct"], 200))
        self.head_mem_gb = int(pick(["COPS_AGENT_HEAD_MEM_GB",
                                     "COPS_EXPORTER_HEAD_MEM_GB"],
                                    ["head_mem_gb"], 32))
        self.head_min_sec = int(pick(["COPS_AGENT_HEAD_MIN_SEC",
                                      "COPS_EXPORTER_HEAD_MIN_SEC"],
                                     ["head_min_sec"], 300))
        self.system_users = set(u for u in str(pick(
            ["COPS_AGENT_SYSTEM_USERS", "COPS_EXPORTER_SYSTEM_USERS"],
            ["system_users"],
            "root,daemon,dbus,systemd-resolve,polkitd,chrony,ntp,"
            "sshd,postfix,slurm,munge")).split(",") if u)

        # Protected marker toggles which profile exposes host_detail.
        self.protected = str(pick(["COPS_AGENT_PROTECTED",
                                   "COPS_EXPORTER_PROTECTED"],
                                  ["protected"], "")).lower() in ("1", "true", "yes")

        self.exporter_compat = str(pick(["COPS_AGENT_EXPORTER_COMPAT"],
                                        ["exporter_compat"], "1")).lower() not in ("0", "false", "no")

    # -- derived helpers ---------------------------------------------------
    def mgmt_route_facts(self):
        """Mutable route facts for heartbeat/enrollment — interface,
        source IP and CIDR selected under the mgmt policy.  Cached; call
        ``refresh_mgmt_route_facts`` after network changes."""
        return self.network_facts

    def refresh_mgmt_route_facts(self):
        from .netselect import route_facts, resolve_host
        host = ""
        port = 0
        if self.server:
            hostport = self.server.split("://")[-1].split("/")[0]
            host, sep, p = hostport.rpartition(":")
            if sep and p.isdigit():
                port = int(p)
            else:
                host = hostport
                port = 443 if self.server.startswith("https://") else 80
            host = host.strip("[]")
        ips = resolve_host(host) if host else []
        mgmt_ip = ips[0] if ips else (host if _is_ip(host) else "")
        facts = route_facts(
            mgmt_ip, mgmt_hostname=host,
            allowed_ifaces=self.mgmt_interfaces,
            allowed_cidrs=self.mgmt_cidrs,
            port=port, prefer_ip=self.edge_ip, extra_ips=ips)
        self.network_facts = facts
        # A freshly-proven path supersedes a stale pin — the heartbeat
        # picks cfg.edge_ip up immediately, and the loop persists it.
        if facts.get("edge_ip") and facts["edge_ip"] != self.edge_ip:
            self.edge_ip = facts["edge_ip"]
        return self.network_facts

    def collectors(self):
        return set(PROFILE_COLLECTORS.get(self.profile, ()))

    def collector_enabled(self, name):
        return name in self.collectors()

    def endpoint_enabled(self, path):
        need = ENDPOINT_COLLECTOR.get(path)
        if need is None:
            return True
        return self.collector_enabled(need)

    def capabilities(self, updater_available=False):
        caps = ["telemetry.read", "identity.read", "agent.health",
                "agent.version", "agent.profile", "agent.capabilities"]
        if self.collector_enabled("slurm_controller"):
            caps += ["slurm.read", "slurm.identity", "slurm.control"]
        if self.collector_enabled("slurm_local"):
            caps.append("slurm.local_identity")
        if self.collector_enabled("user_activity"):
            caps.append("user.activity.read")
        if self.collector_enabled("ipmi"):
            caps += ["sel.read", "sel.clear"]
        if self.collector_enabled("hardware"):
            caps += ["hardware.read", "hardware.sel"]
        if self.collector_enabled("virt_host"):
            caps += ["vm.read", "vm.control"]
        if self.collector_enabled("virt_guest"):
            caps.append("guest.read")
        if updater_available:
            caps += ["agent.update", "updater.update", "host.reboot",
                     "host.shutdown", "agent.self_update"]
        return sorted(set(caps))

    def has_mtls(self):
        return (self.cert_file and self.key_file and self.ca_file and
                os.path.isfile(self.cert_file) and
                os.path.isfile(self.key_file) and
                os.path.isfile(self.ca_file))


def _is_ip(value):
    import ipaddress
    try:
        ipaddress.ip_address(value)
        return True
    except ValueError:
        return False


def detect_profile():
    """Delegate to the deterministic rules engine (facts, not hostnames)."""
    from .profile_detect import detect_profile as _detect
    return _detect()


def parse_policy_list(value):
    """'a,b,c' or ['a','b'] -> normalized list (policy inputs)."""
    from .netselect import parse_policy_list as _parse
    return _parse(value)


def hostname():
    try:
        return socket.gethostname().split(".")[0]
    except Exception:
        return "unknown"


def fqdn():
    try:
        return socket.getfqdn()
    except Exception:
        return ""

"""Agent configuration: environment variables + /etc/cops-agent/agent.yml.

One binary, one RPM — the *profile* selects which collectors and endpoints
are enabled.  ``profile`` is the single canonical classification — the
same vocabulary as ``COPS_PROFILES`` in R/profile_registry.R on the
management side.  Legacy tokens (``compute``, ``login``, ``headnode``,
``switch``, ``infrastructure``…) resolve through ``PROFILE_ALIASES`` at
this config boundary, so an old ``agent.yml`` keeps working and stores
canonical values.

Collector sets are internal plumbing (``compute``/``login``/``controller``/
``oob``/… in ``PROFILE_COLLECTORS``) — several canonical profiles share a
collector set through ``ROLE_PROFILE``.

The YAML reader accepts the small ``key: value`` subset we write ourselves;
JSON is also accepted so configuration-management can emit either.
"""

import hashlib
import json
import os
import re
import socket
import sys
import time

# Canonical profile vocabulary — mirrors COPS_PROFILES in
# R/profile_registry.R.  `auto` is a policy, never a stored profile.
# vm-guest/hypervisor/generic retired (profile/virt separation):
# virtualization identity is discovery data, not an operational role.
PROFILES = ("gpu", "cpu", "smp",
            "cluster-head", "cluster-login", "management", "controller",
            "dtn", "storage",
            # Infrastructure/SNMP classifications — valid canonical
            # values a locked config may carry; they run the out-of-band
            # collector surface and are never offered by management-side
            # agent install selectors.
            "network", "pdu", "rack_pdu", "ups", "oob",
            "environmental", "cooling")

# Retired tokens -> canonical profile, applied once at the config-file
# boundary (mirrors COPS_PROFILE_ALIASES on the management side).  These
# are load-time compatibility shims, not selectable profiles.
PROFILE_ALIASES = {
    "compute": "cpu",
    "login": "cluster-login",
    "headnode": "cluster-head",
    "switch": "network",
    "cluster_head": "cluster-head",
    "cluster_login": "cluster-login",
    "vm_guest": "auto",
    # Retired classifications fold onto the unassigned policy state —
    # never held as dead profiles.
    "vm-guest": "auto",
    "vmguest": "auto",
    "hypervisor": "auto",
    "generic": "auto",
    "rack-pdu": "rack_pdu",
    "rackpdu": "rack_pdu",
    "rackmountpdu": "rack_pdu",
    "rackmountedpdu": "rack_pdu",
    "horizontalpdu": "rack_pdu",
    "verticalpdu": "pdu",
    "rds": "storage",
    # The device-era "infrastructure"/"infra" role ran the out-of-band
    # collector surface — fold it onto canonical ``oob`` so the agent
    # keeps serving exactly what it served.
    "infrastructure": "oob",
    "infra": "oob",
}

# Canonical profile -> collector profile.  The stored profile is the
# canonical name so the fleet UI shows the operator's intent; collectors
# come from the mapped set below.
ROLE_PROFILE = {
    "management": "generic",
    "cluster-head": "controller",
    "cluster-login": "login",
    "cpu": "compute", "gpu": "compute", "storage": "compute",
    "smp": "compute", "auto": "generic",
    # Infrastructure classifications run the out-of-band collector
    # surface (host health + SEL only — no workload/scheduler data).
    "network": "oob", "pdu": "oob", "rack_pdu": "oob",
    "ups": "oob", "environmental": "oob", "cooling": "oob",
}

# Collectors each profile enables.  "base" is implicit for all profiles.
# virt_guest/virt_host run on every operational surface — virtualization
# discovery is independent of the primary profile (profile/virt
# separation): a VM guest keeps its compute/login/controller role and a
# confirmed libvirt host exposes the VM control surface no matter what
# operational role it runs.
PROFILE_COLLECTORS = {
    "compute": ("system", "cpu", "memory", "storage", "network", "gpu",
                "services", "processes", "users", "utilization",
                "inventory", "identity", "policy", "slurm_local",
                "telemetry", "hardware", "virt_guest", "virt_host"),
    "login": ("system", "cpu", "memory", "storage", "network", "gpu",
              "services", "processes", "users", "utilization",
              "inventory", "identity", "policy", "telemetry",
              "user_activity", "hardware", "virt_guest", "virt_host"),
    "controller": ("system", "cpu", "memory", "storage", "network",
                   "services", "processes", "utilization", "inventory",
                   "identity", "telemetry", "slurm_controller",
                   "hardware", "virt_guest", "virt_host"),
    # generic = exporter-parity floor (collector surface, not a profile):
    # everything the old exporter exposed except scheduler/VM/user-activity
    # specializations.  Unconfigured agents keep serving the same endpoint
    # surface they always did.
    "generic": ("system", "cpu", "memory", "storage", "network", "gpu",
                "services", "processes", "users", "utilization",
                "inventory", "identity", "policy", "telemetry",
                "slurm_local", "hardware", "virt_guest", "virt_host"),
    # oob = management-fabric nodes: host health only, no workload, user, or
    # scheduler surface.  (SEL is served by the management OOB collector,
    # never the agent.)
    "oob": ("system", "network", "inventory", "identity", "telemetry",
            "hardware"),
    # dtn = data transfer nodes (Globus/GridFTP movers): network/storage-
    # heavy surface, no scheduler, no interactive user-activity tracking.
    "dtn": ("system", "cpu", "memory", "storage", "network", "services",
            "processes", "users", "utilization", "inventory", "identity",
            "policy", "telemetry", "hardware", "virt_guest", "virt_host"),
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
    "/api/v1/agent/user-lookup": "user_activity",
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


def _read(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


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
    # Consecutive matching detections required before a non-high-
    # confidence transition applies mid-run — flapping protection for
    # the periodic refresh path (load-time resolve applies immediately).
    PROFILE_HYSTERESIS_COUNT = 3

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

        # Identity/state dir is needed early — profile-state.json lives
        # under it and is loaded during profile reconciliation below.
        self.state_dir = str(pick(["COPS_AGENT_STATE_DIR"], ["state_dir"],
                                  DEFAULT_STATE_DIR))

        # profile_mode: "locked" when an explicit profile is configured
        # (operator pin — always authoritative), "auto" otherwise — the
        # agent resolves its effective profile from live hardware
        # detection, falling back to the last persisted effective value.
        self.profile_mode = str(
            pick(["COPS_AGENT_PROFILE_MODE"], ["profile_mode"], "auto")
            or "auto").lower()
        if self.profile_mode not in ("auto", "locked"):
            self.profile_mode = "auto"
        profile = str(pick(["COPS_AGENT_PROFILE"], ["profile"], "auto")
                      or "").strip().lower()
        # Config-file boundary normalization: a legacy token written by
        # an older installer/config-management resolves to its canonical
        # key before validation.
        profile = PROFILE_ALIASES.get(profile, profile)
        if profile not in PROFILES and profile != "auto":
            profile = "auto"
        self.configured_profile = "" if profile == "auto" else profile
        # Explicit machine mark: /etc/cops-agent/profile is an operator
        # pin written by config-management — a manual assignment channel,
        # never inferred.  Config file/env win when they carry a profile.
        if not self.configured_profile:
            mark = _read(os.path.join(
                str(env.get("COPS_SYS_ROOT", "/")).rstrip("/") or "/",
                "etc/cops-agent/profile")) \
                if env.get("COPS_SYS_ROOT") else \
                _read(str(env.get("COPS_AGENT_PROFILE_MARKER",
                                  "/etc/cops-agent/profile")))
            mark = PROFILE_ALIASES.get(mark.lower(), mark.lower())
            if mark and mark != "auto" and mark in PROFILES:
                self.configured_profile = mark
        if self.profile_mode == "locked" and not self.configured_profile:
            self.profile_mode = "auto"
        # Symmetric guard: an explicit configured profile (config/env/
        # machine mark) is a lock regardless of stale state-file mode —
        # the heartbeat must not report "auto" while the assignment wins.
        if self.configured_profile:
            self.profile_mode = "locked"
        self.profile_previous = ""
        self.profile_detected = False
        self.detected_profile = ""
        self.detector_schema = 0
        self.detection_confidence = ""
        self.detection_evidence = {}
        self.detection_gpu = {}
        self.operational_role = ""
        self._detect_args = {
            "environ": env,
            "sys_root": str(env.get("COPS_SYS_ROOT", "/")),
            "marker": str(env.get("COPS_AGENT_PROFILE_MARKER",
                                "/etc/cops-agent/profile"))}
        self.profile_source = ("operator_lock"
                               if self.configured_profile
                               else "unassigned")
        self._env = env
        state = self._load_profile_state()
        self._resolve_profile(state)

        # No in-app management-network policy: any UP non-loopback
        # interface that can reach the edge may carry COPS traffic.
        # Upstream owns the network policy.
        # Proven management-edge address pinned at install/refresh time —
        # edge calls connect to it directly while SNI/verification stay on
        # the configured server name (per-request --resolve equivalent).
        # Prevents multi-fabric DNS rotation from stranding the agent.
        self.edge_ip = str(pick(["COPS_AGENT_EDGE_IP"], ["edge_ip"], "")
                           or "")
        # Failover candidate inventory learned from install/configuration
        # and refined by verified heartbeat replies.  Values may be a JSON
        # list or a comma/space-separated scalar in the flat agent.yml
        # format; invalid/non-IPv4 entries are ignored because they cannot
        # be used as a per-request connect pin.
        raw_edge_ips = pick(["COPS_AGENT_EDGE_IPS"], ["edge_ips"], "")
        if isinstance(raw_edge_ips, (list, tuple)):
            edge_ip_items = [str(v) for v in raw_edge_ips]
        else:
            edge_ip_items = re.split(r"[,\s]+", str(raw_edge_ips or ""))
        self.edge_ips = []
        for item in [self.edge_ip] + edge_ip_items:
            item = str(item or "").strip()
            if re.match(r"^\d+\.\d+\.\d+\.\d+$", item)                     and item not in self.edge_ips:
                self.edge_ips.append(item)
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

        # Update policy.  update_channel is retained for agent.yml/env
        # compat only — one channel exists (production) and nothing
        # reads this value for a routing decision.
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

        # Opt-in telemetry PUSH (management-side COPS_AGENT_TELEMETRY_PUSH
        # must also be on — the edge 404s otherwise).  When enabled the
        # agent periodically posts the same raw node record its GET /
        # handler produces to /api/v1/agents/telemetry so management
        # freshness beats the pull-sweep interval.  The pull sweep stays
        # the authoritative reconciliation; push only supplements it.
        # telemetry_push_sec floors at 60s — a full collect_node() is
        # real work (OS probe only — no IPMI), never a hot loop.
        self.telemetry_push = str(pick(
            ["COPS_AGENT_TELEMETRY_PUSH"], ["telemetry_push"],
            "")).lower() in ("1", "true", "yes", "on")
        try:
            self.telemetry_push_sec = max(60, int(pick(
                ["COPS_AGENT_TELEMETRY_PUSH_SEC"], ["telemetry_push_sec"],
                0) or 0))
        except (TypeError, ValueError):
            self.telemetry_push_sec = 0
        if self.telemetry_push and not self.telemetry_push_sec:
            self.telemetry_push_sec = 300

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
    def refresh_mgmt_route_facts(self, avoid_ips=None):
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
        candidates = list(ips)
        for item in getattr(self, "edge_ips", []) or []:
            if item and item not in candidates:
                candidates.append(item)
        facts = route_facts(
            mgmt_ip, mgmt_hostname=host,
            port=port, prefer_ip=self.edge_ip, extra_ips=candidates,
            avoid_ips=avoid_ips)
        self.network_facts = facts
        # A freshly-proven path supersedes a stale pin — the heartbeat
        # picks cfg.edge_ip up immediately, and the loop persists it.
        if facts.get("edge_ip") and facts["edge_ip"] != self.edge_ip:
            self.edge_ip = facts["edge_ip"]
        return self.network_facts

    # -- profile state -----------------------------------------------------

    def _profile_state_path(self):
        return os.path.join(self.state_dir, "profile-state.json")

    def _load_profile_state(self):
        try:
            with open(self._profile_state_path(),
                      "r", encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def _save_profile_state(self, state):
        state["updated_at"] = time.time()
        tmp = self._profile_state_path() + ".tmp"
        try:
            os.makedirs(self.state_dir, exist_ok=True)
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(state, f, indent=2, sort_keys=True)
            os.replace(tmp, self._profile_state_path())
        except OSError:
            pass
        return state

    def _resolve_profile(self, state):
        """Resolve the effective profile.

        Order: the configured profile (config file / env / machine mark —
        all explicit operator intent) always wins.  Without one, live
        hardware detection (``profile_detect.detect_hardware_profile``) classifies
        the node; when detection is inconclusive the agent keeps its last
        persisted effective profile, so an upgraded node that once
        detected as ``cpu`` stays ``cpu`` until detection or the operator
        says otherwise — upgrading never regresses a fleet mid-rollout.
        A node with no configured profile and no confident detection runs
        ``auto`` (generic collectors).  The resolved profile is persisted
        so restarts and read-only tooling see the same value.
        """
        self.profile_previous = state.get("previous") or ""
        det_changed = False
        if self.configured_profile:
            effective = self.configured_profile
        else:
            effective = ""
            detected = ""
            try:
                from . import profile_detect
                rep = profile_detect.profile_report(cfg=self)
                detected = (rep or {}).get("detected_profile") or ""
                self.detected_profile = detected
                self.profile_detected = True
                self.detection_confidence = rep.get("confidence") or ""
                self.detection_evidence = rep.get("evidence") or {}
                self.detection_gpu = rep.get("gpu") or {}
                try:
                    self.detector_schema = int(
                        rep.get("detector_schema") or 0)
                except (TypeError, ValueError):
                    self.detector_schema = 0
                if state.get("detected") != detected or \
                        state.get("detector_schema") != self.detector_schema:
                    det_changed = True
                    state["detected"] = detected
                    state["detector_schema"] = self.detector_schema
                conf = (rep.get("confidence") or "low").lower()
                state["confidence"] = conf
                persisted_eff = state.get("effective") or ""
                if detected and detected != "auto" and \
                        (conf != "low" or not persisted_eff or
                         persisted_eff == "auto" or
                         persisted_eff == detected):
                    effective = detected
                # else: a low-confidence detection (e.g. every GPU
                # provider failed) never demotes a persisted classified
                # role — a transient probe outage must not flap the
                # node's operational profile.  The low-confidence
                # `detected` value is still recorded in state for
                # visibility.
            except Exception:
                self.detected_profile = state.get("detected") or ""
            if not effective:
                effective = state.get("effective") or "auto"
        if effective not in PROFILES and effective != "auto":
            effective = "auto"
        self.profile = effective
        if self.configured_profile:
            self.profile_source = "operator_lock"
        elif effective != "auto":
            self.profile_source = "auto_detection"
        elif not self.profile_source or self.profile_source == "auto_detection":
            self.profile_source = "unassigned"
        if (state.get("effective") or "") != effective or det_changed:
            state["previous"] = state.get("effective") or ""
            state["effective"] = effective
            state["changed_at"] = time.time()
            state["change_reason"] = (
                "operator_assignment" if self.configured_profile
                else "detected" if effective != "auto"
                else "assignment_resolution")
            self._save_profile_state(state)

    def refresh_profile(self, facts=None):
        """Re-run hardware detection and reconcile the effective profile.

        Called on the heartbeat cadence — hardware truth can change while
        the agent runs (card added, slurmd installed) and must be visible
        without a restart.

        AUTO mode: ``detected`` becomes effective — immediately for
        high-confidence evidence or when the persisted/current value is
        unclassified, after PROFILE_HYSTERESIS_COUNT consecutive matching
        detections for medium-confidence transitions, and NEVER when the
        detection is low-confidence and a classified role is already
        running (a transient probe outage must not demote a node).
        LOCKED mode: detection still runs and reports — effective stays
        configured.

        Returns True when the effective profile changed — the caller
        live-reconfigures the collector set.
        """
        try:
            from .profile_detect import detect_hardware_profile
            rep = detect_hardware_profile(
                facts=facts, _refresh=True, **self._detect_args)
        except Exception as e:
            sys.stderr.write(
                "cops-agent: profile refresh detection failed: %s\n" % e)
            return False
        detected = rep["detected_profile"]
        confidence = rep.get("confidence") or "low"
        self.detected_profile = detected
        self.profile_detected = True
        self.detection_evidence = rep.get("evidence") or {}
        self.detection_gpu = rep.get("gpu") or {}
        self.detection_confidence = confidence
        self.operational_role = rep.get("operational_role") or ""
        try:
            self.detector_schema = int(rep.get("detector_schema") or 0)
        except (TypeError, ValueError):
            self.detector_schema = 0

        state = self._load_profile_state()
        state["mode"] = self.profile_mode
        state["detected"] = detected
        state["confidence"] = confidence
        state["detector_schema"] = self.detector_schema
        try:
            state["evidence_hash"] = hashlib.sha256(json.dumps(
                rep.get("candidates") or {}, sort_keys=True,
                default=str).encode()).hexdigest()
        except (TypeError, ValueError):
            state["evidence_hash"] = ""

        if self.profile_mode == "locked" or self.configured_profile:
            state["effective"] = self.configured_profile or self.profile
            self._save_profile_state(state)
            return False

        current = self.profile or state.get("effective") or ""
        changed = False
        if not current or current == "auto" or detected == current:
            new_eff = detected
            state["candidate"] = ""
            state["candidate_count"] = 0
        elif confidence == "high":
            # Immutable hardware evidence — apply immediately.
            new_eff = detected
            state["candidate"] = ""
            state["candidate_count"] = 0
        elif confidence == "low":
            # Low-confidence detections never demote a classified role —
            # same gate as the load-time resolve.  The candidate is
            # still recorded so consecutive-miss visibility survives.
            state["candidate"] = detected
            state["candidate_count"] = int(
                state.get("candidate_count") or 0) + 1
            new_eff = current
        else:
            cand = state.get("candidate") or ""
            count = int(state.get("candidate_count") or 0)
            if cand == detected:
                count += 1
            else:
                cand, count = detected, 1
            state["candidate"] = cand
            state["candidate_count"] = count
            new_eff = detected if count >= \
                self.PROFILE_HYSTERESIS_COUNT else current

        if new_eff and new_eff != current:
            if new_eff not in PROFILES and new_eff != "auto":
                new_eff = "auto"
            changed = True
            state["previous"] = current
            state["changed_at"] = time.time()
            state["change_reason"] = state.get("schema_reset_reason") or \
                "auto_detection"
            state.pop("schema_reset_reason", None)
        state["effective"] = new_eff or current or detected
        self.profile_previous = state.get("previous") or ""
        self.profile = state["effective"]
        if self.profile and self.profile != "auto" and \
                not self.configured_profile:
            self.profile_source = "auto_detection"
        self._save_profile_state(state)
        return changed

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
        if self.collector_enabled("hardware"):
            caps += ["hardware.read"]
        if self.collector_enabled("virt_host"):
            caps += ["vm.read", "vm.control"]
        if self.collector_enabled("virt_guest"):
            caps.append("guest.read")
        if updater_available:
            caps += ["agent.update", "updater.update", "host.reboot",
                     "host.shutdown", "agent.self_update",
                     "agent.uninstall"]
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


def parse_policy_list(value):
    """'a,b,c' or ['a','b'] -> normalized list (policy inputs)."""
    from .netselect import parse_policy_list as _parse
    return _parse(value)

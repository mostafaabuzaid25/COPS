"""HTTP request handler and route table for the COPS Target Agent.

Preserves every endpoint the exporter served (legacy + ``/api/v1/*``) and
adds the Agent Mode surface:

    GET  /api/v1/agent|health|version|profile|capabilities|identity
    GET  /api/v1/agent/user-activity          (login profile)
    GET  /api/v1/agent/user-lookup?username=  (login profile, read-only NSS)
    GET  /api/v1/agent/directory-lookup       (read-only anonymous LDAP
           ?username=&uri=&base=[&attrs=])     search from this node)
    GET  /api/v1/agent/action-status
    GET  /api/v1/slurm/identity|identity-map  (controller profile)
    GET  /api/v1/vms                          (virt_host collector)
    GET  /api/v1/hardware[/<capability>]      (OS-native + in-band IPMI)
    GET  /metrics                             (OpenMetrics)
    POST /api/v1/agent/actions/update|reboot|shutdown
    POST /api/v1/hardware/power               (in-band chassis power)
    POST /api/v1/vm/<name>/start|shutdown|stop|reset

Profile gating: endpoints tagged to a collector return 404 when the active
profile does not enable them — except Slurm endpoints, which additionally
answer whenever local Slurm commands exist (exporter-era behavior).
"""

import hmac
import http.server
import ipaddress
import json
import os
import re
import socketserver
import ssl
import sys
import threading
import time
from urllib.parse import urlparse

from . import SCHEMA_VERSION
from .actions import ActionValidator
from .collectors import hardware as hw_mod
from .collectors import identity as identity_mod
from .collectors import slurm as slurm_mod
from .collectors import system as system_mod
from .collectors import user_activity as ua_mod
from .collectors import user_lookup as ul_mod
from .collectors import virt as virt_mod
from .legacy import (TELEMETRY_PROBE, collect_node, collect_slurm)
from .updater import (call as updater_call, updater_available,
                      UpdaterError)
from .util import api, b64, now_iso, run


def _parse_allow(nets):
    out = []
    for token in nets:
        if token in ("*", "0.0.0.0/0", "::/0"):
            return []
        try:
            out.append(ipaddress.ip_network(token, strict=False))
        except Exception:
            sys.stderr.write("cops-agent: ignoring invalid allow network %r\n"
                             % token)
    return out


def _is_allowed(client_ip, networks):
    if not networks:
        return True
    try:
        addr = ipaddress.ip_address(client_ip)
    except Exception:
        return False
    return any(addr in net for net in networks)


# Operations the Agent API may relay to cops-updater — fixed mapping, the
# HTTP surface can never invent a new broker operation.  Each action maps
# to an updater endpoint path.
_ACTION_OPS = {
    "update": ("agent.update", "/api/update-agent"),
    "reboot": ("host.reboot", "/api/host-reboot"),
    "shutdown": ("host.shutdown", "/api/host-shutdown"),
    "set-profile": ("agent.set_profile", "/api/agent/set-profile"),
}

_VM_OPS = {
    "start": "vm.start",
    "shutdown": "vm.shutdown",
    "stop": "vm.stop",
    "reset": "vm.reset",
}


class AgentState(object):
    """Shared runtime state passed to the handler via server attribute."""

    def __init__(self, cfg, scheduler):
        self.cfg = cfg
        self.scheduler = scheduler
        self.validator = ActionValidator(cfg)
        self.allowed_networks = _parse_allow(cfg.allow_nets)
        self._identity_cache = {"data": None, "at": 0}
        self._lock = threading.Lock()
        # Fingerprint of this node's own enrolled cert — the "self" role
        # pin for peer classification (lazy; only read when mTLS exists).
        self._local_cert_fp = None

    def identity(self, refresh=False, max_age=60):
        """Identity payload, cached for max_age seconds (default 60).

        The heartbeat passes a longer max_age — it only needs the identity
        subset (hostname/fqdn/addresses/asset IDs) which changes rarely, so
        running the full collector set (network/ssh/slurm/virt probes) every
        beat is wasted per-node CPU.
        """
        with self._lock:
            if (not refresh and self._identity_cache["data"] is not None and
                    time.time() - self._identity_cache["at"] < max_age):
                return self._identity_cache["data"]
        data = identity_mod.collect_identity(self.cfg)
        with self._lock:
            self._identity_cache = {"data": data, "at": time.time()}
        return data

    def cached(self, name, fn, max_age):
        """Scheduler-backed freshness for hot telemetry endpoints."""
        e = self.scheduler.get(name)
        if e is not None and e.get("age_s", 1e9) <= max_age and \
                e.get("data") is not None:
            return e["data"]
        self.scheduler.register(name, fn, "fast")
        e = self.scheduler.collect_now(name)
        return e["data"] if e else None

    def health(self):
        """Health payload shared by /api/v1/agent/health and the heartbeat
        loop (cli.py consumes this — the handler method wraps it in the
        HTTP envelope)."""
        cfg = self.cfg
        states = self.scheduler.snapshot_states()
        updater_ok = updater_available(cfg)
        status = "ok"
        for name, s in states.items():
            if s["state"] == "error":
                status = "degraded"
        return {
            "status": status,
            "service": "cops-agent",
            "profile": cfg.profile,
            "version": cfg.version,
            "api_version": "v1",
            "uptime_s": round(time.time() - _STARTED_AT, 1),
            "updater": {"available": updater_ok,
                        "port": cfg.updater_port if updater_ok else None},
            "collectors": states,
            "capabilities": cfg.capabilities(updater_available=updater_ok),
            "time": now_iso(),
        }

    def token_ok(self, headers):
        if not self.cfg.token:
            return False  # fail closed when no token is configured
        supplied = headers.get("X-COPS-Token", "") or ""
        return hmac.compare_digest(supplied, self.cfg.token)

    def tls_peer_ok(self, handler):
        """True when the request arrived over an authenticated mTLS channel."""
        sock = getattr(handler, "connection", None)
        try:
            cert = sock.getpeercert() if sock else None
        except Exception:
            cert = None
        return bool(cert)

    def peer_role(self, handler):
        """'management' / 'self' / '' for the TLS peer — an enrolled
        agent cert from a DIFFERENT node is not an operator credential."""
        from . import mgmt_ca
        sock = getattr(handler, "connection", None)
        try:
            cert = sock.getpeercert() if sock else None
            der = sock.getpeercert(binary_form=True) if sock else None
        except Exception:
            cert = der = None
        legacy = os.environ.get(
            "COPS_AGENT_LEGACY_PEER_CA", "") == "1"
        return mgmt_ca.peer_role(
            cert, der, local_cert_fp=self._local_cert_fp,
            legacy_peer_ca=legacy)

    def action_authenticated(self, handler):
        """mTLS peer cert when enrolled, else legacy action token.
        Action endpoints accept the management identity or this node's
        own certificate — not another node's agent cert."""
        if self.peer_role(handler) in ("management", "self"):
            return True
        return self.token_ok(handler.headers)

    def updater_call(self, path, request_id, timeout=30, params=None,
                     method="POST"):
        return updater_call(self.cfg, path, request_id,
                            timeout=timeout, params=params, method=method)


class RequestHandler(http.server.BaseHTTPRequestHandler):
    server_version = "cops-agent/1"

    @property
    def state(self):
        return self.server.agent_state

    # -- low-level senders ----------------------------------------------------
    def _send_json(self, body, status=200):
        if isinstance(body, (dict, list)):
            data = json.dumps(body, separators=(",", ":")).encode("utf-8")
        else:
            data = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_text(self, body, status=200,
                   content_type="text/plain; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _read_body(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        if not (0 < length <= (1 << 16)):
            return None
        try:
            return json.loads(self.rfile.read(length).decode("utf-8"))
        except Exception:
            return None

    # -- GET ------------------------------------------------------------------
    def do_GET(self):
        if not _is_allowed(self.client_address[0],
                           self.state.allowed_networks):
            self.send_error(403, "Forbidden")
            return

        path = self.path
        q = ""
        if "?" in path:
            path, q = path.split("?", 1)
        params = {}
        for part in q.split("&"):
            if "=" in part:
                k, v = part.split("=", 1)
                params[k] = v
            elif part:
                params[part] = ""

        if path in ("/", ""):
            if not self.state.cfg.exporter_compat:
                return self._send_json(api(
                    False, status="not_found",
                    message="compat endpoint disabled"), status=404)
            host = params.get("host", "")
            node_type = params.get("profile") or params.get("type", "cpu")
            try:
                rec = collect_node(host, node_type)
                self._send_json(rec)
            except Exception as e:
                self._send_json({"error": str(e)}, status=500)
        elif path == "/slurm":
            if not (self.state.cfg.collector_enabled("slurm_controller") or
                    slurm_mod._slurm_available() or
                    self.state.cfg.exporter_compat):
                return self._send_text("# ERROR: slurm not enabled on this "
                                       "agent profile\n", status=404)
            try:
                self._send_text(collect_slurm())
            except Exception as e:
                self._send_text("# ERROR: %s" % e, status=500)
        elif path == "/health":
            self._send_text("ok")
        elif path == "/telemetry":
            try:
                rc, out, err = run(["/bin/sh", "-c", TELEMETRY_PROBE],
                                   timeout=30)
                self._send_text(out, status=200 if rc == 0 else 500)
            except Exception as e:
                self._send_text("# ERROR: %s" % e, status=500)
        elif path == "/metrics":
            self._send_text(self._prometheus(),
                            content_type="text/plain; version=0.0.4")
        elif path.startswith("/api/v1/"):
            self._route_api_get(path, params)
        else:
            self.send_response(404)
            self.end_headers()

    def _prometheus(self):
        """Minimal OpenMetrics output — one of several agent outputs."""
        lines = ["# HELP cops_agent_up Agent responding",
                 "# TYPE cops_agent_up gauge",
                 "cops_agent_up 1",
                 "# HELP cops_agent_info Agent build info",
                 "# TYPE cops_agent_info gauge",
                 'cops_agent_info{version="%s",profile="%s"} 1' % (
                     self.state.cfg.version, self.state.cfg.profile)]
        try:
            util = self.state.cached("utilization",
                                     system_mod.api_utilization, 10)
            if util:
                for key, metric in (("cpu_utilization_pct",
                                     "cops_cpu_utilization_pct"),
                                    ("memory_used_pct",
                                     "cops_memory_used_pct"),
                                    ("load1", "cops_load1")):
                    v = util.get(key)
                    if v is not None:
                        lines.append("# TYPE %s gauge\n%s %s" % (metric, metric, v))
        except Exception:
            pass
        return "\n".join(lines) + "\n"

    # -- /api/v1 GET routing ----------------------------------------------------

    def _endpoint_allowed(self, path):
        cfg = self.state.cfg
        if cfg.endpoint_enabled(path):
            return True
        # Exporter-era compat: Slurm endpoints answer wherever local Slurm
        # commands exist, regardless of profile.
        if path.startswith("/api/v1/slurm/"):
            return slurm_mod._slurm_available()
        return False

    def _route_api_get(self, path, params):
        params = params or {}
        cfg = self.state.cfg

        # --- agent self-management endpoints (all profiles) -----------------
        if path == "/api/v1/agent":
            return self._send_json(self._api_agent_summary())
        if path == "/api/v1/agent/health":
            return self._send_json(self._api_agent_health())
        if path == "/api/v1/agent/version":
            return self._send_json(api(True, {
                "version": cfg.version,
                "build_sha": os.environ.get("COPS_AGENT_BUILD_SHA", ""),
                "api_version": "v1",
                "schema_version": SCHEMA_VERSION,
            }))
        if path == "/api/v1/agent/profile":
            return self._send_json(api(True, {
                "profile": cfg.profile,
                "collectors": sorted(cfg.collectors()),
                "capabilities": cfg.capabilities(
                    updater_available=updater_available(cfg)),
            }))
        if path == "/api/v1/agent/capabilities":
            return self._send_json(api(True, {
                "capabilities": cfg.capabilities(
                    updater_available=updater_available(cfg)),
            }))
        if path == "/api/v1/agent/identity":
            refresh = params.get("refresh") in ("1", "true", "yes")
            return self._send_json(api(True, self.state.identity(refresh)))
        if path == "/api/v1/agent/action-status":
            rid = params.get("request_id", "")
            if not updater_available(cfg):
                return self._send_json(api(
                    False, status="unsupported",
                    message="cops-updater not available"), status=404)
            try:
                reply = updater_call(cfg, "/api/job-status", rid,
                                     timeout=10, method="GET")
            except UpdaterError as e:
                return self._send_json(api(
                    False, status="backend_failure", message=str(e)),
                    status=502)
            return self._send_json(api(
                reply.get("ok", False),
                {"job": (reply.get("data") or {}).get("job")},
                status="not_found",
                message=(reply.get("error") or {}).get("message") or ""))

        # --- profile-gated endpoints ----------------------------------------
        if not self._endpoint_allowed(path):
            return self._send_json(api(
                False, status="not_found",
                message="endpoint not enabled on profile '%s'" % cfg.profile),
                status=404)

        if path == "/api/v1/agent/user-activity":
            e = self.state.scheduler.get("user_activity")
            if e is None or e.get("age_s", 1e9) > 45:
                self.state.scheduler.register(
                    "user_activity",
                    lambda: ua_mod.collect_user_activity(cfg), "medium")
                e = self.state.scheduler.collect_now("user_activity")
            return self._send_json(api(
                e is not None and e.get("data") is not None,
                e["data"] if e else None,
                status="backend_failure",
                message=(e or {}).get("error") or "collection failed"))

        if path == "/api/v1/agent/user-lookup":
            username = params.get("username", "")
            return self._send_json(ul_mod.api_user_lookup(cfg, username))

        if path == "/api/v1/agent/directory-lookup":
            return self._send_json(ul_mod.api_directory_lookup(
                cfg,
                params.get("username", ""),
                params.get("uri", ""),
                params.get("base", ""),
                params.get("attrs", "")))

        if path == "/api/v1/vms":
            return self._send_json(virt_mod.api_vms(cfg))

        if path == "/api/v1/hardware" or \
                path.startswith("/api/v1/hardware/"):
            refresh = params.get("refresh") in ("1", "true", "yes")
            if path == "/api/v1/hardware":
                capability = None
            else:
                capability = path[len("/api/v1/hardware/"):]
                if capability not in hw_mod.HARDWARE_CAPABILITIES:
                    return self._send_json(api(
                        False, status="not_found",
                        message="unknown hardware capability '%s'"
                                % capability), status=404)
            return self._send_json(
                self._hardware_api(cfg, capability, refresh))

        if path == "/api/v1/slurm/identity":
            return self._send_json(slurm_mod.api_slurm_identity())
        if path == "/api/v1/slurm/identity-map":
            e = self.state.scheduler.get("slurm_identity_map")
            if e is None or e.get("age_s", 1e9) > 10:
                self.state.scheduler.register(
                    "slurm_identity_map",
                    lambda: (slurm_mod.api_slurm_identity_map() or {})
                    .get("data"), "slurm")
                e = self.state.scheduler.collect_now("slurm_identity_map")
            data = e["data"] if e else None
            return self._send_json(api(data is not None, data,
                                       status="backend_failure",
                                       message=(e or {}).get("error") or
                                       "collection failed"))

        # --- legacy structured endpoints (unchanged contracts) ---------------
        routes = {
            "/api/v1/health": lambda: system_mod.api_health(cfg),
            "/api/v1/system": system_mod.api_system,
            "/api/v1/cpu": lambda: api_wrap(
                self.state.cached("cpu", system_mod.api_cpu, 10)),
            "/api/v1/memory": lambda: api_wrap(
                self.state.cached("memory", system_mod.api_memory, 10)),
            "/api/v1/storage": lambda: api_wrap(
                self.state.cached("storage", system_mod.api_storage, 45)),
            "/api/v1/network": lambda: api_wrap(
                self.state.cached("network", system_mod.api_network, 10)),
            "/api/v1/gpu": system_mod.api_gpu,
            "/api/v1/processes": lambda: api_wrap(
                self.state.cached("processes", system_mod.api_processes, 45)),
            "/api/v1/users": lambda: api_wrap(
                self.state.cached("users", system_mod.api_users, 45)),
            "/api/v1/utilization": lambda: api_wrap(
                self.state.cached("utilization",
                                  system_mod.api_utilization, 10)),
            "/api/v1/telemetry": lambda: api_wrap(
                self.state.cached("utilization",
                                  system_mod.api_utilization, 10)),
            "/api/v1/inventory": lambda: api_wrap(
                self.state.cached("inventory",
                                  system_mod.api_inventory, 900)),
            "/api/v1/policy/violations":
                lambda: system_mod.api_policy_violations(cfg),
            "/api/v1/sel": system_mod.api_sel,
            "/api/v1/slurm/health": slurm_mod.api_slurm_health,
            "/api/v1/slurm/cluster_name": slurm_mod.api_slurm_cluster_name,
            "/api/v1/slurm/nodes": slurm_mod.api_slurm_nodes,
            "/api/v1/slurm/partitions": slurm_mod.api_slurm_partitions,
            "/api/v1/slurm/jobs": slurm_mod.api_slurm_jobs,
            "/api/v1/slurm/users": slurm_mod.api_slurm_users,
            "/api/v1/slurm/utilization": slurm_mod.api_slurm_utilization,
            "/api/v1/slurm/accounting": slurm_mod.api_slurm_accounting,
            "/api/v1/slurm/user_access": lambda:
                slurm_mod.api_slurm_user_access(
                    params.get("username", "")),
        }
        handler = routes.get(path)
        if handler is not None:
            try:
                return self._send_json(handler())
            except Exception as e:
                return self._send_json(api(
                    False, status="backend_failure", message=str(e)),
                    status=500)

        if path == "/api/v1/services":
            names = params.get("names")
            if names:
                names = [n for n in names.split(",") if n]
            return self._send_json(system_mod.api_services(names))

        if path == "/api/v1/snapshot":
            if not cfg.exporter_compat:
                return self._send_json(api(
                    False, status="not_found",
                    message="compat endpoint disabled"), status=404)
            return self._send_json(system_mod.api_snapshot(
                params.get("host", ""),
                params.get("profile") or params.get("type", "cpu")))

        m = re.match(r"^/api/v1/services/([A-Za-z0-9_.@-]{1,128})$", path)
        if m:
            return self._send_json(system_mod.api_service_detail(m.group(1)))
        m = re.match(r"^/api/v1/slurm/jobs/([0-9_]+)/script$", path)
        if m:
            if not self.state.token_ok(self.headers):
                return self._send_json(api(
                    False, status="authorization",
                    message="job script requires X-COPS-Token"), status=403)
            return self._send_json(slurm_mod.api_slurm_job_script(m.group(1)))
        m = re.match(r"^/api/v1/slurm/jobs/([0-9_]+)$", path)
        if m:
            return self._send_json(slurm_mod.api_slurm_job(m.group(1)))
        return self._send_json(api(False, status="not_found",
                                   message="unknown endpoint"), status=404)

    def _hardware_api(self, cfg, capability, refresh):
        """In-band hardware endpoint backed by a cached provider chain."""
        col = getattr(self.state, "hw_collector", None)
        if col is None:
            col = hw_mod.HardwareCollector(cfg)
            self.state.hw_collector = col
        return col.api(capability=capability, force=refresh)

    def _api_agent_summary(self):
        cfg = self.state.cfg
        ident = self.state.identity()
        return api(True, {
            "agent_id": ident.get("agent_id"),
            "service": "cops-agent",
            "version": cfg.version,
            "api_version": "v1",
            "schema_version": SCHEMA_VERSION,
            "profile": cfg.profile,
            "hostname": (ident.get("os") or {}).get("hostname"),
            "uptime_s": round(time.time() - _STARTED_AT, 1),
            "time": now_iso(),
        })

    def _api_agent_health(self):
        return api(True, self.state.health())

    # -- POST -------------------------------------------------------------------
    def do_POST(self):
        if not _is_allowed(self.client_address[0],
                           self.state.allowed_networks):
            self.send_error(403, "Forbidden")
            return
        path = self.path.split("?", 1)[0].rstrip("/")

        # --- Agent Mode privileged actions -------------------------------------
        if path == "/api/self-update":
            return self._handle_self_update()
        m = re.match(r"^/api/v1/agent/actions/(update|reboot|shutdown|set-profile)$", path)
        if m:
            return self._handle_agent_action(m.group(1))
        m = re.match(r"^/api/v1/vm/([A-Za-z0-9._\-]{1,128})/"
                     r"(start|shutdown|stop|reset)$", path)
        if m:
            return self._handle_vm_action(m.group(1), m.group(2))

        # --- legacy token-gated actions (unchanged) -----------------------------
        m = re.match(r"^/api/v1/slurm/nodes/([A-Za-z0-9._\-]{1,256})/"
                     r"(drain|resume)$", path)
        is_sel_clear = path == "/api/v1/sel/clear"
        is_power = path == "/api/v1/hardware/power"
        if not m and not is_sel_clear and not is_power:
            return self._send_json(api(False, status="not_found",
                                       message="unknown endpoint"), status=404)
        if not self.state.action_authenticated(self):
            return self._send_json(api(
                False, status="authorization",
                message="action endpoints require X-COPS-Token or mTLS"),
                status=403)
        if is_sel_clear:
            try:
                return self._send_json(system_mod.api_sel_clear())
            except Exception as e:
                return self._send_json(api(
                    False, status="backend_failure", message=str(e)),
                    status=500)
        if is_power:
            body = self._read_body()
            action = ""
            if isinstance(body, dict):
                action = str(body.get("action", ""))[:16]
            try:
                ok, data, detail = hw_mod.ipmi_chassis_power(action)
            except Exception as e:
                return self._send_json(api(
                    False, status="backend_failure", message=str(e)),
                    status=500)
            fail_state = (data or {}).get("state") or "command_failed"
            return self._send_json(api(
                ok, data,
                status="" if ok else fail_state,
                message="" if ok else (detail or "power action failed")))
        node, action = m.group(1), m.group(2)
        reason = ""
        body = self._read_body()
        if isinstance(body, dict):
            reason = str(body.get("reason", ""))[:128]
        try:
            if action == "drain":
                return self._send_json(slurm_mod.api_slurm_drain(node, reason))
            return self._send_json(slurm_mod.api_slurm_resume(node))
        except Exception as e:
            return self._send_json(api(False, status="backend_failure",
                                       message=str(e)), status=500)

    def _handle_agent_action(self, action):
        """Validated Agent Mode action → fixed cops-updater operation."""
        cfg = self.state.cfg
        if not updater_available(cfg):
            return self._send_json(api(
                False, status="unsupported",
                message="cops-updater not available on this host"),
                status=404)
        operation, updater_path = _ACTION_OPS[action]
        authenticated = self.state.action_authenticated(self)
        body = self._read_body() or {}
        ok, status, message, request_id = self.state.validator.validate(
            operation, body, self.state.identity(),
            authenticated=authenticated)
        if not ok:
            return self._send_json(api(
                False, status=status, message=message,
            ), status=403 if status == "authorization" else 400)
        # The updater re-validates the forwarded body — it needs the
        # same freshness/target fields the original request carried.
        params = {"operation": operation,
                  "issued_at": time.time(),
                  "expires_at": time.time() + 120}
        if action == "set-profile":
            params["profile"] = body.get("profile")
            # A profile assignment is a clean reprovision on the node —
            # the dispatch may pin the exact version to reinstall plus
            # the proven edge/repo-key so the wheel fetch is reachable.
            for k in ("desired_version", "server", "repo_key",
                      "edge_ip"):
                if body.get(k):
                    params[k] = body.get(k)
            params["clean"] = True
        if action == "update":
            for k in ("desired_version", "server", "repo_key",
                      "edge_ip", "release_id", "wheel_sha256"):
                if body.get(k):
                    params[k] = body.get(k)
            if body.get("clean"):
                params["clean"] = True
            if body.get("profile"):
                params["profile"] = body.get("profile")
        try:
            reply = self.state.updater_call(updater_path, request_id,
                                            timeout=30, params=params)
        except UpdaterError as e:
            return self._send_json(api(False, status="backend_failure",
                                       message=str(e)), status=502)
        accepted = (reply.get("data") or {}).get("accepted") or \
            reply.get("accepted") or reply.get("ok")
        return self._send_json(api(
            bool(accepted),
            {"request_id": request_id, "operation": operation,
             "accepted": bool(accepted), "state": "DISPATCHED" if accepted
             else "REJECTED"},
            status="command_failed" if not accepted else "",
            message=(reply.get("error") or {}).get("message") or ""),
            status=200 if accepted else 502)

    def _handle_self_update(self):
        """/api/self-update — the agent's own update request.

        Delegates the privileged work to the local cops-updater: the agent
        never runs package operations itself.  The updater stages the pip
        install, restarts the agent, and verifies recovery — the reply's
        request_id can be polled via /api/v1/agent/action-status.
        """
        cfg = self.state.cfg
        if not updater_available(cfg):
            return self._send_json(api(
                False, status="unsupported",
                message="cops-updater not available on this host"),
                status=404)
        authenticated = self.state.action_authenticated(self)
        body = self._read_body() or {}
        request_id = body.get("request_id") or \
            "self-%d" % int(time.time())
        ok, status, message, request_id = self.state.validator.validate(
            "agent.update", {**body, "request_id": request_id},
            self.state.identity(), authenticated=authenticated)
        if not ok:
            return self._send_json(api(
                False, status=status, message=message,
            ), status=403 if status == "authorization" else 400)
        params = {"operation": "agent.update",
                  "issued_at": time.time(),
                  "expires_at": time.time() + 120}
        if body.get("desired_version"):
            params["desired_version"] = body.get("desired_version")
        try:
            reply = self.state.updater_call("/api/update-agent", request_id,
                                            timeout=30, params=params)
        except UpdaterError as e:
            return self._send_json(api(False, status="backend_failure",
                                       message=str(e)), status=502)
        accepted = (reply.get("data") or {}).get("accepted") or \
            reply.get("accepted") or reply.get("ok")
        return self._send_json(api(
            bool(accepted),
            {"request_id": request_id, "operation": "agent.update",
             "accepted": bool(accepted),
             "version": cfg.version},
            status="command_failed" if not accepted else "",
            message=(reply.get("error") or {}).get("message") or ""),
            status=200 if accepted else 502)

    def _handle_vm_action(self, vm_name, action):
        """Validated VM control → provider fixed operation (virt_host collector)."""
        cfg = self.state.cfg
        if not cfg.collector_enabled("virt_host"):
            return self._send_json(api(
                False, status="not_found",
                message="vm control requires the virt_host collector"),
                status=404)
        authenticated = self.state.action_authenticated(self)
        body = self._read_body() or {}
        ok, status, message, request_id = self.state.validator.validate(
            _VM_OPS[action], body, self.state.identity(),
            authenticated=authenticated)
        if not ok:
            return self._send_json(api(False, status=status, message=message),
                                   status=403 if status == "authorization"
                                   else 400)
        return self._send_json(virt_mod.api_vm_action(
            cfg, vm_name, _VM_OPS[action]))

    def log_message(self, fmt, *args):
        pass


def api_wrap(env):
    """Cached collectors return the whole envelope; wrap defensively."""
    if isinstance(env, dict) and "ok" in env:
        return env
    return api(env is not None, env, status="backend_failure",
               message="collection failed")


_STARTED_AT = time.time()


class ReusableTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    """Threaded so slow collectors (the 240s probe, Slurm batch) don't
    serialize against quick /api/v1/* reads."""
    allow_reuse_address = True
    daemon_threads = True


def _selfheal_identity(cfg):
    """cert/key pair on disk is inconsistent (KEY_VALUES_MISMATCH) — a
    partial re-enroll or clobbered write leaves the agent unable to serve
    AND unable to heartbeat (the same pair is the mTLS client identity).
    Re-enroll once with the stored repo key to get a fresh pair.  Returns
    True when a new pair was fetched."""
    try:
        import subprocess
    except Exception:
        return False
    agent_bin = None
    for cand in (os.path.join(os.path.dirname(sys.argv[0]), "cops-agent"),
                 os.path.join(os.path.dirname(sys.executable),
                              "cops-agent"),
                 "/usr/bin/cops-agent", "/usr/local/bin/cops-agent"):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            agent_bin = cand
            break
    if not agent_bin:
        return False
    # Candidate edge URLs: configured server first, then the repo file's
    # recorded edge — a stale agent.yml server must not block the heal.
    from .heartbeat import _edge_from_repo
    servers = []
    for cand in (getattr(cfg, "server", "") or "", _edge_from_repo()):
        cand = cand.rstrip("/")
        if cand and cand not in servers:
            servers.append(cand)
    profile = getattr(cfg, "profile", "") or "auto"
    for server in servers:
        try:
            rc = subprocess.call(
                [agent_bin, "setup", profile, "--server", server,
                 "--non-interactive"],
                stdout=sys.stderr, stderr=sys.stderr)
            if rc == 0:
                return True
        except Exception as e:
            sys.stderr.write("identity self-heal failed: %s\n" % e)
            return False
    return False


def build_server(cfg, scheduler):
    """Create the listening server (TLS-wrapped when enrolled)."""
    state = AgentState(cfg, scheduler)
    server = ReusableTCPServer((cfg.address, cfg.port), RequestHandler)
    server.agent_state = state
    if cfg.has_mtls() and cfg.tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        try:
            ctx.load_cert_chain(cfg.cert_file, cfg.key_file)
        except ssl.SSLError:
            sys.stderr.write(
                "agent certificate/key mismatch — attempting one "
                "self-heal re-enrollment\n")
            if not _selfheal_identity(cfg):
                raise
            ctx.load_cert_chain(cfg.cert_file, cfg.key_file)
        ctx.load_verify_locations(cfg.ca_file)
        # The management CA is a second trust root — the COPS backend's
        # client cert is issued by it, so management calls verify here
        # while still being distinguishable from node certs by issuer CN.
        from . import mgmt_ca
        mgmt = mgmt_ca.ensure_mgmt_ca(cfg, quiet=True)
        if mgmt:
            try:
                ctx.load_verify_locations(mgmt)
            except Exception as e:
                sys.stderr.write("cops-agent: could not load "
                                 "management CA %s: %s\n" % (mgmt, e))
        state._local_cert_fp = mgmt_ca.local_cert_fingerprint(cfg)
        ctx.verify_mode = (ssl.CERT_REQUIRED if cfg.tls_required
                           else ssl.CERT_OPTIONAL)
        server.socket = ctx.wrap_socket(server.socket, server_side=True)
        sys.stderr.write("cops-agent: TLS enabled (mtls=%s)\n"
                         % ("required" if cfg.tls_required else "optional"))
    return server

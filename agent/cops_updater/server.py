"""cops-updater request handler and route table.

HTTPS+mTLS daemon on :3837.  Replaces the cops-privd Unix-socket broker:
the COPS backend now drives privileged operations directly over the
enrolled mTLS channel, and the local agent reaches the same endpoints on
loopback for /api/self-update.

    GET  /api/health                  liveness + installed versions
    GET  /api/version                 version/build
    GET  /api/job-status?request_id=  job record (persistent)
    POST /api/update-agent            stage pip update of cops-agent
    POST /api/update-updater          stage pip self-update
    POST /api/host-reboot             systemctl reboot
    POST /api/host-shutdown           systemctl poweroff
    POST /api/agent/set-profile       cops-agent setup <profile>

Authentication is mTLS with a ROLE split:

    * issuer CN "COPS Management CA"  -> role "management": the COPS
      backend — may drive any operation.
    * peer fingerprint == this node's own enrolled certificate
      -> role "self": the local agent on loopback — may call
      update-agent (the /api/self-update path) and read job-status.
    * any other certificate -> denied.  An agent cert from another node
      is NOT a management credential.

The management CA is a separate trust root distributed via the
enrollment reply and GET /api/v1/agents/mgmt-ca; when the local copy is
absent the updater fetches it from the enrolled edge over the
agent-CA-verified channel (self-healing).  COPS_UPDATER_LEGACY_PEER_CA=1
is a deprecated escape hatch that treats any agent-CA-signed peer as
management — for migration only.

Request bodies are validated by cops_agent.actions.ActionValidator:
request_id, target binding, expiry, replay defense.
"""

import hashlib
import http.server
import json
import os
import re
import socketserver
import ssl
import sys
import time
import urllib.request
from urllib.parse import urlparse, parse_qs

from . import UPDATER_PORT, JOBS_DIR, __version__
from .jobs import (OPERATIONS, _canon_profile, job_state, load_job,
                   save_job, stage_uninstall, stage_update, run_operation)

_STARTED_AT = time.time()

MGMT_CA_FILE = os.environ.get("COPS_MGMT_CA_FILE",
                              "/etc/cops-agent/mgmt-ca.crt")
MGMT_ISSUER_CN = "COPS Management CA"
LEGACY_PEER_CA = os.environ.get("COPS_UPDATER_LEGACY_PEER_CA", "") == "1"
# Operations the node's own agent cert may invoke on loopback.
SELF_OPS = {"/api/update-agent", "/api/job-status"}


def _load_cfg(config_path=None):
    """The updater shares the agent's on-disk config — same edge server,
    same mTLS identity."""
    from cops_agent.config import AgentConfig
    return AgentConfig(path=config_path)


def _local_cert_fingerprint(cfg):
    from cops_agent import mgmt_ca
    return mgmt_ca.local_cert_fingerprint(cfg)


def _peer_role(handler):
    """Classify the TLS peer: 'management', 'self', or '' (denied)."""
    from cops_agent import mgmt_ca
    return mgmt_ca.peer_role(
        getattr(handler, "_peer_cert", None),
        getattr(handler, "_peer_cert_der", None),
        local_cert_fp=getattr(handler.server, "_local_cert_fp", ""),
        legacy_peer_ca=LEGACY_PEER_CA)


def _peer_authenticated(handler):
    """True when the peer presented a cert we can assign a role to."""
    return bool(_peer_role(handler))


def _ensure_mgmt_ca(cfg):
    from cops_agent import mgmt_ca
    return mgmt_ca.ensure_mgmt_ca(cfg)


def _update_in_flight():
    """One update at a time — a second request while a unit is open is
    refused rather than queued on top of a running pip install."""
    try:
        for name in os.listdir(JOBS_DIR):
            if not name.endswith(".json"):
                continue
            try:
                with open(os.path.join(JOBS_DIR, name), "r",
                          encoding="utf-8") as f:
                    rec = json.load(f)
            except (OSError, ValueError):
                continue
            if rec.get("state") in ("queued", "running") and \
                    (str(rec.get("op", "")).endswith(".update") or
                     rec.get("op") == "agent.uninstall"):
                return rec
    except OSError:
        pass
    return None


def _installed_version(package):
    try:
        import importlib.metadata as md
        return md.version(package)
    except Exception:
        return ""


def api(ok, data=None, status="", message=""):
    """Uniform COPS API envelope — same shape as cops_agent.util.api so
    management-side parsing (output$data$…, output$error$message) works
    unchanged on either port."""
    return {"ok": bool(ok), "data": data,
            "error": None if ok else {"status": status or "failed",
                                      "message": message or "request failed",
                                      "detail": None}}


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "cops-updater/%s" % __version__
    protocol_version = "HTTP/1.1"

    def setup(self):
        http.server.BaseHTTPRequestHandler.setup(self)
        try:
            self._peer_cert = self.request.getpeercert()
        except Exception:
            self._peer_cert = None
        try:
            self._peer_cert_der = self.request.getpeercert(
                binary_form=True)
        except Exception:
            self._peer_cert_der = None

    def log_message(self, fmt, *args):
        sys.stderr.write("cops-updater: %s - %s\n"
                         % (self.client_address[0], fmt % args))

    def _send_json(self, payload, status=200):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_body(self):
        try:
            n = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            n = 0
        if n <= 0 or n > 65536:
            return {}
        raw = self.rfile.read(n)
        try:
            return json.loads(raw.decode("utf-8"))
        except ValueError:
            return {}

    def _edge_ip(self, body):
        """Dispatch body wins, then the startup-cached cfg.  When both are
        empty, reload the config file once — the agent may have persisted
        edge_ip after this daemon started (install ordering race), and a
        stale empty value strands every package fetch on an unresolvable
        index hostname."""
        ip = str(body.get("edge_ip") or "").strip()
        if not re.match(r"^\d+\.\d+\.\d+\.\d+$", ip):
            ip = str(getattr(self.server.cfg, "edge_ip", "") or "").strip()
        if not re.match(r"^\d+\.\d+\.\d+\.\d+$", ip):
            try:
                fresh = _load_cfg()
                cand = str(getattr(fresh, "edge_ip", "") or "").strip()
                if re.match(r"^\d+\.\d+\.\d+\.\d+$", cand):
                    self.server.cfg.edge_ip = ip = cand
            except Exception:
                pass
        if not re.match(r"^\d+\.\d+\.\d+\.\d+$", ip):
            return ""
        return ip

    # -- GET ------------------------------------------------------------------

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path.rstrip("/") or "/"
        params = parse_qs(parsed.query)

        if path == "/api/health":
            return self._send_json(api(True, {
                "status": "ok",
                "version": __version__,
                "uptime_s": round(time.time() - _STARTED_AT, 1),
                "agent_version": _installed_version("cops-agent") or
                self.server.cfg.version,
            }))
        if path == "/api/version":
            return self._send_json(api(True, {
                "version": __version__,
                "api_version": "v1",
            }))
        if path == "/api/job-status":
            if _peer_role(self) not in ("management", "self"):
                return self._send_json(api(
                    False, status="authorization",
                    message="management or local agent certificate "
                            "required"), status=403)
            rid = (params.get("request_id") or [""])[0]
            job = job_state(rid) if rid else None
            if job is None:
                return self._send_json(api(
                    False, status="not_found",
                    message="unknown request_id"), status=404)
            return self._send_json(api(True, {"job": job}))
        return self._send_json(api(False, status="not_found",
                                   message="unknown endpoint"), status=404)

    # -- POST -----------------------------------------------------------------

    def do_POST(self):
        path = urlparse(self.path).path.rstrip("/")
        body = self._read_body()
        if not isinstance(body, dict):
            body = {}

        ops = {
            "/api/update-agent": "agent.update",
            "/api/update-updater": "updater.update",
            "/api/host-reboot": "host.reboot",
            "/api/host-shutdown": "host.shutdown",
            "/api/agent/set-profile": "agent.set_profile",
            "/api/agent/uninstall": "agent.uninstall",
        }
        operation = ops.get(path)
        if operation is None:
            return self._send_json(api(
                False, status="not_found", message="unknown endpoint"),
                status=404)

        # Role gate: privileged ops require the management identity; the
        # node's own cert only reaches update-agent (the self-update path
        # the agent delegates on loopback).
        role = _peer_role(self)
        if role != "management" and not (
                role == "self" and path in SELF_OPS):
            return self._send_json(api(
                False, status="authorization",
                message="operation requires the COPS management "
                        "identity"), status=403)

        # Idempotency BEFORE the replay check (G4): a repeated update
        # request_id returns its existing job — management retries and
        # desired-state re-dispatches never double-install.
        rid_hint = str(body.get("request_id") or "")
        if operation in ("agent.update", "updater.update",
                         "agent.set_profile", "agent.uninstall") and rid_hint:
            prior = load_job(rid_hint)
            if prior is not None:
                return self._send_json(api(
                    True, {"request_id": rid_hint,
                           "operation": operation, "accepted": True,
                           "idempotent": True,
                           "state": (prior.get("stage") or
                                     prior.get("state") or "QUEUED"),
                           "job": prior}))

        ok, status, message, request_id = self.server.validator.validate(
            operation, body, self.server.identity(),
            authenticated=_peer_authenticated(self))
        if not ok:
            return self._send_json(api(
                False, status=status, message=message),
                status=403 if status == "authorization" else 400)

        if operation in ("agent.update", "updater.update",
                         "agent.set_profile", "agent.uninstall"):
            package = ("cops-agent" if operation == "agent.update"
                       else "cops-updater" if operation == "updater.update"
                       else "cops-agent")
            open_job = _update_in_flight()
            if open_job and open_job.get("request_id") != request_id:
                return self._send_json(api(
                    False, status="update_busy",
                    message="update %s already in flight"
                    % open_job.get("request_id")), status=409)
            # The dispatch's server is authoritative — agent.yml can carry
            # a stale edge value until the heartbeat self-heal rewrites it.
            srv = str(body.get("server") or "").strip() or \
                self.server.cfg.server
            if operation == "agent.uninstall":
                # Destructive lifecycle op — management identity only (it
                # is deliberately absent from SELF_OPS).  The transient
                # unit removes units, packages, credentials and state.
                result = stage_uninstall(request_id)
            elif operation == "agent.set_profile":
                # A profile assignment is a clean REPROVISION on the node:
                # remove the installed package + runtime state, reinstall
                # the desired version, then `setup <profile>` locks the
                # role — never an in-place reconfigure.  The version to
                # reinstall comes from the dispatch (management knows the
                # fleet's desired release); the local dist-info is the
                # same-version fallback.
                canon, perr = _canon_profile(body.get("profile"))
                if perr or not canon:
                    return self._send_json(api(
                        False, status="invalid_request",
                        message=perr or "profile required"), status=400)
                ver = str(body.get("desired_version") or "").strip() or \
                    _installed_version("cops-agent")
                if not ver:
                    # Nothing to reinstall — degrade to the in-place
                    # setup path (enrolled node, no package metadata).
                    result = run_operation(
                        operation, request_id,
                        params={"profile": canon})
                else:
                    result = stage_update(
                        request_id, "cops-agent", ver, srv,
                        repo_key=str(body.get("repo_key") or ""),
                        edge_ip=self._edge_ip(body),
                        release_id=str(body.get("release_id") or ""),
                        parent_request_id=str(
                            body.get("parent_request_id") or ""),
                        clean=True, profile=canon)
            else:
                result = stage_update(
                    request_id, package,
                    body.get("desired_version") or body.get("version"),
                    srv, repo_key=str(body.get("repo_key") or ""),
                    edge_ip=self._edge_ip(body),
                    release_id=str(body.get("release_id") or ""),
                    wheel_sha256=str(body.get("wheel_sha256") or ""),
                    parent_request_id=str(
                        body.get("parent_request_id") or ""),
                    clean=bool(body.get("clean")),
                    profile=str(body.get("profile") or ""))
        else:
            result = run_operation(operation, request_id)

        accepted = result.get("accepted") or result.get("ok")
        return self._send_json(api(
            bool(accepted),
            {"request_id": request_id, "operation": operation,
             "accepted": bool(accepted),
             "state": "DISPATCHED" if accepted else "REJECTED"},
            status="command_failed" if not accepted else "",
            message=result.get("error") or ""),
            status=200 if accepted else 502)


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def _identity(cfg):
    """Target-binding identity for the validator — reuse the agent's
    agent_id + hostname so `target` matches either."""
    ident = {"os": {}}
    try:
        import socket
        ident["os"]["hostname"] = socket.gethostname()
        ident["os"]["fqdn"] = socket.getfqdn()
    except Exception:
        pass
    try:
        from cops_agent.collectors.identity import _agent_id
        aid = _agent_id(cfg)
        if aid:
            ident["agent_id"] = aid
    except Exception:
        pass
    return ident


def build_server(config_path=None, address="", port=None):
    cfg = _load_cfg(config_path)
    srv = Server((address or "0.0.0.0", port or UPDATER_PORT), Handler)
    srv.cfg = cfg
    srv._identity_cache = _identity(cfg)
    srv.identity = lambda: srv._identity_cache
    from cops_agent.actions import ActionValidator
    srv.validator = ActionValidator(
        cfg, replay_path=os.path.join(JOBS_DIR, "seen-requests.json"))
    if cfg.has_mtls() and cfg.tls:
        srv._local_cert_fp = _local_cert_fingerprint(cfg)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cfg.cert_file, cfg.key_file)
        ctx.load_verify_locations(cfg.ca_file)
        mgmt_ca = _ensure_mgmt_ca(cfg)
        if mgmt_ca:
            try:
                ctx.load_verify_locations(mgmt_ca)
            except Exception as e:
                sys.stderr.write("cops-updater: could not load "
                                 "management CA %s: %s\n" % (mgmt_ca, e))
        else:
            sys.stderr.write(
                "cops-updater: no management CA — management-role peers "
                "cannot verify until /etc/cops-agent/mgmt-ca.crt is "
                "delivered (enrollment or edge fetch)\n")
        # Client certs optional at transport — _peer_role() classifies
        # them per-request, so the agent's own loopback health probes
        # work pre-enrollment.
        ctx.verify_mode = ssl.CERT_OPTIONAL
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    return srv


def main(config_path=None, address="", port=None):
    os.makedirs(JOBS_DIR, exist_ok=True)
    srv = build_server(config_path=config_path, address=address, port=port)
    sys.stderr.write("cops-updater %s listening on :%d (mtls=%s)\n"
                     % (__version__, srv.server_address[1],
                        bool(srv.cfg.has_mtls() and srv.cfg.tls)))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0

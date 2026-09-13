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

Authentication is mTLS — the peer must present a certificate signed by
the COPS CA (same identity the agent uses).  Request bodies are
validated by cops_agent.actions.ActionValidator: request_id, target
binding, expiry, replay defense.
"""

import http.server
import json
import os
import re
import socketserver
import ssl
import sys
import time
from urllib.parse import urlparse, parse_qs

from . import UPDATER_PORT, JOBS_DIR, __version__
from .jobs import (OPERATIONS, job_state, load_job, save_job,
                   stage_update, run_operation)

_STARTED_AT = time.time()


def _load_cfg(config_path=None):
    """The updater shares the agent's on-disk config — same edge server,
    same mTLS identity."""
    from cops_agent.config import AgentConfig
    return AgentConfig(path=config_path)


def _peer_authenticated(handler):
    """True when the client presented a CA-signed certificate."""
    cert = getattr(handler, "_peer_cert", None)
    return bool(cert)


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
                    str(rec.get("op", "")).endswith(".update"):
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
            if not _peer_authenticated(self):
                return self._send_json(api(
                    False, status="authorization",
                    message="mTLS client certificate required"), status=403)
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
        }
        operation = ops.get(path)
        if operation is None:
            return self._send_json(api(
                False, status="not_found", message="unknown endpoint"),
                status=404)

        ok, status, message, request_id = self.server.validator.validate(
            operation, body, self.server.identity(),
            authenticated=_peer_authenticated(self))
        if not ok:
            return self._send_json(api(
                False, status=status, message=message),
                status=403 if status == "authorization" else 400)

        if operation in ("agent.update", "updater.update"):
            package = ("cops-agent" if operation == "agent.update"
                       else "cops-updater")
            open_job = _update_in_flight()
            if open_job and open_job.get("request_id") != request_id:
                return self._send_json(api(
                    False, status="conflict",
                    message="update %s already in flight"
                    % open_job.get("request_id")), status=409)
            # The dispatch's server is authoritative — agent.yml can carry
            # a stale edge value until the heartbeat self-heal rewrites it.
            srv = str(body.get("server") or "").strip() or \
                self.server.cfg.server
            result = stage_update(
                request_id, package,
                body.get("desired_version") or body.get("version"),
                srv, repo_key=str(body.get("repo_key") or ""))
        else:
            params = None
            if operation == "agent.set_profile":
                params = {"profile": body.get("profile")}
            result = run_operation(operation, request_id, params=params)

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
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cfg.cert_file, cfg.key_file)
        ctx.load_verify_locations(cfg.ca_file)
        # Client certs optional at transport — _peer_authenticated()
        # enforces them on authenticated endpoints, so the agent's own
        # loopback health probes work pre-enrollment.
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

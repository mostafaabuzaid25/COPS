"""Typed, read-only Proxmox API boundary. No host changes or discovery on import.

Not registered in the existing COPS application until its identity and RBAC
integration has been implemented. Credentials must be provisioned server-side.
"""
import json
import re
import ssl
import time
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlsplit
from urllib.request import Request, build_opener, HTTPSHandler, HTTPRedirectHandler


class AdapterError(Exception):
    def __init__(self, code, status=None):
        super().__init__(code)
        self.code, self.status = code, status


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # Never forward the PVE token to a redirected origin.
        return None


class ProxmoxAdapter:
    CAPABILITY = "appliance.proxmox.read"
    OPERATIONS = {
        "version": "/version",
        "nodes": "/nodes",
        "resources": "/cluster/resources",
        "cluster_status": "/cluster/status",
        "ha_resources": "/cluster/ha/resources",
        "node_status": "/nodes/{node}/status",
        "virtual_machines": "/nodes/{node}/qemu",
        "containers": "/nodes/{node}/lxc",
        "storage": "/nodes/{node}/storage",
        "task_status": "/nodes/{node}/tasks/{task}/status",
    }

    def __init__(self, endpoint, token_id, token_secret, authorize, audit,
                 allowed_nodes, ca_file=None, timeout=5, max_bytes=2_000_000,
                 transport=None):
        url = urlsplit(endpoint)
        if (url.scheme != "https" or not url.hostname or url.username or
                url.password or url.query or url.fragment or
                url.path.rstrip("/")):
            raise ValueError("endpoint must be an HTTPS origin")
        # Validate the port now, before any request.
        url.port
        if not re.fullmatch(r"[A-Za-z0-9_.@-]+![A-Za-z0-9_.-]+", token_id):
            raise ValueError("invalid token ID")
        if not token_secret or any(ord(c) < 33 or ord(c) > 126 for c in token_secret):
            raise ValueError("invalid token secret")
        if not 0 < timeout <= 30 or not 0 < max_bytes <= 10_000_000:
            raise ValueError("invalid request bounds")
        if not callable(authorize) or not callable(audit):
            raise ValueError("authorization and audit callbacks required")
        self.endpoint = endpoint.rstrip("/")
        self._authorization = "PVEAPIToken=" + token_id + "=" + token_secret
        self.authorize, self.audit = authorize, audit
        self.allowed_nodes = frozenset(allowed_nodes)
        if not self.allowed_nodes or any(not self._node_valid(n) for n in self.allowed_nodes):
            raise ValueError("explicit valid node allowlist required")
        self.timeout, self.max_bytes = timeout, max_bytes
        self._opener = build_opener(NoRedirect(), HTTPSHandler(
            context=ssl.create_default_context(cafile=ca_file)))
        self._transport = transport or self._request

    @staticmethod
    def _node_valid(node):
        return isinstance(node, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}", node)

    def _request(self, path):
        req = Request(self.endpoint + "/api2/json" + path, headers={
            "Authorization": self._authorization, "Accept": "application/json"})
        try:
            with self._opener.open(req, timeout=self.timeout) as response:
                raw = response.read(self.max_bytes + 1)
        except HTTPError as exc:
            status = exc.code
            exc.close()
            raise AdapterError("upstream_http_error", status) from None
        except (URLError, TimeoutError, OSError):
            raise AdapterError("upstream_unavailable") from None
        if len(raw) > self.max_bytes:
            raise AdapterError("upstream_response_too_large")
        try:
            result = json.loads(raw)
        except (ValueError, UnicodeError):
            raise AdapterError("upstream_invalid_json") from None
        if not isinstance(result, dict) or "data" not in result:
            raise AdapterError("upstream_invalid_envelope")
        return result["data"]

    def read(self, operation, actor, node=None, task=None):
        started = time.monotonic()
        outcome = "denied"
        try:
            # Called on every request; never cache a permission decision.
            if not self.authorize(actor, self.CAPABILITY):
                raise AdapterError("forbidden", 403)
            if operation not in self.OPERATIONS:
                raise AdapterError("unsupported_operation", 400)
            path = self.OPERATIONS[operation]
            if "{node}" in path:
                if not self._node_valid(node) or node not in self.allowed_nodes:
                    raise AdapterError("target_not_allowed", 403)
                path = path.replace("{node}", quote(node, safe=""))
            elif node is not None:
                raise AdapterError("unexpected_target", 400)
            if "{task}" in path:
                # UPID must belong to the validated node; it is one URL segment.
                if (not isinstance(task, str) or len(task) > 1024 or
                        not task.startswith("UPID:" + node + ":") or
                        any(ord(c) < 33 or ord(c) > 126 for c in task) or
                        "/" in task or "\\" in task):
                    raise AdapterError("invalid_task", 400)
                path = path.replace("{task}", quote(task, safe=""))
            elif task is not None:
                raise AdapterError("unexpected_task", 400)
            result = self._transport(path)
            outcome = "success"
            return result
        except AdapterError as exc:
            outcome = exc.code
            raise
        finally:
            # Never record tokens, response bodies or unvalidated operator input.
            self.audit({"operation": operation if operation in self.OPERATIONS else "unknown",
                        "node": node if node in self.allowed_nodes else None,
                        "outcome": outcome,
                        "duration_ms": round((time.monotonic() - started) * 1000)})

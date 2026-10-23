"""Client for the cops-updater daemon.

The agent reaches root operations ONLY through this client: a typed JSON
request over loopback HTTPS (127.0.0.1:3837) authenticated by the agent's
own mTLS certificate.  No shell strings ever cross this boundary — just
an operation name, request id, and a small fixed parameter set.

The same API is exposed on the node address for the COPS backend; this
client is the agent-side (loopback) half.
"""

import json
import socket
import ssl
from urllib.request import Request, urlopen
from urllib.parse import urlencode


class UpdaterError(Exception):
    pass


def updater_available(cfg):
    """Cheap liveness: TCP connect to the updater port on loopback."""
    port = int(getattr(cfg, "updater_port", 3837) or 3837)
    try:
        s = socket.create_connection(("127.0.0.1", port), timeout=2)
        s.close()
        return True
    except OSError:
        return False


def _ctx(cfg):
    ctx = ssl.create_default_context(ssl.Purpose.SERVER_AUTH)
    if cfg.ca_file:
        ctx.load_verify_locations(cfg.ca_file)
    if cfg.cert_file and cfg.key_file:
        try:
            ctx.load_cert_chain(cfg.cert_file, cfg.key_file)
        except ssl.SSLError:
            pass
    ctx.check_hostname = False
    return ctx


def call(cfg, path, request_id=None, timeout=30, params=None, method="GET"):
    """Invoke an updater endpoint.  Returns the reply dict."""
    port = int(getattr(cfg, "updater_port", 3837) or 3837)
    url = "https://127.0.0.1:%d%s" % (port, path)
    data = None
    if method == "POST":
        body = dict(params or {})
        if request_id:
            body["request_id"] = request_id
        data = json.dumps(body).encode("utf-8")
    else:
        if request_id:
            url += "?" + urlencode({"request_id": request_id})
    req = Request(url, data=data, method=method)
    try:
        with urlopen(req, context=_ctx(cfg), timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except Exception as e:
        raise UpdaterError(str(e))


def update_agent(cfg, request_id, desired_version=None, timeout=30,
                 clean=False, profile=""):
    """Ask the updater to stage a pip update of cops-agent.

    ``clean`` + ``profile`` turn the job into a reprovision — uninstall,
    purge runtime state (agent_id survives), reinstall the version, then
    ``setup <profile>``.
    """
    params = {"operation": "agent.update"}
    if desired_version:
        params["desired_version"] = str(desired_version)
    if clean:
        params["clean"] = True
    if profile:
        params["profile"] = str(profile)
    return call(cfg, "/api/update-agent", request_id, timeout=timeout,
                params=params, method="POST")


def job_status(cfg, request_id, timeout=10):
    """Fetch the updater's persistent job record."""
    return call(cfg, "/api/job-status", request_id, timeout=timeout)

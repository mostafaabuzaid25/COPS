"""Management heartbeat loop.

The agent posts a small management record to the COPS Agent Registry:

    POST {server}/api/v1/agents/heartbeat

Payload: identity/lifecycle fields only — never full telemetry (COPS pulls
telemetry separately).  When the response carries ``desired_state`` the
agent runs the SAME authenticated update flow as a direct dispatch — there
is no second updater.

Transport: mTLS when enrolled (cert+key+CA present), else plain HTTP with
the enrollment token as bearer credential so the registry can place the
agent in "enrollment pending".
"""

import json
import random
import ssl
import sys
import threading
import time
import urllib.request

from . import __version__


def heartbeat_payload(cfg, identity_fn, health_fn):
    ident = identity_fn() or {}
    health = health_fn() or {}
    os_ident = ident.get("os") or {}
    asset = ident.get("asset") or {}
    addrs = []
    for iface in ((ident.get("network") or {}).get("interfaces") or []):
        for a in iface.get("addresses") or []:
            if (a.get("family") == "inet" and
                    a.get("scope") in (None, "global") and
                    a.get("address")):
                addrs.append(a["address"])
    return {
        "agent_id": ident.get("agent_id"),
        "profile": cfg.profile,
        "hostname": os_ident.get("hostname"),
        "fqdn": os_ident.get("fqdn"),
        "addresses": addrs,
        "machine_id_hash": asset.get("machine_id_hash"),
        "product_uuid": asset.get("product_uuid"),
        "serial": asset.get("serial"),
        "version": cfg.version,
        "api_version": "v1",
        "schema_version": "1",
        "capabilities": health.get("capabilities") or
        cfg.capabilities(privd_available=False),
        "virtualization": ident.get("virtualization"),
        "certificate_fingerprint": _cert_fingerprint(cfg.cert_file),
        "health": health.get("status", "unknown"),
        "collectors": health.get("collectors"),
    }


_fp_cache = {}


def _cert_fingerprint(cert_file):
    """sha256 of the agent cert, cached by file mtime — the cert only
    changes on (re)enrollment, so parsing PEM every beat is wasted CPU."""
    if not cert_file:
        return None
    try:
        import hashlib
        import os
        mtime = os.path.getmtime(cert_file)
        cached = _fp_cache.get(cert_file)
        if cached and cached[0] == mtime:
            return cached[1]
        der = ssl.PEM_cert_to_DER_cert(open(cert_file).read())
        fp = "sha256:" + hashlib.sha256(der).hexdigest()
        _fp_cache[cert_file] = (mtime, fp)
        return fp
    except Exception:
        return None


def _http_client(cfg):
    """Return (opener, headers) — mTLS when material exists, else plain."""
    headers = {"Content-Type": "application/json"}
    url = cfg.server
    if not url:
        return None, headers
    if url.startswith("https://") and cfg.has_mtls():
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.load_cert_chain(cfg.cert_file, cfg.key_file)
        ctx.load_verify_locations(cfg.ca_file)
        ctx.check_hostname = False  # identity by cert fingerprint, not CN
        return urllib.request.build_opener(
            urllib.request.HTTPSHandler(context=ctx)), headers
    if cfg.enrollment_token:
        headers["Authorization"] = "Bearer " + cfg.enrollment_token
    if cfg.token:
        headers["X-COPS-Token"] = cfg.token
    return urllib.request.build_opener(), headers


def post_heartbeat(cfg, identity_fn, health_fn):
    """One heartbeat attempt.  Returns the parsed server reply or None."""
    if not cfg.server:
        return None
    opener, headers = _http_client(cfg)
    if opener is None:
        return None
    body = json.dumps(heartbeat_payload(cfg, identity_fn, health_fn))
    req = urllib.request.Request(cfg.server + "/api/v1/agents/heartbeat",
                                 data=body.encode("utf-8"),
                                 headers=headers, method="POST")
    try:
        with opener.open(req, timeout=15) as resp:
            raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw.strip() else {}
    except Exception as e:
        sys.stderr.write("heartbeat to %s failed: %s\n" % (cfg.server, e))
        return None


class HeartbeatLoop(object):
    def __init__(self, cfg, identity_fn, health_fn, desired_state_fn=None):
        self.cfg = cfg
        self.identity_fn = identity_fn
        self.health_fn = health_fn
        self.desired_state_fn = desired_state_fn
        self._stop = threading.Event()
        self._thread = None

    def _interval(self):
        """Current heartbeat interval with +/-25% jitter.

        Without jitter a fleet that restarts together (power event, mass
        package update) heartbeats in phase forever — a synchronized burst
        every period.  The jitter also self-heals phase alignment after the
        management edge has been down and every agent retries at once.
        """
        base = max(30, int(self.cfg.heartbeat_sec or 300))
        return max(10.0, base * random.uniform(0.8, 1.25))

    def _tick(self):
        reply = post_heartbeat(self.cfg, self.identity_fn, self.health_fn)
        if not reply:
            return
        data = reply.get("data") or {}
        advised = data.get("heartbeat_sec") or reply.get("heartbeat_sec")
        try:
            advised = int(advised)
        except (TypeError, ValueError):
            advised = 0
        if 30 <= advised <= 3600 and advised != self.cfg.heartbeat_sec:
            self.cfg.heartbeat_sec = advised
        if self.desired_state_fn:
            desired = reply.get("desired_state") or data.get("desired_state")
            if desired:
                try:
                    self.desired_state_fn(desired)
                except Exception:
                    pass

    def _loop(self):
        # Spread the first beat so a fleet-wide restart does not fire every
        # agent at the edge in the same second.
        self._stop.wait(random.uniform(0, min(60.0, self._interval())))
        while not self._stop.is_set():
            self._tick()
            self._stop.wait(self._interval())

    def start(self):
        if not self.cfg.server:
            return
        if self._thread is None:
            self._thread = threading.Thread(target=self._loop, daemon=True)
            self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5)

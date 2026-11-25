"""Opt-in telemetry push loop.

When ``telemetry_push`` is enabled in agent.yml (and the management edge
runs with COPS_AGENT_TELEMETRY_PUSH on), the agent periodically builds the
SAME raw node record its ``GET /`` handler produces and posts it to::

    POST {server}/api/v1/agents/telemetry

over the enrolled mTLS channel.  The edge spools the record; the R drain
feeds it through cops_process_raw_node_file() so pushed telemetry lands in
the identical collection pipeline as the pull sweep — which remains the
authoritative reconciliation path.  Push only lowers freshness latency
between sweeps; it never replaces them.

Failures retry on the next interval with the same jitter model as the
heartbeat loop — there is no local queue: the pull sweep is the
correctness floor, so a dropped push is honest loss, never silent.
"""

import json
import random
import sys
import threading

from . import edgeconn
from .heartbeat import _cert_fingerprint, _edge_request_ctx, _edge_from_repo
from .legacy import collect_node


def telemetry_payload(cfg, identity_fn):
    """The raw node record plus the identity/binding fields the edge
    requires (agent_id + reported certificate_fingerprint — both must
    match the mTLS peer or the edge refuses the push)."""
    rec = collect_node("", getattr(cfg, "profile", "") or "cpu")
    try:
        ident = identity_fn() or {}
    except Exception:
        ident = {}
    rec["agent_id"] = ident.get("agent_id")
    fp = _cert_fingerprint(getattr(cfg, "cert_file", ""))
    if fp:
        rec["certificate_fingerprint"] = fp
    return rec


def post_telemetry(cfg, identity_fn, server=None, pin=True):
    """One telemetry push attempt.  Returns the parsed reply or None."""
    url = (server or cfg.server or "").rstrip("/")
    if not url:
        return None
    ctx, headers = _edge_request_ctx(cfg, url)
    body = json.dumps(telemetry_payload(cfg, identity_fn))
    pin_ip = getattr(cfg, "edge_ip", "") if pin else ""
    try:
        status, raw = edgeconn.request(
            url + "/api/v1/agents/telemetry", method="POST",
            body=body.encode("utf-8"), headers=headers, ctx=ctx,
            pin_ip=pin_ip, timeout=30)
    except Exception as e:
        sys.stderr.write("telemetry push to %s failed: %s\n" % (url, e))
        # Same measured failover contract as the heartbeat: a failed pinned
        # edge is demoted, remaining advertised candidates are re-probed,
        # and the push retries once on another proven path.  No DNS/system
        # mutation and no relaxation of TLS hostname verification.
        if pin_ip and hasattr(cfg, "refresh_mgmt_route_facts"):
            try:
                facts = cfg.refresh_mgmt_route_facts(avoid_ips={pin_ip})
                alt_pin = facts.get("edge_ip")
            except Exception:
                alt_pin = ""
            if alt_pin and alt_pin != pin_ip:
                try:
                    status, raw = edgeconn.request(
                        url + "/api/v1/agents/telemetry", method="POST",
                        body=body.encode("utf-8"), headers=headers,
                        ctx=ctx, pin_ip=alt_pin, timeout=30)
                    sys.stderr.write(
                        "telemetry push failed over %s -> %s\n"
                        % (pin_ip, alt_pin))
                except Exception:
                    return None
            else:
                return None
        else:
            return None
    if not (200 <= status < 300):
        # 404 means the management side has push disabled — not an error
        # worth failing over on; log once per attempt and wait for the
        # next interval.
        sys.stderr.write("telemetry push to %s refused: HTTP %s\n"
                         % (url, status))
        return None
    try:
        raw = raw.decode("utf-8")
        return json.loads(raw) if raw.strip() else {}
    except Exception:
        return {}


class TelemetryPushLoop(object):
    """Bounded push loop mirroring HeartbeatLoop: interval +/-25% jitter,
    failures simply retry next interval (the pull sweep is the floor)."""

    def __init__(self, cfg, identity_fn):
        self.cfg = cfg
        self.identity_fn = identity_fn
        self._stop = threading.Event()
        self._thread = None

    def _interval(self):
        base = max(60, int(getattr(self.cfg, "telemetry_push_sec", 0)
                         or 300))
        return max(30.0, base * random.uniform(0.8, 1.25))

    def _tick(self):
        reply = post_telemetry(self.cfg, self.identity_fn)
        if reply is None:
            # Configured edge unreachable — one repo-edge fallback try,
            # same contract as the heartbeat loop.
            alt = _edge_from_repo()
            if alt and alt != (self.cfg.server or "").rstrip("/"):
                reply = post_telemetry(self.cfg, self.identity_fn,
                                       server=alt, pin=False)
                if reply:
                    sys.stderr.write(
                        "telemetry push recovered via repo edge %s\n"
                        % alt)
                    self.cfg.server = alt

    def _loop(self):
        self._stop.wait(random.uniform(0, min(60.0, self._interval())))
        while not self._stop.is_set():
            try:
                self._tick()
            except Exception as e:
                # A collector fault must never kill the loop — next
                # interval retries; the sweep still covers correctness.
                sys.stderr.write("telemetry push tick failed: %s\n" % e)
            self._stop.wait(self._interval())

    def start(self):
        if not getattr(self.cfg, "telemetry_push", False):
            return
        if not self.cfg.server and not _edge_from_repo():
            return
        if self._thread is None:
            self._thread = threading.Thread(target=self._loop, daemon=True)
            self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5)

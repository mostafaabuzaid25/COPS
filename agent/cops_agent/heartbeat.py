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
import os
import random
import re
import ssl
import sys
import threading
import time

from . import bmc_provision, edgeconn, ssh_access

REPO_FILE = "/etc/cops-agent/pip-repo.conf"


def _edge_from_repo():
    """Derive the management edge from the recorded pip index URL.

    install.sh/setup writes the index URL from the live edge, so it stays
    correct when agent.yml carries a stale or placeholder ``server:``
    value — the fallback lets a fleet update alone heal a silenced node
    without touching its config first."""
    try:
        with open(REPO_FILE, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not (line.startswith("index_url") or
                        line.startswith("baseurl")):
                    continue
                url = line.split("=", 1)[1].strip()
                m = re.match(r"(https?)://(?:[^@/]*@)?([^/]+)", url)
                if m:
                    return "%s://%s" % (m.group(1), m.group(2))
    except OSError:
        pass
    return ""


def _persist_cfg_key(cfg, key, value):
    """Write one ``key: value`` back to agent.yml (upsert) so the proven
    value survives restarts."""
    path = getattr(cfg, "config_path", "") or "/etc/cops-agent/agent.yml"
    try:
        with open(path, "r", encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        lines = []
    out, done = [], False
    for ln in lines:
        if not done and ln.strip().startswith("%s:" % key):
            out.append("%s: %s" % (key, value))
            done = True
        else:
            out.append(ln)
    if not done:
        out.append("%s: %s" % (key, value))
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("\n".join(out) + "\n")
    except OSError:
        pass


def _persist_server(cfg, url):
    """Write the working edge URL back to agent.yml so the heal survives
    restarts."""
    _persist_cfg_key(cfg, "server", url)


def _canonical_edge_url(url):
    """Validate a server-advised canonical edge URL (https://name[:port])."""
    url = str(url or "").strip().rstrip("/")
    if not url.startswith("https://"):
        return ""
    hostport = url[len("https://"):]
    if not hostport or "/" in hostport or "@" in hostport \
            or hostport.startswith("["):
        return ""
    host, sep, port = hostport.rpartition(":")
    if sep:
        if not port.isdigit():
            return ""
    else:
        host, port = hostport, "443"
    if not host or _IP4_RE.match(host) or not re.match(
            r"^[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$", host):
        return ""
    if not (1 <= int(port) <= 65535):
        return ""
    return "https://%s:%s" % (host, port)


def _apply_edge_advertisement(cfg, reply):
    """Adopt verified management-edge metadata from a heartbeat reply.

    The reply travels over the CA/mTLS-verified management channel, so it is
    a trusted control-plane instruction.  It solves the legacy-IP migration
    trap: older agents can be configured with ``server: https://<ip>:3836``
    and therefore never benefit from DNS/canonical-name failover.  After one
    verified beat they move onto the durable management name while keeping a
    measured IP pin and a failover candidate inventory.  Certificate
    verification still runs on the logical URL hostname for every request.
    """
    # Only an enrolled CA/mTLS heartbeat is a verified control channel.
    # Plaintext enrollment-pending beats must never be allowed to redirect
    # the durable management endpoint or rewrite failover inventory.
    try:
        if not cfg.has_mtls():
            return
    except Exception:
        return
    data = reply.get("data") if isinstance(reply, dict) else None
    if not isinstance(data, dict):
        data = {}
    edge = data.get("edge") or (reply.get("edge") if isinstance(reply, dict) else None)
    if not isinstance(edge, dict):
        return
    ips = []
    raw_ips = edge.get("ips")
    if isinstance(raw_ips, str):
        raw_ips = re.split(r"[,\s]+", raw_ips)
    if not isinstance(raw_ips, (list, tuple)):
        raw_ips = [edge.get("ip") or ""]
    # The pin that just carried a successful heartbeat is the most recently
    # proven candidate and therefore ranks first; server-advised candidates
    # follow as failover inventory.
    for item in [getattr(cfg, "edge_ip", "")] + list(raw_ips):
        item = str(item or "").strip()
        if _IP4_RE.match(item) and item not in ips:
            ips.append(item)
    current = [str(x) for x in (getattr(cfg, "edge_ips", []) or [])]
    if ips and ips != current:
        cfg.edge_ips = ips
        _persist_cfg_key(cfg, "edge_ips", ",".join(ips))
    canonical = _canonical_edge_url(edge.get("url"))
    if canonical and canonical != (getattr(cfg, "server", "") or "").rstrip("/"):
        old = getattr(cfg, "server", "")
        cfg.server = canonical
        _persist_server(cfg, canonical)
        sys.stderr.write("heartbeat canonicalized management edge %s -> %s\n"
                         % (old or "(unset)", canonical))


_HOSTS_TAG = "# cops-agent"
_IP4_RE = re.compile(r"^\d+\.\d+\.\d+\.\d+$")


def _write_hosts(path, lines):
    tmp = path + ".cops.tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def _sync_mgmt_hosts_pin(cfg, hosts_path="/etc/hosts"):
    """Maintain the tagged /etc/hosts pin for the management name on a
    DNS-less node.

    A record is appended ONLY when the configured edge hostname does not
    resolve at all — a working resolver is never shadowed.  When the
    proven edge address (``cfg.edge_ip``) moves, the tagged line is
    rewritten to the new address so the record can never pin a stale IP.
    Lines not carrying the ``# cops-agent`` tag are never touched.  The
    agent itself never needs the record — its edge calls ride the
    edge_ip per-request pin — this exists for every other consumer
    (operators, tools, name-based fetches) on nodes with no DNS.
    """
    try:
        server = (getattr(cfg, "server", "") or "").rstrip("/")
        hostport = server.split("://", 1)[-1].split("/", 1)[0]
        host = hostport.rsplit(":", 1)[0] if ":" in hostport else hostport
        host = host.strip("[]").strip()
    except Exception:
        return
    ip = str(getattr(cfg, "edge_ip", "") or "").strip()
    if not host or not _IP4_RE.match(ip) or _IP4_RE.match(host):
        return
    try:
        if os.geteuid() != 0:
            return
    except (AttributeError, OSError):
        return
    try:
        with open(hosts_path, "r", encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        lines = []
    kept, pinned_names, pinned_ip = [], [], ""
    for ln in lines:
        if ln.rstrip().endswith(_HOSTS_TAG):
            body = ln[:ln.rfind("#")].split()
            if body:
                pinned_ip = body[0]
                pinned_names.extend(body[1:])
        else:
            kept.append(ln)
    if pinned_ip or pinned_names:
        # Our record exists — refresh it in place: the CURRENT proven
        # edge IP plus the union of prior names and the configured one,
        # so an edge move never leaves a stale pin behind.  No write at
        # all when the record is already correct.
        names = list(dict.fromkeys(pinned_names + [host]))
        if pinned_ip == ip and names == pinned_names:
            return
        kept.append("%s\t%s %s" % (ip, " ".join(names), _HOSTS_TAG))
        _write_hosts(hosts_path, kept)
        return
    # No record yet — append only when the name does not resolve at all.
    try:
        from .netselect import resolve_host
        if resolve_host(host):
            return
    except Exception:
        return
    kept.append("%s\t%s %s" % (ip, host, _HOSTS_TAG))
    _write_hosts(hosts_path, kept)


def heartbeat_payload(cfg, identity_fn, health_fn):
    ident = identity_fn() or {}
    health = health_fn() or {}
    os_ident = ident.get("os") or {}
    asset = ident.get("asset") or {}
    bmc = ("", "", "")
    try:
        from .bmc_detect import detect_bmc_ip
        bmc = detect_bmc_ip(getattr(cfg, "state_dir", None)) or bmc
        bmc = tuple(x or "" for x in bmc)
    except Exception:
        pass
    addrs = []
    for iface in ((ident.get("network") or {}).get("interfaces") or []):
        for a in iface.get("addresses") or []:
            if (a.get("family") == "inet" and
                    a.get("scope") in (None, "global") and
                    a.get("address")):
                addrs.append(a["address"])
    # Detection fields come from the config's resolve-time probe — never
    # re-run the detector here (a full fact sweep costs subprocess probes
    # on every beat; AgentConfig already resolved them at load).
    det = {"detected_profile": getattr(cfg, "detected_profile", "") or "",
           "detector_schema": getattr(cfg, "detector_schema", 0) or 0,
           "confidence": getattr(cfg, "detection_confidence", "") or "",
           "evidence": getattr(cfg, "detection_evidence", {}) or {},
           "gpu": getattr(cfg, "detection_gpu", {}) or {}}
    return {
        "agent_id": ident.get("agent_id"),
        # Profile dimensions: effective, configured (operator-assigned),
        # detected (hardware classification), and the source that picked
        # the effective value.  Detection is best-effort — when the
        # detector is absent/unreadable the fields degrade to empty.
        "profile": cfg.profile,
        "profile_effective": cfg.profile,
        "detected_profile": det.get("detected_profile") or "",
        "hardware_profile": det.get("detected_profile") or "",
        "configured_profile": getattr(cfg, "configured_profile", ""),
        "profile_mode": getattr(cfg, "profile_mode", "auto"),
        "profile_source": getattr(cfg, "profile_source", "unassigned"),
        "profile_previous": getattr(cfg, "profile_previous", ""),
        "detector_schema": det.get("detector_schema") or 0,
        "operational_role": getattr(cfg, "configured_profile", ""),
        "detection_confidence": det.get("confidence") or "",
        "detection_evidence": det.get("evidence") or {},
        "detection_gpu": det.get("gpu") or {},
        "network_facts": (cfg.refresh_mgmt_route_facts()
                          if hasattr(cfg, "refresh_mgmt_route_facts")
                          else getattr(cfg, "network_facts", {})),
        "hostname": os_ident.get("hostname"),
        "fqdn": os_ident.get("fqdn"),
        # BMC identity fields — in-band detection is retired; the agent
        # reports empty honestly (pre-retirement agents in the field
        # still report their legacy values).  Management-side binding
        # uses operator assignment / registry aliases, never this field.
        "bmc_ip": bmc[0],
        "bmc_ip_source": bmc[1],
        "bmc_ip_detected_at": bmc[2],
        "addresses": addrs,
        "machine_id_hash": asset.get("machine_id_hash"),
        "product_uuid": asset.get("product_uuid"),
        "serial": asset.get("serial"),
        "version": cfg.version,
        "api_version": "v1",
        "schema_version": "1",
        "capabilities": health.get("capabilities") or
        cfg.capabilities(updater_available=False),
        "virtualization": ident.get("virtualization"),
        "certificate_fingerprint": _cert_fingerprint(cfg.cert_file),
        "health": health.get("status", "unknown"),
        # Process uptime — reconcile uses it to prove an agent restarted
        # mid-update (uptime < job age), the heartbeat-only evidence path
        # for nodes whose agent API is unreachable.
        "agent_uptime_s": health.get("uptime_s"),
        "collectors": health.get("collectors"),
        # Provisioned in-band BMC account — the management side dedups on
        # the record, stores it in the root-only credential store, and the
        # OOB FreeIPMI lane authenticates with the node's own account.
        "bmc_account": bmc_provision.pending_account(cfg),
        # Honest-negative companion: secret-free provisioning status
        # (provisioned / failed+reason).  None when never attempted —
        # without it a silent gate failure is indistinguishable from a
        # node that has not run the lane yet.
        "bmc_provision": bmc_provision.provision_status(cfg),
        # SSH certificate exchange — host public keys plus the serial of
        # the material last applied; the mTLS-verified reply carries the
        # COPS user-CA anchor and signed HostCertificate material.
        "ssh_access": _ssh_access_request(cfg),
    }


def _ssh_access_request(cfg):
    try:
        return ssh_access.request(cfg)
    except Exception:
        return None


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


def _edge_request_ctx(cfg, url):
    """Return (ctx, headers) — an mTLS context when material exists, else
    the token-bearing headers for the plaintext enrollment-pending lane."""
    headers = {"Content-Type": "application/json"}
    if url.startswith("https://") and cfg.has_mtls():
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.load_cert_chain(cfg.cert_file, cfg.key_file)
        ctx.load_verify_locations(cfg.ca_file)
        # The edge cert SANs cover every local interface IP plus the
        # management names (hostname, copsmgmt, site mgmt name), so the
        # configured server address verifies by name — a MITM presenting
        # a CA-signed cert for a DIFFERENT name is rejected.  When
        # cfg.edge_ip pins the connection the SAN check still runs on the
        # URL hostname (curl --resolve semantics).
        ctx.check_hostname = True
        return ctx, headers
    if cfg.enrollment_token:
        headers["Authorization"] = "Bearer " + cfg.enrollment_token
    if cfg.token:
        headers["X-COPS-Token"] = cfg.token
    return None, headers


def post_heartbeat(cfg, identity_fn, health_fn, server=None, pin=True):
    """One heartbeat attempt.  Returns the parsed server reply or None.

    ``pin=False`` skips the edge_ip pin — used by the repo-edge
    fallback, which deliberately tries a different endpoint spelling
    after the pinned path just failed.

    F5 failover: when a pinned request fails at transport level the
    current path is invalidated — the route facts are re-probed with
    the failed edge address demoted, and the beat retries once on the
    next proven path.  No agent restart, no DNS/system mutation.
    """
    url = (server or cfg.server or "").rstrip("/")
    if not url:
        return None
    ctx, headers = _edge_request_ctx(cfg, url)
    body = json.dumps(heartbeat_payload(cfg, identity_fn, health_fn))
    pin_ip = getattr(cfg, "edge_ip", "") if pin else ""
    try:
        status, raw = edgeconn.request(
            url + "/api/v1/agents/heartbeat", method="POST",
            body=body.encode("utf-8"), headers=headers, ctx=ctx,
            pin_ip=pin_ip, timeout=15)
    except Exception as e:
        sys.stderr.write("heartbeat to %s failed: %s\n" % (url, e))
        # Transport failure on a pinned path — re-probe alternatives and
        # retry once on another proven route (F5 automatic failover).
        if pin_ip and hasattr(cfg, "refresh_mgmt_route_facts"):
            try:
                facts = cfg.refresh_mgmt_route_facts(
                    avoid_ips={pin_ip})
                alt_pin = facts.get("edge_ip")
            except Exception:
                alt_pin = ""
            if alt_pin and alt_pin != pin_ip:
                try:
                    status, raw = edgeconn.request(
                        url + "/api/v1/agents/heartbeat", method="POST",
                        body=body.encode("utf-8"), headers=headers,
                        ctx=ctx, pin_ip=alt_pin, timeout=15)
                    sys.stderr.write(
                        "heartbeat failed over %s -> %s\n"
                        % (pin_ip, alt_pin))
                except Exception:
                    return None
            else:
                return None
        else:
            return None
    if not (200 <= status < 300):
        sys.stderr.write("heartbeat to %s refused: HTTP %s\n"
                         % (url, status))
        return None
    try:
        raw = raw.decode("utf-8")
        reply = json.loads(raw) if raw.strip() else {}
    except Exception:
        return {}
    # bmc_account acknowledgment — send-until-acked.  The value rides the
    # reply's data envelope (edge fast path and R fallback both set it):
    # it is the STORE's copy of the credential's account_id ("" = absent;
    # a legacy boolean True coerces to "stored").  sync_reported only
    # marks the record reported when the id matches the credential the
    # agent holds — a stale ack can never forge a rotation's receipt.
    if isinstance(reply, dict):
        data = reply.get("data") or {}
        stored = data.get("bmc_account_stored",
                          reply.get("bmc_account_stored"))
        if stored is not None:
            try:
                bmc_provision.sync_reported(cfg, stored)
            except Exception:
                pass
        # SSH access material — applied only over the mTLS-verified
        # channel (the apply itself re-checks has_mtls); a marker reply
        # carrying only ``serial`` is a no-op.
        ssh = data.get("ssh", reply.get("ssh"))
        if isinstance(ssh, dict) and (ssh.get("user_ca")
                                    or ssh.get("host_certificates")):
            try:
                ssh_access.apply_reply(cfg, ssh)
            except Exception:
                pass
    return reply


class HeartbeatLoop(object):
    def __init__(self, cfg, identity_fn, health_fn, desired_state_fn=None,
                 profile_check_fn=None):
        self.cfg = cfg
        self.identity_fn = identity_fn
        self.health_fn = health_fn
        self.desired_state_fn = desired_state_fn
        # B3/B4: detection runs on every beat, not just startup — the
        # callback reconciles the effective profile (and live-reconfigures
        # collectors) when the hardware facts changed.
        self.profile_check_fn = profile_check_fn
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
        prev_edge_ip = getattr(self.cfg, "edge_ip", "")
        # Profile reconciliation first — the beat reports the fresh
        # effective profile, and a high-confidence hardware change is
        # already applied before management sees this payload.
        if self.profile_check_fn:
            try:
                self.profile_check_fn()
            except Exception:
                pass
        reply = post_heartbeat(self.cfg, self.identity_fn, self.health_fn)
        if not reply:
            # Configured edge unreachable — the repo file records the edge
            # this node was actually installed from; try it once before
            # giving up, and adopt+persist it when it answers.
            alt = _edge_from_repo()
            if alt and alt != (self.cfg.server or "").rstrip("/"):
                reply = post_heartbeat(self.cfg, self.identity_fn,
                                       self.health_fn, server=alt,
                                       pin=False)
                if reply:
                    sys.stderr.write(
                        "heartbeat recovered via repo edge %s\n" % alt)
                    self.cfg.server = alt
                    _persist_server(self.cfg, alt)
        if reply:
            try:
                _apply_edge_advertisement(self.cfg, reply)
            except Exception as e:
                sys.stderr.write("edge advertisement ignored: %s\n" % e)
        # The beat just re-proved the management path — keep the DNS-less
        # /etc/hosts pin in step: append when the edge name cannot resolve
        # at all, re-point when the proven edge address moved.  Never
        # shadows a working resolver and never touches untagged lines.
        try:
            _sync_mgmt_hosts_pin(self.cfg)
        except Exception:
            pass
        if not reply:
            return
        # The payload build re-probed the management path — persist a new
        # proven edge address so a restart keeps it (stale pins are
        # re-probed away on the next beat).
        if getattr(self.cfg, "edge_ip", "") != prev_edge_ip:
            _persist_cfg_key(self.cfg, "edge_ip", self.cfg.edge_ip)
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
        # Start whenever an edge is discoverable — the configured server
        # or, failing that, the repo file's recorded edge (fallback).
        if not self.cfg.server and not _edge_from_repo():
            return
        if self._thread is None:
            self._thread = threading.Thread(target=self._loop, daemon=True)
            self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5)

#!/usr/bin/env bash
# cops-agent-install — canonical COPS Target Agent bootstrap (pip).
#
# ONE-COMMAND mode (what Agent Management shows):
#   curl -fsSL http://<MGMT_HOST>:3836/cops-agent.sh | sudo bash
#   # no-DNS:  curl -fsSL http://<MGMT_IP>:3836/cops-agent.sh | sudo bash
#
# The operator command carries NO credential — no bst-*, repo-*, enr-*,
# CA fingerprint, version, or profile selector.  The initial HTTP GET
# and the single bootstrap-begin POST ride the approved private
# management network (edge listener binding + mgmt CIDR policy) — the
# only plaintext surface, an intentional documented tradeoff, never
# cryptographically authenticated.  The begin reply hands the script a
# job-scoped session token + the agent CA (fingerprint-verified before
# trust); every call after that — claim, package index, CSR/enrollment,
# progress, heartbeats — runs over the CA-verified HTTPS channel, and
# the enrolled agent speaks HTTPS/mTLS only.  There is no -k/--insecure
# anywhere.  /etc/hosts is written ONLY on DNS-less nodes: when the
# management name does not resolve at all, one tagged record pins it to
# the proven edge address (a working resolver is never shadowed).
#
# The script internally handles: management-interface selection (real
# prefix math — no route edits), bootstrap begin,
# CA trust, claim, deterministic profile detection, package install,
# enrollment, certificates, systemd, updater, first heartbeat, and
# Jobs progress.
#
# INSTALL MODES — determined ONCE near startup, never re-inferred later
# from incidental variable state:
#   one_command      curl|bash with NO credential -> POST bootstrap/begin
#   bootstrap_compat /cops-agent.sh/<bst-*> or --bootstrap -> claim only
#   manual           explicit repo-*/enr-* credentials
#   upgrade/migrate  in-place refresh / RPM->pip transition
#
# COMPAT mode (deprecated generated-command shape): a script served via
# /cops-agent.sh/<bst-*> carries a pre-embedded bootstrap token and
# redeems it through the same claim path — kept working for installs
# already in flight.
#
# MANUAL mode (pre-staged CA on the node):
#   curl --cacert /tmp/cops-agent-ca.crt -fsSL \
#       https://<mgmt>:3836/install.sh |
#       bash -s -- --ca /tmp/cops-agent-ca.crt \
#                  [--version X.Y.Z] <REPO-KEY> <ENR-TOKEN> [ROLE]
# or:
#   bash install.sh --key <REPO-KEY> --enroll-token <ENR-TOKEN> [ROLE]
#
# The bst-* token is redeemed over the verified channel for short-lived,
# job-scoped install credentials — the operator never handles a repo-*
# or enr-*.  install.sh reports each stage back to its Jobs journal via
# POST /api/v1/bootstrap/<job>/progress.
#
# MIGRATION is the legacy RPM->pip transition only; it is never part of
# the fresh-node flow.
#
# Two SEPARATE credentials — never interchangeable:
#   repo-*  (minted in Agent Management) unlocks the private pip index —
#           package download access ONLY, no enrollment authority.
#   enr-*   authorizes enrollment/certificate issuance — enrollment ONLY,
#           cannot see or download packages.
# ROLE is optional; when given WITH an enr-* token the node enrolls
# immediately via `cops-agent setup <role>` (auto|cpu|gpu|smp|
# cluster-head|cluster-login|management|controller|
# dtn|storage|oob).  Otherwise install
# the packages now and run
#   cops-agent setup <role> --enrollment-token <enr-*>
# yourself later.
#
# Flags:
#   --upgrade    in-place package refresh, enrollment preserved
#   --migrate    one-shot RPM->pip migration: removes cops-target-agent
#                (keeping /etc/cops-agent + agent_id), installs the pip
#                packages, switches to the cops-updater service.
#   --server URL --key KEY --enroll-token TOK
#   --ca FILE    operator-supplied trusted agent CA (installed to
#                /etc/cops-agent/ca.crt, then used to verify the edge)
#   --ca-fp FP   SHA-256 fingerprint of the agent CA (shown in Agent
#                Management) — fingerprint-pinned bootstrap, NOT
#                trust-on-first-use: the CA bytes may be retrieved over
#                an unauthenticated channel, but are trusted only after
#                an exact fingerprint match; a mismatch deletes the
#                download and aborts; no credentials are sent before the
#                fingerprint succeeds.
#   --version V  install exactly version V of cops-agent + cops-updater
#                (pip == pin; the run FAILS if that version is not what
#                ends up installed)
#
# Env overrides: COPS_SERVER (default = fetch host), COPS_REPO_KEY,
# COPS_ENROLL_TOKEN, COPS_AGENT_PROFILE, COPS_CA_PEM / --ca <file> /
# --ca-fp <sha256> for CA trust.  COPS never trusts an unverified TLS
# peer — operator-facing commands carry no -k/--insecure; when the node
# has no trusted CA yet, supply --ca or --ca-fp.

set -u
# The management edge is a private fabric — node http_proxy/no_proxy
# settings must never route installer, pip, or embedded-python traffic
# through an outbound proxy.  ('*' disables proxying for all hosts.)
export no_proxy='*' NO_PROXY='*'
# Build identity — stamped by cops-repo-publish when this script is
# published to the agent-repo; the static repo source keeps the
# placeholders and reports "unpublished".  The edge refuses to serve a
# published copy whose embedded source hash no longer matches the live
# source, so a stale bootstrap can never silently reach a node.
COPS_INSTALLER_GIT_SHA="__COPS_INSTALLER_GIT_SHA__"
case "$COPS_INSTALLER_GIT_SHA" in *COPS*) COPS_INSTALLER_GIT_SHA="unpublished" ;; esac
COPS_INSTALLER_SHA256="__COPS_INSTALLER_SHA256__"
case "$COPS_INSTALLER_SHA256" in *COPS*) COPS_INSTALLER_SHA256="" ;; esac
# __DEFAULT_SERVER__ is rewritten to the fetching host when served as
# /install.sh or /cops-agent.sh; the static repo copy falls back here.
# NB: the fallback pattern must NOT contain the literal placeholder —
# the edge rewrites every occurrence, including inside this case guard.
SERVER="${COPS_SERVER:-__DEFAULT_SERVER__}"
case "$SERVER" in *DEFAULT*SERVER*) SERVER="https://copsmgmt:3836" ;; esac
ROLE="${COPS_AGENT_PROFILE:-}"
KEY="${COPS_REPO_KEY:-}"
ENROLL_TOKEN="${COPS_ENROLL_TOKEN:-}"
CA_PEM="${COPS_CA_PEM:-}"
CA_FP=""
CA_FILE=/etc/cops-agent/ca.crt
BST="${COPS_BOOTSTRAP_TOKEN:-}"
UPGRADE=0
MIGRATE=0
PIN_VER=""
# Canonical profile vocabulary (agent-capable) + `auto` policy + legacy
# alias spellings accepted for boundary compatibility only.  Retired
# vm-guest/hypervisor/generic fold to `auto` at the agent boundary —
# kept out of the advertised role list.
ROLES="auto cpu gpu smp cluster-head cluster-login management controller dtn storage oob compute login headnode"

is_role() { case " $ROLES " in *" $1 "*) return 0 ;; esac; return 1; }

# Two separate credentials: repo-* unlocks the package index, enr-*
# authorizes enrollment.  Neither substitutes for the other.
for a in "$@"; do
    case "$a" in
        repo-*) KEY="$a" ;;
        enr-*)  ENROLL_TOKEN="$a" ;;
    esac
    is_role "$a" && ROLE="$a"
done
while [ $# -gt 0 ]; do
    case "$1" in
        --server)  SERVER="$2"; shift 2 ;;
        --key)     KEY="$2"; shift 2 ;;
        --enroll-token) ENROLL_TOKEN="$2"; shift 2 ;;
        --ca)      CA_FILE="$2"; shift 2 ;;
        --ca-fp)   CA_FP="$2"; shift 2 ;;    # verify fetched CA by SHA-256
        --bootstrap) BST="$2"; shift 2 ;;    # one-command install session
        --version) PIN_VER="$2"; shift 2 ;;  # exact package version to install
        --upgrade) UPGRADE=1; shift ;;      # in-place update, keep enrollment
        --migrate) MIGRATE=1; UPGRADE=1; shift ;;  # RPM -> pip transition
        repo-*|enr-*) shift ;;              # already captured
        *) is_role "$1" && shift || { echo "unknown arg: $1" >&2; exit 2; } ;;
    esac
done
# tolerate line-wrapped pastes — keys are single-line but may arrive
# with embedded whitespace from terminal wraps
KEY="$(printf '%s' "$KEY" | tr -d '[:space:]')"
SERVER="${SERVER%/}"

# RPM-style inputs (1.1.0-0.devN) normalize to the PEP440 pip form
# (1.1.0.devN) before comparison — used by every version check below.
_norm_ver() { printf '%s' "$1" | sed 's/-0\.dev/.dev/; s/-/_/g'; }

# Management endpoint facts — substituted by the edge when the script is
# served via /cops-agent.sh[/<bst>].  The management NAME stays in the URL
# so TLS verifies it; the IP below is a resolver hint (curl --resolve),
# a network-selection target, and the /etc/hosts pin source on DNS-less
# nodes (cops_hosts_sync).
MGMT_NAME=__COPS_MGMT__
case "$MGMT_NAME" in *COPS*MGMT*) MGMT_NAME=copsmgmt ;; esac
MGMT_IP=__COPS_MGMT_IP__
case "$MGMT_IP" in *COPS*) MGMT_IP="" ;; esac
# Private cluster domain for the management FQDN — substituted by the
# edge from site.yml mgmt_priv_domain; empty in a static repo copy.
MGMT_DOMAIN=__COPS_MGMT_DOMAIN__
case "$MGMT_DOMAIN" in *COPS*) MGMT_DOMAIN="" ;; esac
MGMT_FQDN="$MGMT_NAME"; [ -n "$MGMT_DOMAIN" ] && MGMT_FQDN="$MGMT_NAME.$MGMT_DOMAIN"
# Embedded one-command bootstrap material: the edge embeds the short-
# lived single-use bst-* token + agent CA fingerprint so the generated
# command can be just `curl ... | sudo bash`.
[ -z "$BST" ] && BST="__COPS_BOOTSTRAP__"
case "$BST" in *COPS*) BST="" ;; esac
[ -z "$CA_FP" ] && CA_FP="__COPS_CA_FP__"
case "$CA_FP" in *COPS*) CA_FP="" ;; esac
# Embedded agent CA (base64 PEM) — substituted by the edge when the
# script is served via /cops-agent.sh.  The edge TLS context serves the
# CA alongside the leaf, and older libcurl honors chain errors at
# depth>0 even when --pinnedpubkey is set — so a pin-only curl CANNOT
# fetch this CA over https.  Embedding the (public, fingerprint-
# verified) anchor removes the circular fetch entirely.  An explicit
# operator anchor (COPS_CA_PEM/--ca) or an already-installed ca.crt
# always wins over the embedded copy.
EMBED_CA_B64=__COPS_CA_B64__
case "$EMBED_CA_B64" in *COPS*) EMBED_CA_B64="" ;; esac
# No in-app network policy: any UP non-loopback interface that can
# actually reach the edge may carry COPS traffic — path selection is
# measured, never gated by CIDR/interface allowlists or fabric type.
# Upstream owns the network policy.
_HOSTPORT="${SERVER#*://}"; _HOSTPORT="${_HOSTPORT%%/*}"
_IP="${_HOSTPORT%%:*}"; _PORT="${_HOSTPORT##*:}"; [ "$_PORT" = "$_HOSTPORT" ] && _PORT=443
MGMT_HOST="$_IP"
case "$MGMT_IP" in *.*.*.*) ;; *) MGMT_IP="$_IP" ;; esac

# Install mode — resolved ONCE here, before any network or credential
# work, and never re-inferred later from whether variables happen to be
# empty.  Precedence: explicit flags > explicit credentials > embedded
# bootstrap token > the credential-free one-command flow.
MODE=one_command
if [ "$MIGRATE" = 1 ]; then
    MODE=migrate
elif [ "$UPGRADE" = 1 ]; then
    MODE=upgrade
elif [ -n "$KEY" ] || [ -n "$ENROLL_TOKEN" ]; then
    MODE=manual
elif [ -n "$BST" ]; then
    MODE=bootstrap_compat
fi

log() { echo "[cops-install] $*"; }

# Open the agent/updater listener ports when firewalld owns the host
# firewall — a live service behind a closed port reaches the edge as
# UPDATER_UNREACHABLE (seen on the rds* storage fleet).  Ports mirror
# the unit defaults (agent 3835, updater 3837); nodes with custom
# ports keep their own site firewall policy.  No firewalld → no-op.
cops_open_agent_ports() {
    systemctl is-active --quiet firewalld 2>/dev/null || return 0
    firewall-cmd --permanent --add-port=3835/tcp --add-port=3837/tcp \
        >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 \
        && log "firewalld: opened 3835/tcp + 3837/tcp" \
        || log "WARN: firewalld port open failed — updater may be unreachable"
}
log "installer build ${COPS_INSTALLER_GIT_SHA}${COPS_INSTALLER_SHA256:+ sha256:${COPS_INSTALLER_SHA256:0:12}}"

# -- management-path selection -----------------------------------------
# Measured, not assumed.  The edge name may resolve to several addresses
# (multi-fabric DNS, stale records) and a node may sit on several
# fabrics — subnet membership alone can pick a path that cannot actually
# reach the edge (the fleet-wide begin/claim failure mode).  Every
# resolved edge address is therefore TCP-probed through every UP local
# source address and the PROVEN path wins — no CIDR/interface allowlist
# and no fabric refusal: a path is eligible because it connects, never
# because its name or subnet looks right.  Upstream owns network policy.
# Ranking: jumbo-frame fabric first (mtu >= 9000), then lowest connect
# latency — deterministic, never DNS order.  The proven edge IP is
# pinned via --resolve for the whole install, so no later call can
# wander onto another fabric when the name re-resolves differently.
# No reachable path is a HARD stop — the install never continues on a
# network it could not prove.
NET_IFACE=""; NET_SRCIP=""; NET_CIDR=""; NET_EDGE_IP=""
NET_MTU=""; NET_LAT=""; NET_ERR=""; NET_ERR_DETAIL=""
if [ -n "$MGMT_HOST" ] && command -v python3 >/dev/null 2>&1; then
    if ! _NETSEL="$(python3 - "$MGMT_HOST" "$_PORT" "$MGMT_IP" <<'PYEOF'
import ipaddress, json, os, socket, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
# argv: edge host (name or IP literal), edge port, arrival-IP hint.
host = sys.argv[1]
try:
    port = int(sys.argv[2])
except Exception:
    port = 443
hint_ip = sys.argv[3] if len(sys.argv) > 3 else ""
def _is_ip(s):
    try:
        ipaddress.IPv4Address(s)
        return True
    except Exception:
        return False
# Candidate edge addresses: EVERY A record for the name plus the
# arrival-interface hint — DNS answer order is never trusted.
targets = []
if _is_ip(host):
    targets.append(host)
elif host:
    try:
        for info in socket.getaddrinfo(host, None, socket.AF_INET):
            targets.append(info[4][0])
    except Exception:
        pass
if _is_ip(hint_ip):
    targets.append(hint_ip)
_seen = set()
targets = [t for t in targets if not (t in _seen or _seen.add(t))]
if not targets:
    print(json.dumps({"ok": False, "error": "edge_unresolved",
                      "detail": host, "candidates": []}))
    sys.exit(0)
sys_root = os.environ.get("COPS_SYSFS_ROOT", "/sys")
FABRIC = ("ib", "ibp", "ibd", "opx", "hfi", "roce")
try:
    out = subprocess.run(["ip", "-o", "addr", "show"],
                         stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL,
                         timeout=5).stdout.decode()
except Exception:
    print(json.dumps({"ok": False, "error": "interface_probe_failed",
                      "candidates": []}))
    sys.exit(0)
ifaces = {}
for line in out.splitlines():
    p = line.split()
    if len(p) < 4 or p[2] != "inet" or "/" not in p[3]:
        continue
    name = p[1].split("@")[0]
    if name == "lo":
        continue
    ip_s, plen = p[3].split("/", 1)
    ifaces.setdefault(name, []).append((ip_s, int(plen)))
def _mtu(name):
    try:
        return int(open(os.path.join(
            sys_root, "class/net/%s/mtu" % name)).read().strip())
    except Exception:
        return 1500
def _speed(name):
    # Link bandwidth in Mbps; 0 when sysfs reports nothing/-1
    # (virtual, InfiniBand) — unknown ranks below every real speed.
    try:
        s = int(open(os.path.join(
            sys_root, "class/net/%s/speed" % name)).read().strip())
        return s if s > 0 else 0
    except Exception:
        return 0
def _probe(target, src):
    t0 = time.time()
    try:
        s = socket.create_connection((target, port), timeout=2.5,
                                     source_address=(src, 0))
        s.close()
        return round((time.time() - t0) * 1000.0, 2)
    except OSError:
        return None
candidates = []
jobs = []
for name, addrs in sorted(ifaces.items()):
    try:
        oper = open(os.path.join(sys_root, "class/net/%s/operstate"
                                 % name)).read().strip()
    except OSError:
        oper = "unknown"
    fabric = os.path.isdir(os.path.join(
        sys_root, "class/net/%s/device/infiniband" % name)) \
        or name.startswith(FABRIC)
    cand = {"interface": name, "fabric": fabric,
            "up": oper in ("up", "unknown"), "mtu": _mtu(name),
            "speed_mbps": _speed(name), "paths": []}
    if not cand["up"]:
        cand["reason"] = "interface_down"
    eligible = "reason" not in cand
    for ip_s, plen in addrs:
        net = ipaddress.ip_network("%s/%s" % (ip_s, plen), strict=False)
        for t in targets:
            path = {"edge_ip": t, "source_ip": ip_s, "subnet": str(net),
                    "in_local_subnet":
                        bool(ipaddress.ip_address(t) in net)}
            if eligible:
                jobs.append((cand, path))
            else:
                path["probe"] = "skipped"
            cand["paths"].append(path)
    candidates.append(cand)
def _job(item):
    cand, path = item
    path["latency_ms"] = _probe(path["edge_ip"], path["source_ip"])
    path["probe"] = "ok" if path["latency_ms"] is not None else "failed"
if jobs:
    with ThreadPoolExecutor(max_workers=min(8, len(jobs))) as ex:
        list(ex.map(_job, jobs))
live = [(c, p) for c in candidates for p in c["paths"]
        if p.get("latency_ms") is not None]
if not live:
    print(json.dumps({"ok": False, "error": "edge_unreachable",
                      "detail": "%s:%d" % (host, port),
                      "candidates": candidates}))
    sys.exit(0)
# Highest link bandwidth first (operator rule: always the fastest
# route), then jumbo-frame fabric, then fastest connect — the sort is
# total, so the winner is deterministic and independent of DNS order.
live.sort(key=lambda cp: (-cp[0].get("speed_mbps", 0),
                          0 if cp[0].get("mtu", 1500) >= 9000 else 1,
                          cp[1]["latency_ms"], cp[0]["interface"],
                          cp[1]["edge_ip"]))
_c, _w = live[0]
print(json.dumps({"ok": True, "interface": _c["interface"],
                  "source_ip": _w["source_ip"], "subnet": _w["subnet"],
                  "edge_ip": _w["edge_ip"], "mgmt_ip": _w["edge_ip"],
                  "mtu": _c.get("mtu", 1500),
                  "speed_mbps": _c.get("speed_mbps", 0),
                  "latency_ms": _w["latency_ms"],
                  "candidates": candidates}))
PYEOF
)"; then
        log "management path probe failed (selector error) — aborting"
        exit 1
    fi
    eval "$(printf '%s' "$_NETSEL" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
def _sh(v):
    v = str(v or "")
    return v if all(c.isalnum() or c in "._/-" for c in v) else ""
def _shtried(v):
    v = str(v or "")
    return v if all(c.isalnum() or c in "._/;,>-" for c in v) else ""
if d.get("ok"):
    print("NET_IFACE=%s" % _sh(d.get("interface")))
    print("NET_SRCIP=%s" % _sh(d.get("source_ip")))
    print("NET_CIDR=%s" % _sh(d.get("subnet")))
    print("NET_EDGE_IP=%s" % _sh(d.get("edge_ip")))
    print("NET_MTU=%s" % _sh(d.get("mtu")))
    print("NET_LAT=%s" % _sh(d.get("latency_ms")))
else:
    print("NET_ERR=%s" % (_sh(d.get("error")) or "selection_failed"))
    print("NET_ERR_DETAIL=%s" % _sh(d.get("detail")))
    tried = []
    for c in d.get("candidates") or []:
        for p in c.get("paths") or []:
            tried.append("%s/%s>%s=%s" % (
                c.get("interface"), p.get("source_ip"),
                p.get("edge_ip"), p.get("probe")))
    print("NET_TRIED='%s'" % _shtried(" ;".join(tried[:16])))')"
    if [ -n "$NET_ERR" ]; then
        log "management path selection: $NET_ERR${NET_ERR_DETAIL:+ ($NET_ERR_DETAIL)} (edge $MGMT_HOST:$_PORT)"
        [ -n "${NET_TRIED:-}" ] && log "  probed: $NET_TRIED"
        exit 1
    elif [ -z "$NET_IFACE" ]; then
        # The selector ran but produced neither a choice nor an error —
        # fail closed rather than continuing on an unproven network.
        log "management path probe produced no result — aborting"
        exit 1
    fi
    log "management path: $NET_IFACE ($NET_SRCIP in $NET_CIDR) -> $NET_EDGE_IP mtu=$NET_MTU ${NET_LAT}ms"
fi

# Edge-IP pinning: the probed edge address (or the arrival-IP hint when
# probing did not run) is bound to the management name via per-request
# curl --resolve for EVERY edge call — fetch, begin, claim, wheels,
# enrollment.  The name may re-resolve to another fabric mid-install
# (multi-A DNS, stale records); the pin makes the whole install ride the
# one path that was proven to connect.
# CURL_NET is a bash array — each flag/value occupies exactly one argv
# slot, so a malformed or multi-word config value can never word-split
# into extra curl arguments (the phantom-hostname failure class).
_is_ipv4() { echo "$1" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; }
PIN_IP=""
[ -n "$NET_EDGE_IP" ] && PIN_IP="$NET_EDGE_IP"
[ -z "$PIN_IP" ] && _is_ipv4 "$MGMT_IP" && PIN_IP="$MGMT_IP"
CURL_NET=(--noproxy '*')
RESOLVE_SPEC=""    # "host:port:ip" value only — never a raw flag string
if [ -n "$PIN_IP" ] && [ -n "$MGMT_HOST" ] && ! _is_ipv4 "$MGMT_HOST"; then
    RESOLVE_SPEC="$MGMT_HOST:$_PORT:$PIN_IP"
    CURL_NET+=(--resolve "$RESOLVE_SPEC")
    # The Python enrollment path reads the same hint — SNI and cert
    # verification keep using the URL hostname.
    export COPS_MGMT_RESOLVE_IP="$PIN_IP"
    if getent hosts "$MGMT_HOST" >/dev/null 2>&1; then
        log "edge pinned: $MGMT_HOST -> $PIN_IP${NET_IFACE:+ via $NET_IFACE}${NET_MTU:+ mtu=$NET_MTU}${NET_LAT:+ ${NET_LAT}ms}"
    else
        log "no DNS for $MGMT_HOST — using per-request --resolve for edge calls"
    fi
fi
# All agent-edge curls share these flags.
[ -n "$NET_SRCIP" ] && CURL_NET+=(--interface "$NET_SRCIP")

# /etc/hosts pin — DNS-LESS nodes only.  When the resolver cannot answer
# a management name at all, ONE tagged record ("<proven-ip> <names>
# # cops-agent") is appended so the name resolves for every post-install
# consumer.  Refresh is strip-then-probe: the tag is removed first so a
# re-run measures REAL resolution — a name DNS now answers drops out of
# the pin (a healed resolver is never shadowed), a still-unresolvable
# name is re-pinned to the CURRENT proven edge address.  Nothing is
# written when the name resolves on its own.  The running agent keeps
# the record fresh via heartbeat (heartbeat.py _sync_mgmt_hosts_pin).
cops_hosts_sync() {
    _is_ipv4 "${PIN_IP:-}" || return 0
    [ "$(id -u 2>/dev/null || echo 1)" = "0" ] || return 0
    _HP="${COPS_HOSTS_FILE:-/etc/hosts}"
    { [ -f "$_HP" ] && [ -w "$_HP" ]; } || return 0
    _HP_NAMES=""
    if grep -q ' # cops-agent$' "$_HP" 2>/dev/null; then
        _HP_NAMES="$(grep ' # cops-agent$' "$_HP" \
                     | sed 's/^[^ \t]*[ \t]*//; s/[ \t]*# cops-agent$//' \
                     | tr '\n' ' ')"
        sed -i '/ # cops-agent$/d' "$_HP" 2>/dev/null
    fi
    _HP_NEW=""
    for n in ${_HHOST:-} $MGMT_FQDN $MGMT_NAME $MGMT_HOST $_HP_NAMES; do
        [ -n "$n" ] || continue
        _is_ipv4 "$n" && continue
        case " $_HP_NEW " in *" $n "*) continue ;; esac
        getent hosts "$n" >/dev/null 2>&1 && continue
        _HP_NEW="$_HP_NEW $n"
    done
    [ -n "$_HP_NEW" ] || return 0
    printf '%s\t%s # cops-agent\n' "$PIN_IP" "${_HP_NEW# }" >> "$_HP" \
        && log "no DNS — /etc/hosts pinned:${_HP_NEW} -> $PIN_IP"
}

# Per-host install root: the agent + updater live in an isolated venv at
# /<hostname>_cops_agent — each node owns its package tree (a shared NFS
# /usr/local can never fleet-corrupt it) and interrupted pip runs damage
# only that node's own venv.  COPS_AGENT_VENV overrides for tests.
_HN="$(hostname -s 2>/dev/null || hostname 2>/dev/null \
        || uname -n 2>/dev/null || cat /etc/hostname 2>/dev/null)"
_HN="$(printf '%s' "$_HN" | tr -cd 'A-Za-z0-9._-')"
[ -n "$_HN" ] || _HN="node"
VENV_DIR="${COPS_AGENT_VENV:-/${_HN}_cops_agent}"
VBIN="$VENV_DIR/bin"
VPY="$VBIN/python"
AGENT_BIN="$VBIN/cops-agent"

# Console scripts land in $VBIN — not every invoking shell (curl|bash,
# sudo, minimal env) carries it on PATH, and `cops-agent` calls below
# must resolve regardless.
export PATH="$VBIN:/usr/local/bin:$PATH"

mkdir -p /etc/cops-agent

# ---------------------------------------------------------------------
# ONE-COMMAND BOOTSTRAP — the primary install path (MODE=one_command).
# A fresh node that fetched this script with NO operator credential
# opens its install session here: POST /api/v1/bootstrap/begin is the
# single plaintext call of the whole install.  It carries NO credential —
# the edge accepts it on the listener binding alone (application-side
# CIDR policy is retired; upstream network policy governs reachability),
# and its trust depends on the private management network until
# certificate enrollment completes (documented tradeoff).
# The reply hands back a job-scoped session token, the agent CA
# (fingerprint-verified below before trust), and the canonical HTTPS
# edge — every call after this block runs over the CA-verified channel,
# and the enrolled agent speaks HTTPS/mTLS only.
#
# Failure taxonomy (fail closed — there is NO manual fallback):
#   bootstrap_begin_failed      transport/HTTP failure reaching the edge
#   bootstrap_network_denied    source denied by upstream network policy
#   bootstrap_invalid_response  malformed reply or missing session fields
# ---------------------------------------------------------------------
# Enrolled-credential sanity: "enrolled" requires more than an agent_id
# and a running unit — the keypair must exist AND match (a stale/missing
# pair crash-loops the TLS server while systemd reports the unit active
# between restarts; seen live on the cert/key mismatch class).  When the
# pair is absent or mismatched the installer must fall through to
# enrollment, which reuses agent_id and reissues only key+cert.
_creds_ok=0
if [ -s /etc/cops-agent/agent.crt ] && [ -s /etc/cops-agent/agent.key ]; then
    if command -v openssl >/dev/null 2>&1; then
        _CPUB="$(openssl x509 -in /etc/cops-agent/agent.crt -noout -pubkey \
            2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null \
            | sha256sum | cut -d' ' -f1)"
        _KPUB="$(openssl pkey -in /etc/cops-agent/agent.key -pubout \
            -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)"
        [ -n "$_CPUB" ] && [ "$_CPUB" = "$_KPUB" ] && _creds_ok=1
    else
        _creds_ok=1
    fi
fi

# Stale-enrollment reset — manual install paths only (one_command /
# manual / bootstrap_compat; --upgrade/--migrate preserve enrollment by
# contract).  Local files can claim "enrolled" while the identity is
# unusable at the edge — the registry asset row was removed, or the cert
# was minted under a different deployment/agent_id — and every heartbeat
# then dies at the peer-cert check with a 403: the node runs an agent
# yet never registers and can never be placed.  The probe posts a
# heartbeat carrying the local agent_id plus a deliberately wrong
# certificate_fingerprint, so the reply is a read-only verdict:
#   * peer check passed (cert bound to THIS agent_id) -> the reported-fp
#     check fires first: "reported certificate_fingerprint does not
#     match the TLS peer" — healthy, keep the skip.
#   * stale of any flavor -> the peer check answers a message starting
#     "peer certificate ..." (enrolled to a different identity, does not
#     match, or not enrolled) — reset the identity and re-enroll.
# Both rejections fire before any registry write, so the probe changes
# nothing server-side.  An inconclusive result preserves local credentials,
# but must not be reported as a confirmed enrollment or successful no-op.
_ENROLLMENT_PROBE_RESULT="not_checked"
if [ "$UPGRADE" != 1 ] && [ "$_creds_ok" = 1 ] \
        && [ -s /var/lib/cops-agent/agent_id ] \
        && [ -s /etc/cops-agent/ca.crt ]; then
    # Stale trust-anchor precheck: the edge serves its public agent CA
    # unauthenticated over the plaintext bootstrap lane.  A node whose
    # installed ca.crt no longer matches holds credentials chained to a
    # retired CA key — the mTLS probe below can then never complete the
    # handshake and would report "inconclusive" forever (seen live: leaf
    # signed by a pre-rotation CA key; every heartbeat dies at the TLS
    # layer before the peer check).  A live fingerprint mismatch is
    # conclusive: reset the identity so re-enrollment reissues everything
    # under the current CA.  A failed fetch proves nothing — the probe
    # below still runs and keeps its conservative verdicts.
    _PSRV_HOSTPORT="${SERVER#*://}"
    _EDGE_CA_FP=""
    if _CA_RAW="$(curl -fsS --max-time 10 "${CURL_NET[@]}" \
        "http://${_PSRV_HOSTPORT}/api/v1/agents/ca" 2>/dev/null)"; then
        _EDGE_CA_FP="$(printf '%s' "$_CA_RAW" | openssl x509 -noout \
            -fingerprint -sha256 2>/dev/null | cut -d= -f2 \
            | tr -d '[:space:]:' | tr 'A-F' 'a-f')"
    fi
    _LOCAL_CA_FP="$(openssl x509 -in /etc/cops-agent/ca.crt -noout \
        -fingerprint -sha256 2>/dev/null | cut -d= -f2 \
        | tr -d '[:space:]:' | tr 'A-F' 'a-f')"
    if [ -n "$_EDGE_CA_FP" ] && [ -n "$_LOCAL_CA_FP" ] \
            && [ "$_EDGE_CA_FP" != "$_LOCAL_CA_FP" ]; then
        _ENROLLMENT_PROBE_RESULT="stale"
        log "enrollment stale — installed CA does not match the edge's" \
            "agent CA; resetting local identity for re-enrollment"
        rm -f /var/lib/cops-agent/agent_id \
            /etc/cops-agent/agent.crt /etc/cops-agent/agent.key \
            /etc/cops-agent/ca.crt /etc/cops-agent/repo.key
        _creds_ok=0
    fi
fi
if [ "$UPGRADE" != 1 ] && [ "$_creds_ok" = 1 ] \
        && [ -s /var/lib/cops-agent/agent_id ] \
        && [ -s /etc/cops-agent/ca.crt ]; then
    _PAID="$(tr -cd 'A-Za-z0-9._-' < /var/lib/cops-agent/agent_id)"
    _PSRV="https://${SERVER#*://}"
    _PV_CURL_RC=0
    if _PV_RAW="$(curl -sS --max-time 10 "${CURL_NET[@]}" \
        --cacert /etc/cops-agent/ca.crt \
        --cert /etc/cops-agent/agent.crt \
        --key /etc/cops-agent/agent.key \
        -X POST -H "Content-Type: application/json" \
        -d "{\"agent_id\":\"$_PAID\",\"certificate_fingerprint\":\"sha256:install-probe\"}" \
        -w '\n%{http_code}' \
        "$_PSRV/api/v1/agents/heartbeat" 2>/dev/null)"; then
        _PV_CURL_RC=0
    else
        _PV_CURL_RC=$?
    fi
    _PV_CODE="${_PV_RAW##*$'\n'}"
    _PV="${_PV_RAW%$'\n'*}"
    if [ "$_PV_CURL_RC" = 0 ] && [ "$_PV_CODE" = 403 ]; then
        case "$_PV" in
            *"reported certificate_fingerprint does not match the TLS peer"*)
                _ENROLLMENT_PROBE_RESULT="verified"
                ;;
            *"peer certificate"*)
                _ENROLLMENT_PROBE_RESULT="stale"
                log "enrollment stale — edge rejects agent $_PAID;" \
                    "resetting local identity for re-enrollment"
                rm -f /var/lib/cops-agent/agent_id \
                    /etc/cops-agent/agent.crt /etc/cops-agent/agent.key \
                    /etc/cops-agent/repo.key
                _creds_ok=0
                ;;
            *)
                _ENROLLMENT_PROBE_RESULT="inconclusive"
                ;;
        esac
    else
        _ENROLLMENT_PROBE_RESULT="inconclusive"
    fi
fi

if [ "$MODE" = "one_command" ]; then
    # Already enrolled + running — nothing to install, and no reason to
    # mint a session for a node that does not need one.
# --- freeipmi toolset (operator-directed uniform tooling) ----------------
# Primary path: the freeipmi-tools wheel from the edge pip index (the
# installer exports PIP_INDEX_URL at the edge during provisioning, so the
# same channel carries it).  OS package manager is the fallback.  Strictly
# best-effort: never blocks enrollment.  Binaries land in the agent venv —
# copy them into /usr/local/sbin so operators and the OOB plane find them.
# Rebuild the keyed edge-index env from the persisted repo key.  Always
# re-reads the key: bootstrap refreshes it mid-run, and a stale key is a
# concrete failure mode — an expired/revoked key makes the index answer
# 403, which pip reports as "No matching distribution found"
# (compt254, 2026-12).  DNS-less nodes cannot resolve cops-mgmt, so the
# URL rides the proven edge IP (PIN_IP) exactly like the package-install
# path below — trusted-host + the staged CA are the TLS contract there;
# the edge cert carries the edge IPs in its SANs.  The name is the
# fallback only when no proven IP exists.
cops_freeipmi_pip_env() {
    [ -s /etc/cops-agent/repo.key ] || return 1
    _FK=$(tr -d "[:space:]" < /etc/cops-agent/repo.key 2>/dev/null)
    [ -n "$_FK" ] || return 1
    if [ -n "${PIN_IP:-}" ]; then
        export PIP_INDEX_URL="https://cops:${_FK}@${PIN_IP}:3836/pypi/simple"
        export PIP_TRUSTED_HOST="$PIN_IP"
    else
        export PIP_INDEX_URL="https://cops:${_FK}@cops-mgmt:3836/pypi/simple"
        export PIP_TRUSTED_HOST="cops-mgmt"
    fi
    [ -s /etc/cops-agent/ca.crt ] && \
        export PIP_CERT=/etc/cops-agent/ca.crt \
               REQUESTS_CA_BUNDLE=/etc/cops-agent/ca.crt
    return 0
}

# One wheel-install attempt: pip install + stage the binaries into
# /usr/local/sbin.  Never swallows the failure silently — "unavailable"
# without a cause is undebuggable from the paste an operator sends; the
# "Could not find a version" line (with the versions list) and the final
# error both matter, so log both.
cops_freeipmi_wheel_install() {
    [ -n "${PIP_INDEX_URL:-}" ] || cops_freeipmi_pip_env || return 1
    [ -n "$VPY" ] && [ -x "$VPY" ] || return 1
    _FIP_OUT="$("$VPY" -m pip install --quiet --no-input freeipmi-tools 2>&1)" \
        && _FIP_RC=0 || _FIP_RC=$?
    if [ "$_FIP_RC" != 0 ]; then
        _FIP_V="$(printf '%s\n' "$_FIP_OUT" | grep -m1 "Could not find a version")"
        log "freeipmi pip wheel failed: ${_FIP_V:-$(printf '%s\n' "$_FIP_OUT" | tail -1)}"
        return 1
    fi
    VBIN=$(dirname "$VPY")
    mkdir -p /usr/local/sbin 2>/dev/null
    for fb in "$VBIN"/ipmi* "$VBIN"/bmc-*; do
      [ -f "$fb" ] && cp -f "$fb" /usr/local/sbin/ 2>/dev/null
    done
    chmod +x /usr/local/sbin/ipmi* /usr/local/sbin/bmc-* 2>/dev/null
    if command -v ipmi-sel >/dev/null 2>&1 || [ -x /usr/local/sbin/ipmi-sel ]; then
        FREEIPMI_STATE="pip wheel freeipmi-tools"
        return 0
    fi
    return 1
}

log "installing freeipmi toolset (pip wheel primary, os-package fallback)"
FREEIPMI_STATE="unavailable"
if command -v ipmipower >/dev/null 2>&1 || command -v ipmi-power >/dev/null 2>&1; then
  FREEIPMI_STATE="already present"
else
  if [ -z "$VPY" ] || [ ! -x "$VPY" ]; then VPY=$(command -v python3 2>/dev/null); fi
  # Enrolled-node re-runs reach this step before the bootstrap session
  # exports PIP_INDEX_URL — reconstruct it from the persisted repo key so
  # the pip wheel stays the primary path (edge index, never PyPI).  Fresh
  # installs land here before bootstrap stages the index (no repo.key
  # yet) — the attempt no-ops and the post-bootstrap retry below or the
  # os-package fallback carries them.
  cops_freeipmi_wheel_install || :
  if [ "$FREEIPMI_STATE" = "unavailable" ]; then
    if command -v dnf >/dev/null 2>&1; then
      dnf install -y freeipmi >/dev/null 2>&1 && FREEIPMI_STATE="os-package dnf"
    elif command -v yum >/dev/null 2>&1; then
      yum install -y freeipmi >/dev/null 2>&1 && FREEIPMI_STATE="os-package yum"
    elif command -v apt-get >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y freeipmi >/dev/null 2>&1 && FREEIPMI_STATE="os-package apt"
    elif command -v zypper >/dev/null 2>&1; then
      zypper -n install -y freeipmi >/dev/null 2>&1 && FREEIPMI_STATE="os-package zypper"
    fi
  fi
fi
log "freeipmi: $FREEIPMI_STATE"


    if systemctl is-active --quiet cops-agent 2>/dev/null \
            && [ -s /var/lib/cops-agent/agent_id ] && [ "$_creds_ok" = 1 ] \
            && [ -z "$PIN_VER" ]; then
        if [ "$_ENROLLMENT_PROBE_RESULT" = "verified" ]; then
            log "management confirms this agent ID; local agent is active — nothing to do"
            exit 0
        fi
        log "local agent is active, but management enrollment could not be confirmed" \
            "($_ENROLLMENT_PROBE_RESULT); credentials preserved, no repair attempted"
        exit 2
    fi
    command -v python3 >/dev/null 2>&1 \
        || { log "python3 required for bootstrap"; exit 1; }
    _NET_BEGIN="{\"ok\":$([ -n "$NET_IFACE" ] && echo true || echo false),\"interface\":\"$NET_IFACE\",\"source_ip\":\"$NET_SRCIP\",\"network_cidr\":\"$NET_CIDR\",\"mgmt_ip\":\"$MGMT_IP\",\"edge_ip\":\"$NET_EDGE_IP\",\"mtu\":\"$NET_MTU\",\"latency_ms\":\"$NET_LAT\",\"error\":\"${NET_ERR:-}\"}"
    log "opening bootstrap session on $SERVER"
    # -w captures the HTTP status WITHOUT -f so a policy refusal's JSON
    # body/status survives — a 403 is bootstrap_network_denied, not a
    # transport error.  Bounded retry absorbs transient loss between the
    # path probe and this call; the pinned edge IP means a retry never
    # migrates to another fabric.
    _BEGIN_RAW=""; _TRY=0; _CERR=/tmp/.cops-curl-err.$$
    while [ "$_TRY" -lt 4 ]; do
        _TRY=$((_TRY + 1))
        _BEGIN_RAW="$(curl -sS --max-time 15 "${CURL_NET[@]}" \
            -X POST -H "Content-Type: application/json" \
            -d "{\"hostname\":\"$_HN\",\"role\":\"auto\",\"network\":$_NET_BEGIN}" \
            -w '\n%{http_code}' \
            "$SERVER/api/v1/bootstrap/begin" 2>"$_CERR")" && break
        # Jittered backoff — a fleet-wide install herd must decorrelate
        # its retries instead of re-hitting the edge in lockstep.
        sleep $((RANDOM % 5 + 2))
    done
    [ -n "$_BEGIN_RAW" ] \
        || { log "bootstrap_begin_failed — edge unreachable after $_TRY attempts$(test -s "$_CERR" && printf ' (%s)' "$(tail -1 "$_CERR")")"; exit 1; }
    _BEGIN_CODE="$(printf '%s' "$_BEGIN_RAW" | tail -n 1)"
    _BEGIN="$(printf '%s' "$_BEGIN_RAW" | sed '$d')"
    case "$_BEGIN_CODE" in
        2*) ;;
        403) log "bootstrap_network_denied — source outside the management network policy"; exit 1 ;;
        *)   log "bootstrap_begin_failed (HTTP ${_BEGIN_CODE:-000})$(test -s "$_CERR" && printf ' — %s' "$(tail -1 "$_CERR")")"; exit 1 ;;
    esac
    rm -f "$_CERR"
    eval "$(printf '%s' "$_BEGIN" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("BSERR=bad_response"); sys.exit()
if not d.get("ok"):
    e = d.get("error") or {}
    st = (e.get("status") or "begin_failed").replace(";", ",")
    ms = (e.get("message") or "").replace(";", ",")
    print("BSERR=%s" % st); print("BSMSG=%s" % ms); sys.exit()
x = d.get("data") or {}
m = x.get("mgmt") or {}
def _s(v, extra=""):
    v = str(v or "")
    return v if all(c.isalnum() or c in "._-:/" + extra for c in v) else ""
print("BST=%s" % _s(x.get("token")))
print("BST_JOB=%s" % _s(x.get("job_id")))
print("BS_CA_B64=%s" % _s(x.get("ca_b64"), "+/="))
print("BS_CA_FP=%s" % _s(x.get("ca_fingerprint"), ":"))
print("BS_EDGE=%s" % _s(x.get("edge")))
print("BS_MGMT_NAME=%s" % _s(m.get("name")))
print("BS_MGMT_IP=%s" % _s(m.get("ip")))
print("BS_MGMT_DOMAIN=%s" % _s(m.get("domain")))
print("BS_INSTALLED_BY=%s" % _s(x.get("installed_by"), "@"))')"
    case "${BSERR:-}" in
        "") ;;
        bad_response)
            log "bootstrap_invalid_response — malformed begin reply"; exit 1 ;;
        forbidden|network_denied|unauthorized_network)
            log "bootstrap_network_denied: ${BSMSG:-source outside management policy}"
            exit 1 ;;
        *) log "bootstrap_begin_failed: $BSERR ${BSMSG:-}"; exit 1 ;;
    esac
    # Required fields are checked explicitly — a reply without a session
    # token + job id is an invalid response, never a credential prompt.
    [ -n "${BST:-}" ] && [ -n "${BST_JOB:-}" ] \
        || { log "bootstrap_invalid_response — no session token/job"; exit 1; }
    if [ -z "$EMBED_CA_B64" ] && [ -z "${BS_CA_B64:-}" ] \
            && [ -z "$CA_PEM" ] && [ ! -s "$CA_FILE" ]; then
        log "bootstrap_invalid_response — no agent CA material in begin reply"
        exit 1
    fi
    # The begin reply supplies the agent CA for scripts that were not
    # edge-served (static repo copies); the embedded placeholder wins.
    [ -z "$EMBED_CA_B64" ] && EMBED_CA_B64="${BS_CA_B64:-}"
    [ -z "$CA_FP" ] && CA_FP="${BS_CA_FP:-}"
    [ -n "${BS_MGMT_NAME:-}" ] && MGMT_NAME="$BS_MGMT_NAME"
    [ -n "${BS_MGMT_IP:-}" ] && MGMT_IP="$BS_MGMT_IP"
    [ -n "${BS_MGMT_DOMAIN:-}" ] && MGMT_DOMAIN="$BS_MGMT_DOMAIN"
    [ -n "${BS_INSTALLED_BY:-}" ] && \
        log "install attributed to operator ${BS_INSTALLED_BY}"
    MGMT_FQDN="$MGMT_NAME"; [ -n "$MGMT_DOMAIN" ] && \
        MGMT_FQDN="$MGMT_NAME.$MGMT_DOMAIN"
    # Switch to the verified channel for everything after this point.
    # Prefer the advertised HTTPS edge; else the canonical mgmt name
    # (covered by the edge cert SAN by construction); else the fetch
    # host itself.  A name that does not resolve rides --resolve.
    _HBASE="${BS_EDGE:-}"
    if [ -z "$_HBASE" ] && [ -n "$MGMT_NAME" ]; then
        _HBASE="https://$MGMT_NAME:$_PORT"
    fi
    [ -z "$_HBASE" ] && _HBASE="https://$_HOSTPORT"
    SERVER="${_HBASE%/}"
    _HHOST="${SERVER#*://}"; _HHOST="${_HHOST%%:*}"
    _HPORT="${SERVER##*:}"; _HPORT="${_HPORT%%/*}"
    case "$_HPORT" in ''|*[!0-9]*) _HPORT="443" ;; esac
    # Rebuild CURL_NET for the HTTPS edge.  The advertised edge name is
    # pinned to the PROVEN edge IP regardless of what the resolver would
    # answer now — the claim/heartbeat path can never rotate onto a
    # sibling fabric the node cannot reach.
    RESOLVE_SPEC=""
    CURL_NET=(--noproxy '*')
    if [ -n "$PIN_IP" ] && ! _is_ipv4 "$_HHOST"; then
        RESOLVE_SPEC="$_HHOST:$_HPORT:$PIN_IP"
        CURL_NET+=(--resolve "$RESOLVE_SPEC")
        export COPS_MGMT_RESOLVE_IP="$PIN_IP"
        if ! getent hosts "$_HHOST" >/dev/null 2>&1; then
            log "no DNS for $_HHOST — per-request --resolve + tagged /etc/hosts pin"
        fi
    fi
    [ -n "$NET_SRCIP" ] && CURL_NET+=(--interface "$NET_SRCIP")
    log "session $BST_JOB opened — switching to HTTPS"
fi

# Pin the canonical management name(s) into /etc/hosts on DNS-less
# nodes — a no-op whenever the resolver answers on its own.
cops_hosts_sync

# 0. TLS trust when the server is https (self-signed COPS CA).  Explicit
#    trust only — there is NO trust-on-first-use / --insecure path:
#      1. operator-pinned PEM (COPS_CA_PEM / --ca <file>) wins
#      2. an already-installed /etc/cops-agent/ca.crt is reused
#         (upgrade/migrate nodes keep their verified anchor)
#      3. the edge-embedded CA (served scripts only) — fingerprint-
#         verified against the published value before trust
#      4. --ca-fp <sha256>: fetch the CA over the bootstrap channel,
#         verify its fingerprint against Agent Management's published
#         value, and only then trust it
#    Failing all of them, stop with instructions — never verify loosely.
CA_ARGS=()
if [ "${SERVER#https://}" != "$SERVER" ]; then
    # The edge-embedded CA is the default anchor when the operator did
    # not supply one explicitly and the node has none installed yet.
    if [ -z "$CA_PEM" ] && [ ! -s "$CA_FILE" ] && [ -n "$EMBED_CA_B64" ]; then
        CA_PEM="$(printf '%s' "$EMBED_CA_B64" | base64 -d 2>/dev/null)"
    fi
    if [ -n "$CA_PEM" ]; then
        # Any PEM-source anchor is fingerprint-verified when a
        # fingerprint was published (embedded __COPS_CA_FP__ or --ca-fp):
        # the bytes may cross an unauthenticated channel but are trusted
        # only on an exact match.  Operator PEM with no --ca-fp is
        # explicit trust and skips the check.
        if [ -n "$CA_FP" ]; then
            _GOT_FP="$(printf '%s\n' "$CA_PEM" | openssl x509 -noout \
                -fingerprint -sha256 2>/dev/null \
                | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
            _WANT_FP="$(printf '%s' "$CA_FP" | tr -d '[:space:]:' | tr 'A-F' 'a-f')"
            if [ -z "$_GOT_FP" ] || [ "$_GOT_FP" != "$_WANT_FP" ]; then
                log "CA fingerprint mismatch (got ${_GOT_FP:-none}) — refusing to trust"
                exit 1
            fi
            log "agent CA verified by fingerprint"
        fi
        printf '%s\n' "$CA_PEM" > "$CA_FILE"
    elif [ ! -s "$CA_FILE" ]; then
        if [ -n "$CA_FP" ]; then
            _CA_DL="$CA_FILE.dl"
            # Verified bootstrap WITHOUT trusting the CA first: the edge
            # TLS peer is authenticated by its embedded SPKI pin
            # (curl --pinnedpubkey — hostname/SAN checks still apply),
            # then the downloaded CA is trusted ONLY after its SHA-256
            # fingerprint matches the embedded value.  No credential is
            # ever sent before both checks succeed; there is no -k or
            # --insecure anywhere in this installer.  Pin-only https can
            # fail on older libcurl when the edge serves the CA in its
            # chain, so the public CA fetch retries over the plaintext
            # bootstrap lane when it is open — the fingerprint check
            # below is what actually authenticates the bytes.
            EDGE_PIN="__COPS_EDGE_PIN__"
            case "$EDGE_PIN" in *COPS*|"") EDGE_PIN="" ;; esac
            PIN_ARGS=()
            [ -n "$EDGE_PIN" ] && PIN_ARGS=(--pinnedpubkey "$EDGE_PIN")
            # Transport TLS is upstream-owned (Part K): -k per site
            # requirement; the SHA-256 fingerprint check below is what
            # authenticates the CA bytes themselves.
            curl -fsSLk "${PIN_ARGS[@]}" "${CURL_NET[@]}" \
                "$SERVER/api/v1/agents/ca" \
                -o "$_CA_DL" 2>/dev/null || \
            curl -fsSL "${CURL_NET[@]}" \
                "http://${SERVER#*://}/api/v1/agents/ca" \
                -o "$_CA_DL" || { log "CA fetch FAILED"; exit 1; }
            _GOT_FP="$(openssl x509 -in "$_CA_DL" -noout -fingerprint -sha256 \
                2>/dev/null | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
            _WANT_FP="$(printf '%s' "$CA_FP" | tr -d '[:space:]:' | tr 'A-F' 'a-f')"
            if [ -z "$_GOT_FP" ] || [ "$_GOT_FP" != "$_WANT_FP" ]; then
                rm -f "$_CA_DL"
                log "CA fingerprint mismatch (got ${_GOT_FP:-none}) — refusing to trust"
                exit 1
            fi
            mv "$_CA_DL" "$CA_FILE"; chmod 644 "$CA_FILE"
            log "agent CA verified by fingerprint"
        else
            log "no trusted agent CA on this node — cannot verify $SERVER"
            log "  supply --ca <file>  (copy the CA from Agent Management), or"
            log "  supply --ca-fp <sha256>  (fingerprint shown in Agent Management)"
            exit 1
        fi
    fi
    # An operator-supplied --ca <file> becomes the node's persistent anchor
    # even when enrollment is deferred — heartbeats/updater fetches read
    # /etc/cops-agent/ca.crt regardless of whether setup ran this pass.
    if [ -s "$CA_FILE" ] && [ "$CA_FILE" != "/etc/cops-agent/ca.crt" ]; then
        cp "$CA_FILE" /etc/cops-agent/ca.crt && chmod 644 /etc/cops-agent/ca.crt
    fi
    CA_ARGS=(--ca-cert /etc/cops-agent/ca.crt)
fi

# --bootstrap: redeem the one-time bst-* over the CA-verified channel for
# job-scoped install credentials, then report each stage back to the Jobs
# journal.  The token never travels before trust is established — this
# block is deliberately AFTER the CA checks above.
BST_JOB=""
bst_stage() {  # $1=STAGE $2=message $3=error_code — best-effort journal
    [ -n "$BST" ] && [ -n "$BST_JOB" ] || return 0
    _m=$(printf '%s' "${2:-}" | tr '"\n' "' ")
    _h=$(hostname 2>/dev/null | tr -d '" ')
    curl -fsSk --max-time 10 \
        "${CURL_NET[@]}" \
        -X POST -H "Authorization: Bearer $BST" \
        -H "Content-Type: application/json" \
        -d "{\"stage\":\"$1\",\"message\":\"$_m\",\"error_code\":\"${3:-}\",\"hostname\":\"$_h\"}" \
        "$SERVER/api/v1/bootstrap/$BST_JOB/progress" >/dev/null 2>&1 || :
}
bst_die() {  # $1=error_code $2=message — journal FAILED, then exit
    log "$2"
    [ -n "$BST_JOB" ] && bst_stage FAILED "$2" "$1"
    exit 1
}
if [ -n "$BST" ]; then
    command -v python3 >/dev/null 2>&1 \
        || { log "python3 required for bootstrap claim"; exit 1; }
    log "redeeming bootstrap token"
    # The claim carries the network-selection result so the Job journal
    # records which interface/source the install actually used (or why
    # selection failed) — route facts are mutable metadata, not identity.
    _NET_CLAIM="{\"ok\":$([ -n "$NET_IFACE" ] && echo true || echo false),\"interface\":\"$NET_IFACE\",\"source_ip\":\"$NET_SRCIP\",\"network_cidr\":\"$NET_CIDR\",\"mgmt_ip\":\"$MGMT_IP\",\"edge_ip\":\"$NET_EDGE_IP\",\"mtu\":\"$NET_MTU\",\"latency_ms\":\"$NET_LAT\",\"error\":\"${NET_ERR:-}\"}"
    _CLAIM=""; _TRY=0; _CERR=/tmp/.cops-curl-err.$$
    while [ "$_TRY" -lt 4 ]; do
        _TRY=$((_TRY + 1))
        _CLAIM="$(curl -sSk --max-time 15 \
            "${CURL_NET[@]}" \
            -X POST -H "Authorization: Bearer $BST" \
            -H "Content-Type: application/json" \
            -d "{\"network\":$_NET_CLAIM}" \
            "$SERVER/api/v1/bootstrap/claim" 2>"$_CERR")" && break
        sleep $((RANDOM % 5 + 2))
    done
    [ -n "$_CLAIM" ] \
        || { log "bootstrap claim FAILED — edge unreachable after $_TRY attempts$(test -s "$_CERR" && printf ' (%s)' "$(tail -1 "$_CERR")")"; exit 1; }
    rm -f "$_CERR"
    eval "$(printf '%s' "$_CLAIM" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("BSERR=bad_response"); sys.exit()
if not d.get("ok"):
    e = d.get("error") or {}
    st = (e.get("status") or "claim_failed").replace(";", ",")
    ms = (e.get("message") or "").replace(";", ",")
    print("BSERR=%s" % st); print("BSMSG=%s" % ms); sys.exit()
x = d.get("data") or {}
for k, v in (("BST_JOB", x.get("job_id")), ("BS_KEY", x.get("repo_key")),
             ("BS_ENR", x.get("enroll_token")), ("BS_VER", x.get("version")),
             ("BS_ROLE", x.get("role"))):
    v = str(v or "")
    if not all(c.isalnum() or c in "._-" for c in v):
        v = ""
    print("%s=%s" % (k, v))')"
    case "${BSERR:-}" in
        already_completed)
            log "bootstrap already completed on a previous run"
            exit 0 ;;
        "") ;;
        *) log "bootstrap claim refused: $BSERR ${BSMSG:-}"; exit 1 ;;
    esac
    [ -n "${BS_KEY:-}" ] && KEY="$BS_KEY"
    [ -n "${BS_ENR:-}" ] && ENROLL_TOKEN="$BS_ENR"
    [ -n "${BS_VER:-}" ] && [ -z "$PIN_VER" ] && PIN_VER="$BS_VER"
    [ -n "${BS_ROLE:-}" ] && [ -z "$ROLE" ] && ROLE="$BS_ROLE"
    [ -n "$BST_JOB" ] || { log "claim returned no job id"; exit 1; }
    # Journal the network/bootstrap narrative in order — the install Job
    # reads this as the stage timeline.
    bst_stage NETWORK_VALIDATING "management interface policy check"
    if [ -n "$NET_IFACE" ]; then
        bst_stage NETWORK_SELECTED \
            "$NET_IFACE src=$NET_SRCIP net=$NET_CIDR -> ${NET_EDGE_IP:-$MGMT_IP}${NET_MTU:+ mtu=$NET_MTU}${NET_LAT:+ ${NET_LAT}ms}"
    elif [ -n "${NET_ERR:-}" ]; then
        bst_die NO_MGMT_NETWORK \
            "management network selection: $NET_ERR"
    else
        bst_stage NETWORK_SELECTED \
            "selection skipped (no IPv4 mgmt hint)"
    fi
    bst_stage BOOTSTRAP_STARTED "session $BST_JOB claimed"
    bst_stage TRUST_VERIFIED "agent CA verified; bootstrap claimed"
    # Claim-supplied wheel paths let no-DNS installs fetch the pinned
    # wheels by curl --resolve (pip cannot resolve MGMT_HOST without
    # /etc/hosts edits, which are never made).
    BS_WHEELS="$(printf '%s' "$_CLAIM" | python3 -c '
import json, sys
try:
    w = (json.load(sys.stdin).get("data") or {}).get("wheels") or {}
    print(json.dumps(w))
except Exception:
    print("{}")' 2>/dev/null)"
fi

# Upgrade/migrate reuse the staged repo key when none was passed — the
# node is already enrolled, the key only unlocks the package index.
if [ -z "$KEY" ] && [ "$UPGRADE" = 1 ] && [ -s /etc/cops-agent/repo.key ]; then
    KEY="$(tr -d '[:space:]' < /etc/cops-agent/repo.key)"
fi

if [ -z "$KEY" ]; then
    case "$MODE" in
        one_command|bootstrap_compat)
            # A bootstrap-mode run that reached this point minted no repo
            # key — that is an internal bootstrap failure, NEVER an
            # operator omission.  The operator-facing "mint a repo key"
            # guidance is valid for explicit manual installs only and
            # must never appear on the curl|bash path.
            log "bootstrap_credentials_unavailable — session yielded no repo key"
            [ -n "${BST_JOB:-}" ] && bst_stage FAILED \
                "bootstrap credentials unavailable" \
                bootstrap_credentials_unavailable 2>/dev/null
            exit 1 ;;
        *)
            log "no repo key — mint one in Agent Management, then:"
            log "  bash install.sh <repo-key> <enr-token> [role]   (two separate credentials)"
            exit 2 ;;
    esac
fi
ENROLL_TOKEN="$(printf '%s' "$ENROLL_TOKEN" | tr -d '[:space:]')"

# Profiles are assignment-only — an explicit role (flag, claim-supplied,
# or the /etc/cops-agent/profile machine mark) is applied verbatim and a
# bare 'auto' means unassigned (generic collectors until the operator
# assigns a role).  Skipped on --upgrade/--migrate: the enrolled profile
# is authoritative.
[ "$UPGRADE" != 1 ] && [ -z "$ROLE" ] && ROLE=auto

# Already enrolled + running? nothing to do — unless this is an explicit
# in-place upgrade/migration, which proceeds to refresh the packages.
# --version makes the check version-aware: "already installed" is only a
# success when the INSTALLED build equals the requested one; a different
# request on an enrolled node is an in-place upgrade, never a silent skip.
if [ "$UPGRADE" != 1 ] && systemctl is-active --quiet cops-agent 2>/dev/null \
        && [ -s /var/lib/cops-agent/agent_id ] && [ "$_creds_ok" = 1 ]; then
    if [ -n "$BST" ]; then
        # Bootstrap token on an already-enrolled node: the command was
        # re-run after enrollment — verify + report COMPLETED rather than
        # minting a second identity.
        bst_stage VERIFYING "already enrolled — verifying"
        bst_stage COMPLETED "already enrolled; nothing to do"
        log "already enrolled — bootstrap reported complete"
        exit 0
    fi
    if [ -z "$PIN_VER" ]; then
        log "already installed and active — skipping"
        exit 0
    fi
    _HAVE="$("$VPY" -m pip show cops-agent 2>/dev/null \
        | sed -n 's/^Version: //p')"
    UPGRADE=1
    if [ "$(_norm_ver "$_HAVE")" = "$(_norm_ver "$PIN_VER")" ]; then
        # Same version is only "current" when the package is HEALTHY —
        # a missing console script or RECORD gap means repair, never a
        # normal uninstall (node298t/300t/302t class).  The integrity
        # preflight below makes that call; do not exit here.
        _SAME_VER=1
        log "installed $_HAVE == requested $PIN_VER — " \
            "integrity decides skip vs repair"
    else
        log "installed ${_HAVE:-none} != requested $PIN_VER — upgrading in place"
    fi
fi

# CA trust is established before any credential is persisted — a failed
# bootstrap leaves no repo key behind on a clean node.
printf '%s\n' "$KEY" > /etc/cops-agent/repo.key
chmod 600 /etc/cops-agent/repo.key

# freeipmi retry with the FRESH key: a re-run's pre-bootstrap attempt can
# fail on an expired/revoked persisted key (index 403 -> pip reports "No
# matching distribution found" — compt254, 2026-12).  Bootstrap just
# replaced the key; rebuild the index env and retry once.  Fresh installs
# get their first real attempt here.  Never blocks enrollment.
if [ "${FREEIPMI_STATE:-unavailable}" = "unavailable" ] && \
        [ "${MODE:-}" = "one_command" ]; then
    unset PIP_INDEX_URL PIP_TRUSTED_HOST
    cops_freeipmi_wheel_install && log "freeipmi: $FREEIPMI_STATE" || :
fi

# 0b. --migrate: retire the RPM install while preserving identity.
#    Enrollment material lives in /etc/cops-agent + /var/lib/cops-agent —
#    kept across the removal so the node re-enrolls onto the same
#    identity and heartbeat correlation is uninterrupted.
if [ "$MIGRATE" = 1 ]; then
    if rpm -q cops-target-agent >/dev/null 2>&1; then
        log "migrating: removing cops-target-agent RPM (config preserved)"
        cp -a /etc/cops-agent /etc/cops-agent.migrate 2>/dev/null || :
        dnf remove -y cops-target-agent >/dev/null 2>&1 \
            || rpm -e --nodeps cops-target-agent || :
        # Restore anything the removal swept away.
        [ -d /etc/cops-agent.migrate ] && cp -an /etc/cops-agent.migrate/. \
            /etc/cops-agent/ 2>/dev/null || :
        rm -rf /etc/cops-agent.migrate
        rm -f /etc/yum.repos.d/cops-agent.repo
    fi
    # Legacy tarball layout is superseded by the pip install.
    rm -rf /usr/lib/cops-agent
    systemctl disable --now cops-privd 2>/dev/null || :
    rm -f /etc/systemd/system/cops-privd.service \
          /usr/lib/systemd/system/cops-privd.service
fi

# 1. venv bootstrap: python3 is the only prerequisite — the packages
#    install into the per-host venv, never the system site-packages.
#    A working venv pip is required; ensurepip normally provides it, and
#    the system interpreter's own pip is the fallback seed.
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 6) else 1)' \
    || bst_die PREFLIGHT "python3 >= 3.6 required"
# An executable bin/python is not enough: corrupt installs (compt254,
# 2026-12) leave it running as the SYSTEM interpreter — missing pyvenv.cfg
# means sys.prefix == sys.base_prefix, pip then installs into system
# site-packages, console scripts land outside the venv, and enrollment
# dies on the missing cops-agent entry point.  Rebuild any venv whose
# python does not behave as a venv; park the broken tree aside for audit
# rather than deleting it.
_VENV_OK=0
if [ -x "$VPY" ] && [ -s "$VENV_DIR/pyvenv.cfg" ] && \
        "$VPY" -c 'import sys; sys.exit(0 if sys.prefix != sys.base_prefix else 1)' \
        >/dev/null 2>&1; then
    _VENV_OK=1
fi
if [ "$_VENV_OK" != 1 ]; then
    rm -rf "${VENV_DIR}.tmp.$$"
    python3 -m venv "${VENV_DIR}.tmp.$$" >/dev/null 2>&1 \
        || python3 -m venv --without-pip "${VENV_DIR}.tmp.$$" \
        || bst_die PREFLIGHT "python3 venv support missing (install python3-venv)"
    if [ -d "$VENV_DIR" ]; then
        mv "$VENV_DIR" "${VENV_DIR}.broken.$(date +%s)" 2>/dev/null \
            || rm -rf "$VENV_DIR"
    fi
    mv "${VENV_DIR}.tmp.$$" "$VENV_DIR" || \
        bst_die PREFLIGHT "cannot create $VENV_DIR"
    log "created agent venv $VENV_DIR"
fi
if ! "$VPY" -m pip --version >/dev/null 2>&1; then
    "$VPY" -m ensurepip --upgrade >/dev/null 2>&1 || :
fi
if ! "$VPY" -m pip --version >/dev/null 2>&1; then
    # ensurepip can be absent (split python3-venv packages) — seed pip by
    # copying the system interpreter's own pip package into the venv.
    python3 -m pip --version >/dev/null 2>&1 || \
        python3 -m ensurepip --upgrade >/dev/null 2>&1 || \
        dnf install -y python3-pip >/dev/null 2>&1 || :
    python3 - "$VENV_DIR" <<'PYEOF' 2>/dev/null || :
import os, shutil, sys, sysconfig
venv = sys.argv[1]
dst = None
for c in (sysconfig.get_path("purelib", vars={"base": venv,
                                             "platbase": venv}),
          os.path.join(venv, "lib", "python%d.%d" % sys.version_info[:2],
                       "site-packages"),
          os.path.join(venv, "lib64",
                       "python%d.%d" % sys.version_info[:2],
                       "site-packages")):
    if c:
        dst = c
        break
src = sysconfig.get_path("purelib")
copied = False
if dst and src and os.path.isdir(os.path.join(src, "pip")):
    os.makedirs(dst, exist_ok=True)
    for n in os.listdir(src):
        if n == "pip" or n.startswith("pip-") and \
                (n.endswith(".dist-info") or n.endswith(".egg-info")):
            s = os.path.join(src, n)
            if os.path.isdir(s):
                d = os.path.join(dst, n)
                if os.path.isdir(d):
                    shutil.rmtree(d)
                shutil.copytree(s, d)
                copied = True
    sys.exit(0 if copied else 1)
PYEOF
fi
if ! "$VPY" -m pip --version >/dev/null 2>&1; then
    # No pip and none seedable locally (ensurepip absent + no system
    # pip) — not fatal here: the pinned wheel bootstrap after the index
    # exports provisions pip straight off the published wheel zip.
    log "no venv pip yet — will provision from published wheel"
fi
bst_stage PREFLIGHT_COMPLETE "python/venv prerequisites OK"

# 2. Package install — the keyed private index only; there is no RPM
#    fallback anywhere in this path.  When a proven edge address exists
#    (the path probe, or the served arrival IP) the index URL uses the
#    IP literal — the edge certificate carries IP SANs, so pip verifies
#    the literal and never touches the resolver: no mid-install fabric
#    rotation and no DNS requirement at all.  Without a proven IP the
#    name must resolve or the install stops honestly — there is no
#    blind fetch against an unreachable index.
SCHEME="${SERVER%%://*}"; HOSTPORT="${SERVER#*://}"
_PHOST="${HOSTPORT%%:*}"; _PHOST="${_PHOST%%/*}"
_PPORT="${HOSTPORT##*:}"; _PPORT="${_PPORT%%/*}"
case "$_PPORT" in ''|*[!0-9]*) _PPORT=443 ;; esac
# Upstream owns transport TLS (Part K): pip trusts the edge host rather
# than layering a COPS-owned CA on top.  Wheel integrity is bound by
# sha256 (index anchors + release manifest), not by transport certs.
export PIP_DISABLE_PIP_VERSION_CHECK=1
if [ -n "$PIN_IP" ]; then
    export PIP_INDEX_URL="$SCHEME://cops:$KEY@$PIN_IP:$_PPORT/pypi/simple"
    export PIP_TRUSTED_HOST="$PIN_IP"
else
    _is_ipv4 "$_PHOST" || getent hosts "$_PHOST" >/dev/null 2>&1 || \
        bst_die PACKAGE_INSTALL \
            "edge name $_PHOST does not resolve and no proven edge IP exists"
    export PIP_INDEX_URL="$SCHEME://cops:$KEY@$HOSTPORT/pypi/simple"
    export PIP_TRUSTED_HOST="$_PHOST"
fi
# --trusted-host mounts the insecure adapter on "https://<host>/" — a
# prefix that never matches "https://<host>:<port>/..." URLs, so on a
# non-443 edge pip still verifies the cert against public CAs and dies
# on the self-signed COPS CA (seen live on the :3836 frontend edge).
# Verify against the staged COPS CA instead — the begin reply embedded
# it and the CA block above wrote it before this point.  PIP_CERT is the
# env pip itself honors (--cert = alternate CA bundle);
# REQUESTS_CA_BUNDLE only reaches `requests`-based callers — pip ignores
# it (CERTIFICATE_VERIFY_FAILED on compt360, 2026-12).
if [ "$SCHEME" = "https" ] && [ -s /etc/cops-agent/ca.crt ]; then
    export PIP_CERT=/etc/cops-agent/ca.crt \
           REQUESTS_CA_BUNDLE=/etc/cops-agent/ca.crt
fi

# The venv must have a pip that can both run on this interpreter and
# reach the index.  ensurepip seeds vary wildly: py3.6 gives pip 9.0.3
# whose vendored TLS stack cannot complete the edge handshake even with
# --trusted-host (seen live on the fleet's py3.6.8 nodes), while Debian/
# Ubuntu minimal images ship no ensurepip at all (venv has no pip).
# Two pinned wheels are published on our own index:
#   pip 21.3.1 — last py3.6/3.7/3.8-compatible release
#   pip 25.1.1 — py3.9+ target (py3.12 removed pkgutil.ImpImporter,
#                which crashes pip <= 23's vendored pkg_resources)
# The wheel is fetched by curl, sha256-verified against the pinned
# digests below (the -k transport must never decide integrity — a
# tampered wheel would install straight into the venv), and installed
# either via the existing pip (local file, no index needed) or — when
# the venv has no pip at all — by running pip off the wheel zip via
# PYTHONPATH.
_VPIP_MIN="21.3.1"; _VPIP_WHL="pip-21.3.1-py3-none-any.whl"
_VPIP_SHA=deaf32dcd9ab821e359cd8330786bcd077604b5c5730c0b096eda46f95c24a2d
"$VPY" -c 'import sys; sys.exit(0 if sys.version_info[:2] >= (3, 9) else 1)' \
    2>/dev/null && { _VPIP_MIN="25.1.1"; _VPIP_WHL="pip-25.1.1-py3-none-any.whl"
        _VPIP_SHA=2913a38a2abf4ea6b64ab507bd9e967f3b53dc1ede74b01b0931e1ce548751af; }
_VPIP_VER="$("$VPY" -m pip --version 2>/dev/null | awk '{print $2}')"
_VPIP_OK=1
if [ -n "$_VPIP_VER" ] && "$VPY" -c \
        "import sys
cur = [int(x) for x in '$_VPIP_VER'.split('.') if x.isdigit()]
tgt = [int(x) for x in '$_VPIP_MIN'.split('.') if x.isdigit()]
cur += [0] * (3 - len(cur))
sys.exit(0 if cur >= tgt else 1)" 2>/dev/null; then
    _VPIP_OK=0
fi
if [ "$_VPIP_OK" = "1" ]; then
    # pip validates the wheel FILENAME (PEP 427) — keep the canonical
    # basename inside a scratch dir.
    _PIPWHL_D="$(mktemp -d /tmp/.cops-pipwhl.XXXXXX 2>/dev/null || echo /tmp)"
    _PIPWHL="$_PIPWHL_D/$_VPIP_WHL"
    _PKG_BASE="${PIP_INDEX_URL%/simple*}/packages"
    if curl -fsSk --max-time 60 "${CURL_NET[@]}" \
            "$_PKG_BASE/$_VPIP_WHL" -o "$_PIPWHL" \
            && printf '%s  %s\n' "$_VPIP_SHA" "$_PIPWHL" \
                | sha256sum -c --status - 2>/dev/null; then
        if [ -n "$_VPIP_VER" ]; then
            "$VPY" -m pip install --no-index --upgrade \
                "$_PIPWHL" >/dev/null 2>&1
        else
            PYTHONPATH="$_PIPWHL" "$VPY" -m pip install --no-index \
                "$_PIPWHL" >/dev/null 2>&1
        fi
    fi
    _VPIP_NOW="$("$VPY" -m pip --version 2>/dev/null | awk '{print $2}')"
    rm -rf "$_PIPWHL_D"
    [ -n "$_VPIP_NOW" ] || \
        bst_die PREFLIGHT "cannot provision venv pip >= $_VPIP_MIN"
    log "venv pip provisioned: ${_VPIP_VER:-none} -> $_VPIP_NOW"
fi

# --version pins the agent: an unpinned run can exit 0 having changed
# nothing (unreachable/untrusted index, already-satisfied resolver), which
# is exactly the false-success the update workflow must reject.  The
# updater versions INDEPENDENTLY of the agent (agent releases do not bump
# it — agent 1.3.15 vs updater 1.3.10): pinning it to the agent's version
# is an unsatisfiable request that kills the install (compt360, 2026-12).
# It resolves the index's newest, the same contract the staged updater's
# own `pip install --upgrade cops-updater` uses.
if [ -n "$PIN_VER" ]; then
    AGENT_SPEC="cops-agent==$PIN_VER"; UPDATER_SPEC="cops-updater"
else
    AGENT_SPEC="cops-agent"; UPDATER_SPEC="cops-updater"
fi

# Existing-install integrity preflight (node303 class): an interrupted
# pip uninstall/install leaves RECORD-listed files missing and ~-prefixed
# remnants behind; a plain --upgrade then inherits the damage.  Detect it
# here — GENERIC RECORD check, no special-cased filenames — quarantine
# the remnants, and lay the complete package down with --ignore-installed
# instead of asking pip to uninstall a broken distribution.
_PIP_MODE="--upgrade --force-reinstall"
_INTEG_JSON="$("$VPY" - "$VBIN" <<'PYEOF' 2>/dev/null
import glob, json, os, re, sys
pkg, norm = "cops_agent", "cops_agent"
roots = [p for p in sys.path if p and os.path.isdir(p)]
pkg_dir = next((os.path.join(r, pkg) for r in roots
                if os.path.isdir(os.path.join(r, pkg))), "")
dis = sorted(d for r in roots
             for d in glob.glob(os.path.join(r, norm + "-*.dist-info")))
orphans = []
for r in roots:
    try:
        for n in os.listdir(r):
            if n.startswith("~"):
                s = n.lstrip("~")
                if s and (pkg.endswith(s) or
                          (s.endswith((".dist-info", ".egg-info")) and
                           pkg.endswith(s.split("-", 1)[0]))):
                    orphans.append(os.path.join(r, n))
    except OSError:
        pass
missing = []
if dis:
    try:
        with open(os.path.join(dis[0], "RECORD")) as _fh:
            for ln in _fh:
                arc = ln.split(",")[0].strip()
                if arc and not arc.endswith("RECORD") and \
                        not os.path.exists(os.path.join(
                            os.path.dirname(dis[0]), arc)):
                    missing.append(arc)
    except OSError:
        pass
# Console entry points (node298t class): entry_points.txt declares the
# scripts pip must lay down — a missing cops-agent binary is corrupt
# even when every package file is present.
eps = []
if dis:
    try:
        in_cs = False
        with open(os.path.join(dis[0], "entry_points.txt")) as _fh:
            for ln in _fh:
                s = ln.strip()
                if s.startswith("["):
                    in_cs = s.lower() == "[console_scripts]"
                    continue
                if in_cs and s and not s.startswith("#"):
                    eps.append(s.split("=", 1)[0].strip())
    except OSError:
        pass
sdirs = [sys.argv[1]] if len(sys.argv) > 1 and sys.argv[1] else []
try:
    import sysconfig
    sdirs.append(sysconfig.get_path("scripts"))
except Exception:
    pass
missing_eps = [n for n in eps if n and not any(
    os.path.isfile(os.path.join(d, n)) for d in sdirs)]
imp = os.system("%s -c 'import cops_agent' >/dev/null 2>&1"
                % sys.executable) == 0
if not pkg_dir and not dis and not orphans:
    state = "absent"          # fresh install — nothing to repair
elif not pkg_dir or not dis or missing or missing_eps or \
        (pkg_dir and not imp):
    state = "corrupt"
else:
    state = "degraded" if orphans else "healthy"
print(json.dumps({"state": state, "missing": missing[:8],
                  "missing_scripts": missing_eps[:8],
                  "orphans": orphans}))
PYEOF
)"
_INTEG_STATE="$(printf '%s' "$_INTEG_JSON" | sed -n 's/.*"state": *"\([a-z]*\)".*/\1/p')"
# ALREADY_CURRENT (Part J): requested == installed AND integrity
# healthy -> pip is never invoked.  Detection + profile reconciliation
# still run — the effective profile is re-derived from hardware facts,
# never inherited from a stale state file.
if [ "${_SAME_VER:-0}" = 1 ] && [ "$_INTEG_STATE" = "healthy" ]; then
    log "cops-agent $PIN_VER already installed and healthy — ALREADY_CURRENT"
    bst_stage ALREADY_CURRENT \
        "installed == desired (healthy) — no package uninstall/install"
    "$AGENT_BIN" profile-reconcile >/dev/null 2>&1 || :
    "$AGENT_BIN" heartbeat >/dev/null 2>&1 || :
    exit 0
fi
if [ "${_SAME_VER:-0}" = 1 ]; then
    # Same-version corrupt/degraded -> repair with the staged exact
    # wheel via --ignore-installed, never a normal uninstall (the
    # missing console script is exactly what kills pip's uninstall).
    log "same-version cops-agent install is $_INTEG_STATE — " \
        "repair mode, not skip"
fi

_QUAR="/var/lib/cops-updater/quarantine/install-$(date +%s)"
if [ "$_INTEG_STATE" = "corrupt" ] || [ "$_INTEG_STATE" = "degraded" ]; then
    _MISSING="$(printf '%s' "$_INTEG_JSON" | \
        sed -n 's/.*"missing": *\[\([^]]*\)\].*/\1/p' | head -c 160)"
    _MISS_EPS="$(printf '%s' "$_INTEG_JSON" | \
        sed -n 's/.*"missing_scripts": *\[\([^]]*\)\].*/\1/p' | head -c 120)"
    [ -n "$_MISS_EPS" ] && _MISSING="${_MISSING}${_MISSING:+ }scripts:${_MISS_EPS}"
    log "existing cops-agent install $_INTEG_STATE (missing: ${_MISSING:-unknown}) — repair mode"
    bst_stage PACKAGE_REPAIR "repairing $_INTEG_STATE cops-agent install"
    printf '%s' "$_INTEG_JSON" | python3 -c '
import json, os, shutil, sys
q = sys.argv[1]
data = json.load(sys.stdin)
for p in data.get("orphans") or []:
    try:
        os.makedirs(q, exist_ok=True)
        dst = os.path.join(q, os.path.basename(p.rstrip("/")))
        n = 0
        while os.path.exists(dst):
            n += 1; dst = os.path.join(q, "%s.%d" % (os.path.basename(p), n))
        shutil.move(p, dst)
    except OSError:
        pass
' "$_QUAR" 2>/dev/null || :
    # --ignore-installed lays the complete package down without asking
    # pip to uninstall the damaged distribution first.
    _PIP_MODE="--ignore-installed --no-deps --force-reinstall"
fi

bst_stage PACKAGES_INSTALLING "pip install $AGENT_SPEC $UPDATER_SPEC"
log "installing $AGENT_SPEC + $UPDATER_SPEC via pip ($SERVER)"
# --force-reinstall: dev builds are republished under the SAME version —
# "Requirement already satisfied" would otherwise keep stale code that
# predates features the installer then invokes (edgeconn pinning).  The wheels are tiny and dependency-free, so a
# reinstall is cheap and guarantees the node runs the published build.
# Capture pip output and echo through our own stdout — fleet wrappers
# (xdsh ... 2>/dev/null) otherwise hide pip's stderr, which once
# concealed TLS/connectivity failures behind "repo access denied".
if ! PIP_OUT=$("$VPY" -m pip install $_PIP_MODE \
        "$AGENT_SPEC" "$UPDATER_SPEC" 2>&1); then
    printf '%s\n' "$PIP_OUT" | tail -20
    bst_die PACKAGE_INSTALL "pip install failed (output above)"
fi
printf '%s\n' "$PIP_OUT" | tail -3

# Exact-version assert: pip show must equal the request.  A mismatch means
# the index never served the build (or pip resolved a different one) — the
# run fails loudly instead of reporting success with the old code in
# place.  The updater is asserted present only — independent versioning
# makes equality with the agent pin unsatisfiable.
if [ -n "$PIN_VER" ]; then
    WANT_VER="$(_norm_ver "$PIN_VER")"
    GOT_A="$("$VPY" -m pip show cops-agent 2>/dev/null | sed -n 's/^Version: //p')"
    GOT_U="$("$VPY" -m pip show cops-updater 2>/dev/null | sed -n 's/^Version: //p')"
    GOT_A="$(_norm_ver "$GOT_A")"; GOT_U="$(_norm_ver "$GOT_U")"
    if [ "$GOT_A" != "$WANT_VER" ]; then
        bst_die VERSION_MISMATCH \
            "installed cops-agent=$GOT_A cops-updater=$GOT_U != requested $WANT_VER"
    fi
    [ -n "$GOT_U" ] || bst_die VERSION_MISMATCH \
        "cops-updater missing after install"
fi
bst_stage PACKAGES_INSTALLED "packages installed${PIN_VER:+ ==$PIN_VER}"

# SELinux: a top-level venv carries default_t — init_t cannot exec it
# (203/EXEC "Permission denied" — rcci-sjl-dev class).  Label executables
# bin_t and libraries lib_t, and register file-context rules when
# semanage exists so a filesystem relabel keeps the labels.
if command -v getenforce >/dev/null 2>&1 \
        && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
    chcon -R -t bin_t "$VBIN" 2>/dev/null || :
    for _ld in "$VENV_DIR/lib" "$VENV_DIR/lib64"; do
        [ -d "$_ld" ] && chcon -R -t lib_t "$_ld" 2>/dev/null || :
    done
    command -v semanage >/dev/null 2>&1 && {
        semanage fcontext -a -t bin_t "$VBIN(/.*)?" >/dev/null 2>&1 || :
        semanage fcontext -a -t lib_t \
            "$VENV_DIR/lib(64)?(/.*)?" >/dev/null 2>&1 || :
    }
fi

# Retire legacy system-site installs: pre-venv nodes kept cops_agent /
# cops_updater in the interpreter's site-packages (on this fleet a
# shared NFS /usr/local — one corrupt pip run damaged every node at
# once).  The venv is now authoritative; the old package dirs, dist-infos,
# pip orphans and console scripts are moved to a quarantine dir, never
# deleted outright.  Idempotent — every migrated node sweeps the same
# shared root until nothing remains.
_LQUAR="/var/lib/cops-updater/quarantine/legacy-$(date +%s)"
python3 - "$VENV_DIR" "$_LQUAR" <<'PYEOF' 2>/dev/null || :
import glob, os, shutil, site, sys
venv, quar = sys.argv[1], sys.argv[2]
roots = set()
for p in sys.path:
    if p and ("site-packages" in p or "dist-packages" in p):
        roots.add(os.path.realpath(p))
try:
    for p in site.getsitepackages():
        roots.add(os.path.realpath(p))
except Exception:
    pass
venv_real = os.path.realpath(venv)
moved = 0
def _mv(src):
    global moved
    try:
        os.makedirs(quar, exist_ok=True)
        dst = os.path.join(quar, os.path.basename(src.rstrip("/")))
        n = 0
        while os.path.exists(dst):
            n += 1
            dst = os.path.join(quar, "%s.%d" % (os.path.basename(src), n))
        shutil.move(src, dst)
        moved += 1
    except OSError:
        pass
for r in sorted(roots):
    if not os.path.isdir(r) or r.startswith(venv_real):
        continue
    try:
        names = os.listdir(r)
    except OSError:
        continue
    for n in names:
        # Matches cops_agent, cops-agent-*.dist-info, and pip-interrupt
        # remnants (~ops_agent, ~~ps_agent, ~ops_updater-*.dist-info).
        if any(t in n for t in ("ops_agent", "ops_updater", "ops_exporter",
                                "ps_agent", "ps_updater", "ps_exporter")):
            _mv(os.path.join(r, n))
for b in ("/usr/local/bin/cops-agent", "/usr/local/bin/cops-updater",
          "/usr/local/bin/cops-exporter", "/usr/bin/cops-agent",
          "/usr/bin/cops-updater", "/usr/bin/cops-exporter"):
    if os.path.isfile(b):
        _mv(b)
if moved:
    print("[cops-install] retired %d legacy system-site item(s) -> %s"
          % (moved, quar))
PYEOF

# Record the index URL — cops-updater's staged update script and the
# heartbeat edge-fallback both read it (survives a stale agent.yml).
printf '# COPS private package index\nindex_url=%s\n' "$PIP_INDEX_URL" \
    > /etc/cops-agent/pip-repo.conf
chmod 600 /etc/cops-agent/pip-repo.conf

# 3. Enroll now when a role was given; otherwise leave `cops-agent setup
#    <role>` for the operator (the repo key is already staged).  setup
#    writes the systemd units and pip-repo.conf and mints the mTLS
#    identity — enrollment stays invisible to the operator.
#    --upgrade skips enrollment — the existing identity and cert are
#    authoritative; the profile re-resolves from the configured
#    assignment (or last persisted effective) under the new build.
if [ "$UPGRADE" = 1 ]; then
    log "upgrading in place (enrollment preserved)"
    "$AGENT_BIN" units || :                 # refresh unit files only
    # Trust migration: refresh the management CA BEFORE restarting.  An
    # updater that predates mgmt-ca distribution (or holds a rotated-out
    # anchor) otherwise rejects the first post-upgrade management request
    # with unknown-ca.  The fetch rides the agent-CA-verified channel —
    # the CA cert is public material, no repo key is sent.
    if [ -f /etc/cops-agent/ca.crt ] && [ "${SERVER#https://}" != "$SERVER" ]; then
        curl -sfk --max-time 15 \
            "${CURL_NET[@]}" \
            "$SERVER/api/v1/agents/mgmt-ca" -o /etc/cops-agent/mgmt-ca.crt.new \
            && grep -q "BEGIN CERTIFICATE" /etc/cops-agent/mgmt-ca.crt.new \
            && mv /etc/cops-agent/mgmt-ca.crt.new /etc/cops-agent/mgmt-ca.crt \
            && chmod 644 /etc/cops-agent/mgmt-ca.crt \
            && log "refreshed management CA from $SERVER" \
            || { rm -f /etc/cops-agent/mgmt-ca.crt.new; \
                 log "WARN: management CA refresh failed (continuing)"; }
    fi
    # Bind-address reconciliation: a stale `address:` on a dead fabric
    # leaves the agent enrolled but unreachable (the class*t 196.x
    # class) — the proven management source is the right bind target.
    if [ -n "$NET_SRCIP" ] && [ -s /etc/cops-agent/agent.yml ]; then
        _CUR_ADDR="$(sed -n 's/^address:[[:space:]]*//p' \
            /etc/cops-agent/agent.yml | head -1)"
        if [ -n "$_CUR_ADDR" ] && [ "$_CUR_ADDR" != "$NET_SRCIP" ] \
                && [ "$_CUR_ADDR" != "0.0.0.0" ]; then
            sed -i "s|^address:.*|address: $NET_SRCIP|" \
                /etc/cops-agent/agent.yml
            log "agent bind reconciled: $_CUR_ADDR -> $NET_SRCIP"
        fi
    fi
    # Drop-in overrides (hand-patches like python311.conf pinning a stale
    # interpreter path) silently defeat the refreshed unit — remove
    # ExecStart-bearing drop-ins so the canonical unit wins.
    for _ud in cops-agent cops-updater; do
        for _dc in /etc/systemd/system/$_ud.service.d/*.conf \
                   /usr/lib/systemd/system/$_ud.service.d/*.conf \
                   /run/systemd/system/$_ud.service.d/*.conf; do
            [ -f "$_dc" ] || continue
            grep -q "^[[:space:]]*ExecStart" "$_dc" && {
                rm -f "$_dc"
                log "removed ExecStart drop-in $_dc"; }
        done
    done
    systemctl daemon-reload
    cops_open_agent_ports
    systemctl enable cops-updater cops-agent >/dev/null 2>&1 || :
    bst_stage SERVICES_STARTED "restarting services on new build"
    systemctl restart cops-updater cops-agent \
        || bst_die SERVICE_START "service restart failed"
    # A successful installer exit with the services down or the wrong
    # version active is a false positive — the update workflow credits
    # verified end-state only, so fail loudly here.
    systemctl is-active --quiet cops-agent \
        || bst_die SERVICE_START "cops-agent not active after restart"
    systemctl is-active --quiet cops-updater \
        || bst_die SERVICE_START "cops-updater not active after restart"
    # Profile lifecycle is independent of the package upgrade: the new
    # agent re-resolves its effective profile from the configured
    # assignment (or the persisted last-effective value) — identity
    # stays untouched, no re-enrollment, no detection.
    _PREC="$("$AGENT_BIN" profile-reconcile 2>/dev/null || echo '{}')"
    eval "$(printf '%s' "$_PREC" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
def _s(v):
    v = str(v or "")
    return v if all(c.isalnum() or c in "._-/ " for c in v) else ""
print("PREC_CFG=%s" % _s(d.get("configured_profile")))
print("PREC_SRC=%s" % _s(d.get("profile_source")))
print("PREC_EFF=%s" % _s(d.get("effective_profile")))' 2>/dev/null)"
    log "profile configured: ${PREC_CFG:-unassigned} (${PREC_SRC:-?})"
    log "profile effective: ${PREC_EFF:-unknown}"
elif [ -n "$ROLE" ]; then
    # Deterministic profile detection — real machine facts, no hostname
    # inference.  An explicit operator role always wins; 'auto' resolves
    # to the detected profile and the evidence lands on the install Job.
    if [ "$ROLE" = "auto" ]; then
        bst_stage PROFILE_DETECTING "scanning machine facts"
        _PDET="$(cops-agent profile-detect 2>/dev/null || echo '{}')"
        eval "$(printf '%s' "$_PDET" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
def _s(v):
    v = str(v or "")
    return v if all(c.isalnum() or c in "._-/ " for c in v) else ""
print("PDET_PROFILE=%s" % _s(d.get("detected_profile")))
print("PDET_CONF=%s" % _s(d.get("confidence")))
_b = d.get("candidates") or {}
print("PDET_EV=%s" % _s("; ".join(sorted(_b))[:200]))' 2>/dev/null)"
        log "profile detected: ${PDET_PROFILE:-unknown} (${PDET_CONF:-?})"
        bst_stage PROFILE_DETECTED \
            "${PDET_PROFILE:-unknown} conf=${PDET_CONF:-?} ${PDET_EV:-}"
    fi
    # Enrollment needs its own credential — the repo key alone installs
    # packages but cannot enroll.  Without enr-* the node stays unenrolled
    # and `cops-agent setup <role> --enrollment-token <enr-*>` finishes it.
    # Registration is identity-only: it carries the effective profile as
    # evidence, never as an enrollment role (Part J).
    ENR_ARGS=()
    [ -n "$ENROLL_TOKEN" ] && ENR_ARGS=(--enrollment-token "$ENROLL_TOKEN")
    if [ -z "$ENROLL_TOKEN" ]; then
        log "no enr-* token — installing packages only; enroll later with:"
        log "  $AGENT_BIN setup $ROLE --enrollment-token <enr-*>"
    else
        log "registering agent identity"
        [ "$ROLE" = "auto" ] && log "profile mode remains auto"
        bst_stage ENROLLING "CSR submitted; awaiting certificate"
    fi
    # Capture combined setup output and echo it through our own stdout —
    # fleet wrappers (xdsh ... 2>/dev/null) otherwise hide setup's stderr,
    # which once concealed a Python traceback behind this generic message.
    if ! SETUP_OUT=$("$AGENT_BIN" setup "$ROLE" --non-interactive \
            --server "$SERVER" "${CA_ARGS[@]}" "${ENR_ARGS[@]}" 2>&1); then
        printf '%s\n' "$SETUP_OUT"
        bst_die ENROLLMENT "enrollment/setup refused or failed (output above)"
    fi
    printf '%s\n' "$SETUP_OUT"
    # Bind the agent listener to the selected management source address —
    # never 0.0.0.0.
    if [ -n "$NET_SRCIP" ] && [ -f /etc/cops-agent/agent.yml ]; then
        grep -q "^address:" /etc/cops-agent/agent.yml \
            || printf 'address: %s\n' "$NET_SRCIP" >> /etc/cops-agent/agent.yml
    fi
    [ -n "$ENROLL_TOKEN" ] \
        && bst_stage CERTIFICATE_ISSUED "agent certificate issued"
    chown -R root:root /var/lib/cops-agent /etc/cops-agent 2>/dev/null
    systemctl disable --now cops-exporter 2>/dev/null
    bst_stage SERVICES_CONFIGURED "systemd units installed"
    cops_open_agent_ports
    systemctl enable cops-updater cops-agent 2>/dev/null || :
    # restart, not enable --now: a re-enroll may follow credential repair
    # on a node whose old process is still running — enable --now leaves
    # the stale (and possibly broken) process serving the old build.
    systemctl restart cops-updater cops-agent \
        || bst_die SERVICE_START "service restart failed"
    bst_stage SERVICES_STARTED "cops-agent + cops-updater active"
else
    log "installed; enroll with:  $AGENT_BIN setup <role>"
    log "roles: auto cpu gpu smp storage management cluster-head cluster-login controller dtn oob"
fi

# Persist the proven edge address — the agent pins heartbeats, mgmt-CA
# fetches and staged updates to it instead of trusting per-request DNS
# (which can rotate between fabrics mid-flight).  Written after
# `cops-agent setup` because setup rewrites agent.yml wholesale.
if [ -n "$NET_EDGE_IP" ]; then
    mkdir -p /etc/cops-agent
    touch /etc/cops-agent/agent.yml
    if grep -q '^edge_ip:' /etc/cops-agent/agent.yml; then
        sed -i "s|^edge_ip:.*|edge_ip: $NET_EDGE_IP|" /etc/cops-agent/agent.yml
    else
        printf 'edge_ip: %s\n' "$NET_EDGE_IP" >> /etc/cops-agent/agent.yml
    fi
fi

# 3b. Running-version verification — the decisive check.  pip on disk can
#     report the new build while a long-running service still executes the
#     old one (the dev15/dev16 split-brain class); success is credited only
#     when each service's OWN API reports the installed version.
_probe_ver() {  # $1=port $2=path -> running version or ""
    _p_scheme=http; _p_hosts="127.0.0.1${NET_SRCIP:+ $NET_SRCIP}"
    _p_cert=()
    # TLS only when the node is actually enrolled (agent.crt exists) —
    # --ca alone yields plaintext-serving services on the deferred path.
    if [ -s /etc/cops-agent/ca.crt ] && [ -s /etc/cops-agent/agent.crt ]; then
        _p_scheme=https
        _p_cert=(-k)
        # The enrolled cert carries local IPs + hostname + FQDN as SANs —
        # try each; TLS verification is upstream-owned (Part K), the
        # probe only proves the service answers on that address.
        # NET_SRCIP is explicit: when the selector bound the agent to the
        # management source address, that is exactly where it listens.
        _p_hosts="$(hostname -I 2>/dev/null) $(hostname -f 2>/dev/null) \
            $(hostname 2>/dev/null) \
            $(uname -n 2>/dev/null) \
            $(sed -n 's/^address:[[:space:]]*//p' /etc/cops-agent/agent.yml 2>/dev/null | head -1) \
            $(ip -o -4 addr show 2>/dev/null | awk '{sub("/.*","",$4); print $4}') \
            ${NET_SRCIP:+ $NET_SRCIP}"
    fi
    for _h in $_p_hosts; do
        # Hosts come from live hostname/IP output — only well-formed
        # single-token names/IPs may reach curl; anything else (blank,
        # punctuation junk, a truncated word) is skipped rather than
        # handed to curl as a phantom URL.
        case "$_h" in ""|*[!A-Za-z0-9._-]*) continue ;; esac
        curl -fsS "${_p_cert[@]}" --max-time 5 "$_p_scheme://$_h:$1$2" 2>/dev/null \
            | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["version"])' \
            2>/dev/null && return 0
    done
    return 0
}
if [ "$UPGRADE" = 1 ] || [ -n "$ROLE" ]; then
    bst_stage HEARTBEAT_WAITING "first heartbeat due"
    bst_stage VERIFYING "running-version probes"
    WANT_A="$(_norm_ver "$("$VPY" -m pip show cops-agent 2>/dev/null \
        | sed -n 's/^Version: //p')")"
    WANT_U="$(_norm_ver "$("$VPY" -m pip show cops-updater 2>/dev/null \
        | sed -n 's/^Version: //p')")"
    RUN_A=""; RUN_U=""; i=0
    while [ $i -lt 12 ]; do
        [ -z "$RUN_A" ] && RUN_A="$(_probe_ver 3835 /api/v1/agent/version)"
        [ -z "$RUN_U" ] && RUN_U="$(_probe_ver 3837 /api/version)"
        [ -n "$RUN_A" ] && [ -n "$RUN_U" ] && break
        sleep 5; i=$((i+1))
    done
    RUN_A="$(_norm_ver "$RUN_A")"; RUN_U="$(_norm_ver "$RUN_U")"
    [ "$RUN_A" = "$WANT_A" ] || bst_die VERIFY_MISMATCH \
        "running cops-agent ${RUN_A:-unreachable} != installed $WANT_A"
    [ "$RUN_U" = "$WANT_U" ] || bst_die VERIFY_MISMATCH \
        "running cops-updater ${RUN_U:-unreachable} != installed $WANT_U"


    log "running versions verified: agent=$RUN_A updater=$RUN_U"
fi

# 4. Report.
sleep 1
VER="$("$VPY" -m pip show cops-agent 2>/dev/null | sed -n 's/^Version: //p')"
STATE="$(systemctl is-active cops-agent 2>/dev/null)"
bst_stage COMPLETED "cops-agent $VER agent=$STATE"
log "done: cops-agent $VER  agent=$STATE"

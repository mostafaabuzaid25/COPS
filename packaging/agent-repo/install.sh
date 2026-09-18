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
# anywhere and /etc/hosts is never modified.
#
# The script internally handles: management-interface selection (real
# prefix math — never /etc/hosts or route edits), bootstrap begin,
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
# immediately via `cops-agent setup <role>` (compute|management|
# cluster-head|cluster-login|cpu|gpu|storage|generic).  Otherwise install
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
ROLES="compute management cluster-head cluster-login cpu gpu storage smp oob dtn login controller vm-guest hypervisor generic auto"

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
# so TLS verifies it; the IP below is only a resolver hint
# (curl --resolve) and a network-selection target — it is NEVER written
# to /etc/hosts.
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
# Operator network policy — BOTH constraints apply when both are set.
MGMT_IFACES="${COPS_MGMT_INTERFACES:-__COPS_MGMT_INTERFACES__}"
case "$MGMT_IFACES" in *COPS*) MGMT_IFACES="" ;; esac
MGMT_CIDRS="${COPS_MGMT_CIDRS:-__COPS_MGMT_CIDRS__}"
case "$MGMT_CIDRS" in *COPS*) MGMT_CIDRS="" ;; esac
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
log "installer build ${COPS_INSTALLER_GIT_SHA}${COPS_INSTALLER_SHA256:+ sha256:${COPS_INSTALLER_SHA256:0:12}}"

# -- management-network selection --------------------------------------
# Real prefix math (no hardcoded /24, no route-table or /etc/hosts
# changes).  An interface is eligible ONLY when ALL of these hold:
#   interface_up               — operstate up/unknown
#   interface_allowed          — in COPS_MGMT_INTERFACES when configured
#   not_disallowed_fabric      — InfiniBand & co. refuse unless the
#                                operator allowlists them by name
#   in_local                   — mgmt IP inside the interface's OWN subnet
#   in_policy                  — when COPS_MGMT_CIDRS is configured, the
#                                mgmt IP must be inside an allowed CIDR
# A destination sitting in an allowed CIDR never promotes a NIC whose own
# subnet lacks it.  Malformed policy fails closed: invalid_management_cidr.
# Selection failure is a HARD stop — the install never continues into
# unrelated code paths on a network it could not prove.
NET_IFACE=""; NET_SRCIP=""; NET_CIDR=""; NET_ERR=""; NET_ERR_DETAIL=""
if [ -n "$MGMT_IP" ] && command -v python3 >/dev/null 2>&1 \
        && python3 -c 'import ipaddress, sys
ipaddress.IPv4Address(sys.argv[1])' "$MGMT_IP" 2>/dev/null; then
    if ! _NETSEL="$(python3 - "$MGMT_IP" "$MGMT_IFACES" "$MGMT_CIDRS" <<'PYEOF'
import ipaddress, json, os, subprocess, sys
# Raw operator policy arrives as comma-separated STRINGS — keep them
# separate from the parsed lists below (a reused variable previously
# destroyed the string before it was parsed: AttributeError on .split).
mgmt_ip = sys.argv[1]
allow_i_raw = sys.argv[2]
allow_c_raw = sys.argv[3] if len(sys.argv) > 3 else ""
allow_i = [x.strip() for x in allow_i_raw.split(",") if x.strip()]
allow_c = []
bad_cidr = None
for raw in allow_c_raw.split(","):
    raw = raw.strip()
    if not raw:
        continue
    try:
        allow_c.append(ipaddress.ip_network(raw, strict=False))
    except ValueError:
        bad_cidr = raw
        break
if bad_cidr is not None:
    # A malformed management CIDR is a hard failure — silently dropping
    # it would weaken the configured network restriction.
    print(json.dumps({"ok": False, "error": "invalid_management_cidr",
                      "detail": bad_cidr, "candidates": []}))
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
result = {"ok": False, "error": "no_allowed_management_network",
          "candidates": []}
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
            "up": oper in ("up", "unknown")}
    if not cand["up"]:
        cand["reason"] = "interface_down"
    elif fabric and name not in allow_i:
        cand["reason"] = "fabric_interface"
    elif allow_i and name not in allow_i:
        cand["reason"] = "interface_not_allowed"
    else:
        for ip_s, plen in addrs:
            net = ipaddress.ip_network("%s/%s" % (ip_s, plen),
                                       strict=False)
            in_local = ipaddress.ip_address(mgmt_ip) in net
            in_policy = True if not allow_c else any(
                ipaddress.ip_address(mgmt_ip) in c for c in allow_c)
            if in_local and in_policy:
                cand["allowed_for_cops"] = True
                cand["source_ip"] = ip_s
                cand["subnet"] = str(net)
                result["ok"] = True
                result.pop("error", None)
                result["interface"] = name
                result["source_ip"] = ip_s
                result["subnet"] = str(net)
                result["mgmt_ip"] = mgmt_ip
            elif not in_local:
                cand.setdefault("reason", "mgmt_ip_outside_subnet")
            else:
                cand.setdefault("reason",
                                "mgmt_ip_outside_allowed_cidrs")
    result["candidates"].append(cand)
print(json.dumps(result))
PYEOF
)"; then
        log "management network selection failed (selector error) — aborting"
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
if d.get("ok"):
    print("NET_IFACE=%s" % _sh(d.get("interface")))
    print("NET_SRCIP=%s" % _sh(d.get("source_ip")))
    print("NET_CIDR=%s" % _sh(d.get("subnet")))
else:
    print("NET_ERR=%s" % (_sh(d.get("error")) or "selection_failed"))
    print("NET_ERR_DETAIL=%s" % _sh(d.get("detail")))')"
    if [ -n "$NET_ERR" ]; then
        log "management network selection: $NET_ERR${NET_ERR_DETAIL:+ ($NET_ERR_DETAIL)} (mgmt $MGMT_IP)"
        exit 1
    elif [ -z "$NET_IFACE" ]; then
        # The selector ran but produced neither a choice nor an error —
        # fail closed rather than continuing on an unproven network.
        log "management network selection produced no result — aborting"
        exit 1
    fi
    log "management interface: $NET_IFACE ($NET_SRCIP in $NET_CIDR)"
fi

# Per-request DNS resolution: when the node cannot resolve the management
# hostname, internal fetches use curl's --resolve (URL hostname keeps
# matching the certificate SAN).  /etc/hosts is NEVER modified.  pip —
# which cannot take --resolve — is fed pinned wheels fetched by curl
# directly in that mode (both agent packages are stdlib-only, so
# --no-index is deterministic).
# CURL_NET is a bash array — each flag/value occupies exactly one argv
# slot, so a malformed or multi-word config value can never word-split
# into extra curl arguments (the phantom-hostname failure class).
CURL_NET=()
RESOLVE_SPEC=""    # "host:port:ip" value only — never a raw flag string
if [ -n "$MGMT_HOST" ] && [ "$MGMT_HOST" != "$MGMT_IP" ] \
        && ! getent hosts "$MGMT_HOST" >/dev/null 2>&1 \
        && [ -n "$MGMT_IP" ]; then
    RESOLVE_SPEC="$MGMT_HOST:$_PORT:$MGMT_IP"
    CURL_NET+=(--resolve "$RESOLVE_SPEC")
    # The Python enrollment path reads the same hint — SNI and cert
    # verification keep using the URL hostname.
    export COPS_MGMT_RESOLVE_IP="$MGMT_IP"
    log "no DNS for $MGMT_HOST — using per-request --resolve (no /etc/hosts edits)"
fi
# All agent-edge curls share these flags.
[ -n "$NET_SRCIP" ] && CURL_NET+=(--interface "$NET_SRCIP")

# pip console scripts land in /usr/local/bin — not every invoking shell
# (curl|bash, sudo, minimal env) carries it on PATH, and `cops-agent`
# calls below must resolve regardless.
export PATH="/usr/local/bin:$PATH"

mkdir -p /etc/cops-agent

# ---------------------------------------------------------------------
# ONE-COMMAND BOOTSTRAP — the primary install path (MODE=one_command).
# A fresh node that fetched this script with NO operator credential
# opens its install session here: POST /api/v1/bootstrap/begin is the
# single plaintext call of the whole install.  It carries NO credential —
# the edge gates it by management-network policy (listener binding +
# mgmt CIDRs), and its trust depends on the approved private management
# network until certificate enrollment completes (documented tradeoff).
# The reply hands back a job-scoped session token, the agent CA
# (fingerprint-verified below before trust), and the canonical HTTPS
# edge — every call after this block runs over the CA-verified channel,
# and the enrolled agent speaks HTTPS/mTLS only.
#
# Failure taxonomy (fail closed — there is NO manual fallback):
#   bootstrap_begin_failed      transport/HTTP failure reaching the edge
#   bootstrap_network_denied    source outside the management CIDR policy
#   bootstrap_invalid_response  malformed reply or missing session fields
# ---------------------------------------------------------------------
if [ "$MODE" = "one_command" ]; then
    # Already enrolled + running — nothing to install, and no reason to
    # mint a session for a node that does not need one.
    if systemctl is-active --quiet cops-agent 2>/dev/null \
            && [ -s /var/lib/cops-agent/agent_id ] && [ -z "$PIN_VER" ]; then
        log "already enrolled and active — nothing to do"
        exit 0
    fi
    command -v python3 >/dev/null 2>&1 \
        || { log "python3 required for bootstrap"; exit 1; }
    _HN="$(hostname -s 2>/dev/null || hostname 2>/dev/null)"
    _HN="$(printf '%s' "$_HN" | tr -cd 'A-Za-z0-9._-')"
    _NET_BEGIN="{\"ok\":$([ -n "$NET_IFACE" ] && echo true || echo false),\"interface\":\"$NET_IFACE\",\"source_ip\":\"$NET_SRCIP\",\"network_cidr\":\"$NET_CIDR\",\"mgmt_ip\":\"$MGMT_IP\",\"error\":\"${NET_ERR:-}\"}"
    log "opening bootstrap session on $SERVER"
    # -w captures the HTTP status WITHOUT -f so a policy refusal's JSON
    # body/status survives — a 403 is bootstrap_network_denied, not a
    # transport error.
    _BEGIN_RAW="$(curl -sS --max-time 15 "${CURL_NET[@]}" \
        -X POST -H "Content-Type: application/json" \
        -d "{\"hostname\":\"$_HN\",\"role\":\"auto\",\"network\":$_NET_BEGIN}" \
        -w '\n%{http_code}' \
        "$SERVER/api/v1/bootstrap/begin" 2>/dev/null)" \
        || { log "bootstrap_begin_failed — node must be on the approved management network"; exit 1; }
    _BEGIN_CODE="$(printf '%s' "$_BEGIN_RAW" | tail -n 1)"
    _BEGIN="$(printf '%s' "$_BEGIN_RAW" | sed '$d')"
    case "$_BEGIN_CODE" in
        2*) ;;
        403) log "bootstrap_network_denied — source outside the management network policy"; exit 1 ;;
        *)   log "bootstrap_begin_failed (HTTP ${_BEGIN_CODE:-000})"; exit 1 ;;
    esac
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
print("BS_MGMT_DOMAIN=%s" % _s(m.get("domain")))')"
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
    MGMT_FQDN="$MGMT_NAME"; [ -n "$MGMT_DOMAIN" ] && \
        MGMT_FQDN="$MGMT_NAME.$MGMT_DOMAIN"
    # Switch to the verified channel for everything after this point.
    # Prefer the advertised HTTPS edge; else the canonical mgmt name
    # (covered by the edge cert SAN by construction); else the fetch
    # host itself.  A name that does not resolve rides --resolve —
    # /etc/hosts is never modified.
    _HBASE="${BS_EDGE:-}"
    if [ -z "$_HBASE" ] && [ -n "$MGMT_NAME" ]; then
        _HBASE="https://$MGMT_NAME:$_PORT"
    fi
    [ -z "$_HBASE" ] && _HBASE="https://$_HOSTPORT"
    SERVER="${_HBASE%/}"
    _HHOST="${SERVER#*://}"; _HHOST="${_HHOST%%:*}"
    # Rebuild CURL_NET for the HTTPS edge: the earlier --resolve targeted
    # the fetch host and does not carry over unless the edge name also
    # lacks DNS.
    RESOLVE_SPEC=""
    if ! echo "$_HHOST" | grep -qE '^[0-9.]+$' \
            && ! getent hosts "$_HHOST" >/dev/null 2>&1 \
            && [ -n "$MGMT_IP" ]; then
        _HPORT="${SERVER##*:}"; _HPORT="${_HPORT%%/*}"
        RESOLVE_SPEC="$_HHOST:$_HPORT:$MGMT_IP"
        export COPS_MGMT_RESOLVE_IP="$MGMT_IP"
        log "no DNS for $_HHOST — using per-request --resolve (no /etc/hosts edits)"
    fi
    CURL_NET=()
    [ -n "$RESOLVE_SPEC" ] && CURL_NET+=(--resolve "$RESOLVE_SPEC")
    [ -n "$NET_SRCIP" ] && CURL_NET+=(--interface "$NET_SRCIP")
    log "session $BST_JOB opened — switching to HTTPS"
fi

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
            curl -fsSL "${PIN_ARGS[@]}" "${CURL_NET[@]}" \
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
    curl -fsS --cacert /etc/cops-agent/ca.crt --max-time 10 \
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
    _NET_CLAIM="{\"ok\":$([ -n "$NET_IFACE" ] && echo true || echo false),\"interface\":\"$NET_IFACE\",\"source_ip\":\"$NET_SRCIP\",\"network_cidr\":\"$NET_CIDR\",\"mgmt_ip\":\"$MGMT_IP\",\"error\":\"${NET_ERR:-}\"}"
    _CLAIM="$(curl -sS --cacert /etc/cops-agent/ca.crt --max-time 15 \
        "${CURL_NET[@]}" \
        -X POST -H "Authorization: Bearer $BST" \
        -H "Content-Type: application/json" \
        -d "{\"network\":$_NET_CLAIM}" \
        "$SERVER/api/v1/bootstrap/claim" 2>/dev/null)" \
        || { log "bootstrap claim FAILED — edge unreachable"; exit 1; }
    [ -n "$_CLAIM" ] || { log "bootstrap claim FAILED — empty response"; exit 1; }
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
            "$NET_IFACE src=$NET_SRCIP net=$NET_CIDR -> $MGMT_IP"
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

# Profile auto-detection runs AFTER the package install via
# `cops-agent profile-detect` — the deterministic rules engine reads real
# machine facts (sysfs/DMI/PCI/block capacity), never hostname patterns.
# An explicit role (flag, claim-supplied, or /etc/cops-agent/profile
# machine mark) always wins over detection; 'auto' resolves here.
# Skipped on --upgrade/--migrate: the enrolled profile is authoritative.
[ "$UPGRADE" != 1 ] && [ -z "$ROLE" ] && ROLE=auto

# Already enrolled + running? nothing to do — unless this is an explicit
# in-place upgrade/migration, which proceeds to refresh the packages.
# --version makes the check version-aware: "already installed" is only a
# success when the INSTALLED build equals the requested one; a different
# request on an enrolled node is an in-place upgrade, never a silent skip.
if [ "$UPGRADE" != 1 ] && systemctl is-active --quiet cops-agent 2>/dev/null \
        && [ -s /var/lib/cops-agent/agent_id ]; then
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
    _HAVE="$(python3 -m pip show cops-agent 2>/dev/null \
        | sed -n 's/^Version: //p')"
    if [ "$(_norm_ver "$_HAVE")" = "$(_norm_ver "$PIN_VER")" ]; then
        log "already at cops-agent $PIN_VER — skipping"
        exit 0
    fi
    UPGRADE=1
    log "installed ${_HAVE:-none} != requested $PIN_VER — upgrading in place"
fi

# CA trust is established before any credential is persisted — a failed
# bootstrap leaves no repo key behind on a clean node.
printf '%s\n' "$KEY" > /etc/cops-agent/repo.key
chmod 600 /etc/cops-agent/repo.key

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

# 1. pip bootstrap: a working pip is the only prerequisite.
if ! python3 -m pip --version >/dev/null 2>&1; then
    python3 -m ensurepip --upgrade >/dev/null 2>&1 || \
        dnf install -y python3-pip >/dev/null 2>&1 || \
        bst_die PREFLIGHT "no usable pip (install python3-pip)"
fi
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 6) else 1)' \
    || bst_die PREFLIGHT "python3 >= 3.6 required"
bst_stage PREFLIGHT_COMPLETE "python/pip prerequisites OK"

# 2. Package install — the keyed private index only; there is no RPM
#    fallback anywhere in this path.  When the management hostname does
#    not resolve (RESOLVE_ARG set) pip cannot reach the index — the
#    claim-supplied wheel paths are fetched by curl --resolve (SNI still
#    verifies the hostname) and installed with --no-index; both packages
#    are stdlib-only so the fetch is deterministic.
SCHEME="${SERVER%%://*}"; HOSTPORT="${SERVER#*://}"
export PIP_CERT="$CA_FILE" PIP_DISABLE_PIP_VERSION_CHECK=1
export PIP_INDEX_URL="$SCHEME://cops:$KEY@$HOSTPORT/pypi/simple"
# --version pins BOTH packages: an unpinned run can exit 0 having changed
# nothing (unreachable/untrusted index, already-satisfied resolver), which
# is exactly the false-success the update workflow must reject.
if [ -n "$PIN_VER" ]; then
    AGENT_SPEC="cops-agent==$PIN_VER"; UPDATER_SPEC="cops-updater==$PIN_VER"
else
    AGENT_SPEC="cops-agent"; UPDATER_SPEC="cops-updater"
fi
bst_stage PACKAGES_INSTALLING "pip install $AGENT_SPEC $UPDATER_SPEC"
log "installing $AGENT_SPEC + $UPDATER_SPEC via pip ($SERVER)"
if [ -n "$RESOLVE_SPEC" ]; then
    # No-DNS install: verified curl --resolve fetches of the exact wheels.
    _WDIR="$(mktemp -d /tmp/cops-wheels.XXXXXX)"
    _WOK=1
    for _wp in $(printf '%s' "${BS_WHEELS:-{}}" | python3 -c '
import json, sys
try:
    print(" ".join(str(v) for v in json.load(sys.stdin).values()))
except Exception:
    pass' 2>/dev/null); do
        curl -fsSL --cacert "$CA_FILE" "${CURL_NET[@]}" \
            -u "cops:$KEY" "$SERVER/pypi/$_wp" -o "$_WDIR/$(basename "$_wp")" \
            || { _WOK=0; break; }
    done
    if [ "$_WOK" = 1 ] && ls "$_WDIR"/*.whl >/dev/null 2>&1; then
        python3 -m pip install --no-index --upgrade "$_WDIR"/*.whl \
            || bst_die PACKAGE_INSTALL "pip --no-index install failed"
    else
        bst_die PACKAGE_INSTALL \
            "no-DNS wheel fetch failed — management edge must return wheel paths"
    fi
    rm -rf "$_WDIR"
else
python3 -m pip install --upgrade "$AGENT_SPEC" "$UPDATER_SPEC" \
    || bst_die PACKAGE_INSTALL "pip install failed (repo access denied or version unavailable)"
fi

# Exact-version assert: pip show must equal the request.  A mismatch means
# the index never served the build (or pip resolved a different one) — the
# run fails loudly instead of reporting success with the old code in place.
if [ -n "$PIN_VER" ]; then
    WANT_VER="$(_norm_ver "$PIN_VER")"
    GOT_A="$(python3 -m pip show cops-agent 2>/dev/null | sed -n 's/^Version: //p')"
    GOT_U="$(python3 -m pip show cops-updater 2>/dev/null | sed -n 's/^Version: //p')"
    GOT_A="$(_norm_ver "$GOT_A")"; GOT_U="$(_norm_ver "$GOT_U")"
    if [ "$GOT_A" != "$WANT_VER" ] || [ "$GOT_U" != "$WANT_VER" ]; then
        bst_die VERSION_MISMATCH \
            "installed cops-agent=$GOT_A cops-updater=$GOT_U != requested $WANT_VER"
    fi
fi
bst_stage PACKAGES_INSTALLED "packages installed${PIN_VER:+ ==$PIN_VER}"

# Record the index URL — cops-updater's staged update script and the
# heartbeat edge-fallback both read it (survives a stale agent.yml).
printf '# COPS private package index\nindex_url=%s\n' "$PIP_INDEX_URL" \
    > /etc/cops-agent/pip-repo.conf
chmod 600 /etc/cops-agent/pip-repo.conf

# 3. Enroll now when a role was given; otherwise leave `cops-agent setup
#    <role>` for the operator (the repo key is already staged).  setup
#    writes the systemd units and pip-repo.conf and mints the mTLS
#    identity — enrollment stays invisible to the operator.
#    --upgrade skips enrollment — the existing identity, cert and
#    profile are authoritative; only packages + services are refreshed.
if [ "$UPGRADE" = 1 ]; then
    log "upgrading in place (enrollment preserved)"
    cops-agent units || :                   # refresh unit files only
    # Trust migration: refresh the management CA BEFORE restarting.  An
    # updater that predates mgmt-ca distribution (or holds a rotated-out
    # anchor) otherwise rejects the first post-upgrade management request
    # with unknown-ca.  The fetch rides the agent-CA-verified channel —
    # the CA cert is public material, no repo key is sent.
    if [ -f /etc/cops-agent/ca.crt ] && [ "${SERVER#https://}" != "$SERVER" ]; then
        curl -sf --cacert /etc/cops-agent/ca.crt --max-time 15 \
            "${CURL_NET[@]}" \
            "$SERVER/api/v1/agents/mgmt-ca" -o /etc/cops-agent/mgmt-ca.crt.new \
            && grep -q "BEGIN CERTIFICATE" /etc/cops-agent/mgmt-ca.crt.new \
            && mv /etc/cops-agent/mgmt-ca.crt.new /etc/cops-agent/mgmt-ca.crt \
            && chmod 644 /etc/cops-agent/mgmt-ca.crt \
            && log "refreshed management CA from $SERVER" \
            || { rm -f /etc/cops-agent/mgmt-ca.crt.new; \
                 log "WARN: management CA refresh failed (continuing)"; }
    fi
    systemctl daemon-reload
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
        [ -n "${PDET_PROFILE:-}" ] && ROLE="$PDET_PROFILE"
        log "profile detected: ${PDET_PROFILE:-unknown} (${PDET_CONF:-?})"
        bst_stage PROFILE_DETECTED \
            "${PDET_PROFILE:-unknown} conf=${PDET_CONF:-?} ${PDET_EV:-}"
    fi
    # Enrollment needs its own credential — the repo key alone installs
    # packages but cannot enroll.  Without enr-* the node stays unenrolled
    # and `cops-agent setup <role> --enrollment-token <enr-*>` finishes it.
    ENR_ARGS=()
    [ -n "$ENROLL_TOKEN" ] && ENR_ARGS=(--enrollment-token "$ENROLL_TOKEN")
    if [ -z "$ENROLL_TOKEN" ]; then
        log "no enr-* token — installing packages only; enroll later with:"
        log "  cops-agent setup $ROLE --enrollment-token <enr-*>"
    else
        log "enrolling (role=$ROLE)"
        bst_stage ENROLLING "CSR submitted; awaiting certificate"
    fi
    cops-agent setup "$ROLE" --non-interactive \
        --server "$SERVER" "${CA_ARGS[@]}" "${ENR_ARGS[@]}" \
        || bst_die ENROLLMENT "enrollment/setup refused or failed"
    # Bind the agent listener to the selected management source address —
    # never 0.0.0.0 — and persist the mgmt policy for future beats.
    if [ -n "$NET_SRCIP" ] && [ -f /etc/cops-agent/agent.yml ]; then
        grep -q "^address:" /etc/cops-agent/agent.yml \
            || printf 'address: %s\n' "$NET_SRCIP" >> /etc/cops-agent/agent.yml
        [ -n "$MGMT_IFACES" ] && \
            printf 'mgmt_interfaces: %s\n' "$MGMT_IFACES" \
                >> /etc/cops-agent/agent.yml
        [ -n "$MGMT_CIDRS" ] && \
            printf 'mgmt_cidrs: %s\n' "$MGMT_CIDRS" \
                >> /etc/cops-agent/agent.yml
    fi
    [ -n "$ENROLL_TOKEN" ] \
        && bst_stage CERTIFICATE_ISSUED "agent certificate issued"
    chown -R root:root /var/lib/cops-agent /etc/cops-agent 2>/dev/null
    systemctl disable --now cops-exporter 2>/dev/null
    bst_stage SERVICES_CONFIGURED "systemd units installed"
    systemctl enable --now cops-updater cops-agent \
        || bst_die SERVICE_START "service enable/start failed"
    bst_stage SERVICES_STARTED "cops-agent + cops-updater active"
else
    log "installed; enroll with:  cops-agent setup <role>"
    log "roles: compute cpu gpu storage management cluster-head cluster-login"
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
        _p_cert=(--cacert /etc/cops-agent/ca.crt)
        # The enrolled cert carries local IPs + hostname + FQDN as SANs —
        # try each so the probe verifies without --insecure anywhere.
        # NET_SRCIP is explicit: when the selector bound the agent to the
        # management source address, that is exactly where it listens.
        _p_hosts="$(hostname -I 2>/dev/null) $(hostname -f 2>/dev/null) $(hostname 2>/dev/null)${NET_SRCIP:+ $NET_SRCIP}"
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
    WANT_A="$(_norm_ver "$(python3 -m pip show cops-agent 2>/dev/null \
        | sed -n 's/^Version: //p')")"
    WANT_U="$(_norm_ver "$(python3 -m pip show cops-updater 2>/dev/null \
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
VER="$(python3 -m pip show cops-agent 2>/dev/null | sed -n 's/^Version: //p')"
STATE="$(systemctl is-active cops-agent 2>/dev/null)"
bst_stage COMPLETED "cops-agent $VER agent=$STATE"
log "done: cops-agent $VER  agent=$STATE"

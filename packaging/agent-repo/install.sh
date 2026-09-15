#!/bin/sh
# cops-agent-install — canonical COPS Target Agent bootstrap (pip).
#
# FRESH NODE is the primary path — a node with zero prior COPS state
# needs a trusted agent CA first (out-of-band copy, or --ca-fp when the
# edge permits public bootstrap):
#   curl --cacert /tmp/cops-agent-ca.crt -fsSL \
#       https://<mgmt>:3836/install.sh |
#       bash -s -- --ca /tmp/cops-agent-ca.crt \
#                  [--version X.Y.Z] <REPO-KEY> <ENR-TOKEN> [ROLE]
# or:
#   bash install.sh --key <REPO-KEY> --enroll-token <ENR-TOKEN> [ROLE]
#
# ONE-COMMAND mode (what Agent Management generates):
#   bash install.sh --ca <file> --bootstrap <bst-*>
# The bst-* token is redeemed over the CA-verified channel for short-
# lived, job-scoped install credentials — the operator never handles a
# repo-* or enr-*.  install.sh then reports each stage back to its Jobs
# journal entry via POST /api/v1/bootstrap/<job>/progress.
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

# Canonical fabric name: when the server URL is a raw IP, pin the
# management name (COPS_MGMT on the server; rewritten by the edge when
# served) to it in /etc/hosts and switch SERVER to that name.  Nodes
# then enroll/heartbeat against a stable SAN'd name no matter which
# fabric address they fetched through.
MGMT_NAME=__COPS_MGMT__
case "$MGMT_NAME" in *COPS*MGMT*) MGMT_NAME=copsmgmt ;; esac
MGMT_IP=__COPS_MGMT_IP__
case "$MGMT_IP" in *COPS*) MGMT_IP="" ;; esac
# Private cluster domain for the management FQDN — substituted by the
# edge from site.yml mgmt_priv_domain; empty in a static repo copy.
MGMT_DOMAIN=__COPS_MGMT_DOMAIN__
case "$MGMT_DOMAIN" in *COPS*) MGMT_DOMAIN="" ;; esac
MGMT_FQDN="$MGMT_NAME"; [ -n "$MGMT_DOMAIN" ] && MGMT_FQDN="$MGMT_NAME.$MGMT_DOMAIN"
_HOSTPORT="${SERVER#*://}"; _HOSTPORT="${_HOSTPORT%%/*}"
_IP="${_HOSTPORT%%:*}"; _PORT="${_HOSTPORT##*:}"; [ "$_PORT" = "$_HOSTPORT" ] && _PORT=443
# Prefer the interface address the edge actually received us on; fall
# back to a raw-IP fetch host.
case "$MGMT_IP" in *.*.*.*) ;; *) MGMT_IP="$_IP" ;; esac
case "$MGMT_IP" in
    *.*.*.*)
        sed -i "/[[:space:]]$MGMT_NAME\([[:space:]]\|$\)/d" /etc/hosts 2>/dev/null
        printf '%s\t%s %s\n' "$MGMT_IP" "$MGMT_NAME" "$MGMT_FQDN" >> /etc/hosts
        SERVER="${SERVER%%://*}://$MGMT_NAME:$_PORT"
        ;;
esac

log() { echo "[cops-install] $*"; }

# pip console scripts land in /usr/local/bin — not every invoking shell
# (curl|bash, sudo, minimal env) carries it on PATH, and `cops-agent`
# calls below must resolve regardless.
export PATH="/usr/local/bin:$PATH"

mkdir -p /etc/cops-agent

# 0. TLS trust when the server is https (self-signed COPS CA).  Explicit
#    trust only — there is NO trust-on-first-use / --insecure path:
#      1. operator-pinned PEM (COPS_CA_PEM / --ca <file>) wins
#      2. an already-installed /etc/cops-agent/ca.crt is reused
#         (upgrade/migrate nodes keep their verified anchor)
#      3. --ca-fp <sha256>: fetch the CA over the bootstrap channel,
#         verify its fingerprint against Agent Management's published
#         value, and only then trust it
#    Failing all three, stop with instructions — never verify loosely.
CA_ARG=""
if [ "${SERVER#https://}" != "$SERVER" ]; then
    if [ -n "$CA_PEM" ]; then
        printf '%s\n' "$CA_PEM" > "$CA_FILE"
    elif [ ! -s "$CA_FILE" ]; then
        if [ -n "$CA_FP" ]; then
            _CA_DL="$CA_FILE.dl"
            # Fingerprint-pinned bootstrap (not TOFU): the CA bytes are
            # retrieved over an unauthenticated channel — no trust anchor
            # exists yet — and trusted ONLY after the sha256 below matches
            # the independently supplied fingerprint.  This fetch carries
            # no credentials; the repo key/enrollment token are never sent
            # before the fingerprint succeeds.
            curl -fsSL --insecure "$SERVER/api/v1/agents/ca" -o "$_CA_DL" \
                || { log "CA fetch FAILED"; exit 1; }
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
    CA_ARG="--ca-cert /etc/cops-agent/ca.crt"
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
    # No -f: a refused claim still returns a JSON body carrying the real
    # reason (bootstrap_expired / invalid_bootstrap_token / already_completed).
    _CLAIM="$(curl -sS --cacert /etc/cops-agent/ca.crt --max-time 15 \
        -X POST -H "Authorization: Bearer $BST" \
        -H "Content-Type: application/json" -d '{}' \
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
    bst_stage TRUST_VERIFIED "agent CA verified; bootstrap claimed"
fi

# Upgrade/migrate reuse the staged repo key when none was passed — the
# node is already enrolled, the key only unlocks the package index.
if [ -z "$KEY" ] && [ "$UPGRADE" = 1 ] && [ -s /etc/cops-agent/repo.key ]; then
    KEY="$(tr -d '[:space:]' < /etc/cops-agent/repo.key)"
fi

if [ -z "$KEY" ]; then
    log "no repo key — mint one in Agent Management, then:"
    log "  bash install.sh <repo-key> <enr-token> [role]   (two separate credentials)"
    exit 2
fi
ENROLL_TOKEN="$(printf '%s' "$ENROLL_TOKEN" | tr -d '[:space:]')"

# Auto-detect platform before installing: a VM guest never wants the
# bare-metal collector surface.  Explicit role always wins; 'auto' lets
# the management server resolve the profile from inventory.  Skipped on
# --upgrade/--migrate: the enrolled profile is authoritative and must
# not change.
if [ -z "$ROLE" ] && [ "$UPGRADE" != 1 ]; then
    VIRT="$(systemd-detect-virt 2>/dev/null || true)"
    if [ -z "$VIRT" ] || [ "$VIRT" = "none" ]; then
        VIRT="$(dmidecode -s system-product-name 2>/dev/null | head -1)"
        case "$VIRT" in
            *VMware*|*Virtual*|*KVM*|*QEMU*|*Hyper-V*|*Xen*) VIRT=vm ;;
            *) VIRT=none ;;
        esac
    fi
    if [ "$VIRT" != "none" ]; then
        ROLE=vm-guest
        log "virtual machine detected ($VIRT) — role=vm-guest"
    elif command -v nvidia-smi >/dev/null 2>&1 \
            || ls /dev/nvidia* >/dev/null 2>&1 \
            || lspci 2>/dev/null | grep -qi 'nvidia\|3d controller'; then
        ROLE=gpu
        log "NVIDIA hardware detected — role=gpu"
    else
        ROLE=auto
        log "bare-metal detected — role=auto (server resolves from inventory)"
    fi
fi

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
#    fallback anywhere in this path.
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
python3 -m pip install --upgrade "$AGENT_SPEC" "$UPDATER_SPEC" \
    || bst_die PACKAGE_INSTALL "pip install failed (repo access denied or version unavailable)"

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
    # Enrollment needs its own credential — the repo key alone installs
    # packages but cannot enroll.  Without enr-* the node stays unenrolled
    # and `cops-agent setup <role> --enrollment-token <enr-*>` finishes it.
    ENR_ARG=""
    [ -n "$ENROLL_TOKEN" ] && ENR_ARG="--enrollment-token $ENROLL_TOKEN"
    if [ -z "$ENROLL_TOKEN" ]; then
        log "no enr-* token — installing packages only; enroll later with:"
        log "  cops-agent setup $ROLE --enrollment-token <enr-*>"
    else
        log "enrolling (role=$ROLE)"
        bst_stage ENROLLING "CSR submitted; awaiting certificate"
    fi
    cops-agent setup "$ROLE" --non-interactive \
        --server "$SERVER" $CA_ARG $ENR_ARG \
        || bst_die ENROLLMENT "enrollment/setup refused or failed"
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
    _p_scheme=http; _p_hosts="127.0.0.1"
    _p_cert=""
    # TLS only when the node is actually enrolled (agent.crt exists) —
    # --ca alone yields plaintext-serving services on the deferred path.
    if [ -s /etc/cops-agent/ca.crt ] && [ -s /etc/cops-agent/agent.crt ]; then
        _p_scheme=https
        _p_cert="--cacert /etc/cops-agent/ca.crt"
        # The enrolled cert carries local IPs + hostname + FQDN as SANs —
        # try each so the probe verifies without --insecure anywhere.
        _p_hosts="$(hostname -I 2>/dev/null) $(hostname -f 2>/dev/null) $(hostname 2>/dev/null)"
    fi
    for _h in $_p_hosts; do
        [ -z "$_h" ] && continue
        curl -fsS $_p_cert --max-time 5 "$_p_scheme://$_h:$1$2" 2>/dev/null \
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

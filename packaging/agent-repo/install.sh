#!/bin/sh
# cops-agent-install — canonical COPS Target Agent bootstrap.
#
# Served unauthenticated from the agent edge:
#   curl -fsSLk https://<mgmt>:3836/install.sh | bash -s -- <REPO-KEY> [ROLE]
# or:
#   bash install.sh <REPO-KEY> [ROLE]
#
# The repo key (minted in Agent Management) unlocks the RPM repo AND
# enrolls the node — without it dnf cannot even see the package.
# ROLE is optional; when given the node enrolls immediately via
# `cops-agent setup <role>` (compute|management|cluster-head|
# cluster-login|cpu|gpu|storage|generic).  Otherwise install the repo +
# package now and run `cops-agent setup <role>` yourself later.
#
# Env overrides: COPS_SERVER (default = fetch host), COPS_REPO_KEY,
# COPS_AGENT_PROFILE, COPS_CA_PEM / --ca <file> for CA pinning.
#
# On nodes whose image purges local accounts the agent simply runs as
# root (unit default); no cops-agent account is required.

set -u
# __DEFAULT_SERVER__ is rewritten to the fetching host when served as
# /install.sh or /cops-agent.sh; the static repo copy falls back here.
# NB: the fallback pattern must NOT contain the literal placeholder —
# the edge rewrites every occurrence, including inside this case guard.
SERVER="${COPS_SERVER:-__DEFAULT_SERVER__}"
case "$SERVER" in *DEFAULT*SERVER*) SERVER="https://copsmgmt:3836" ;; esac
ROLE="${COPS_AGENT_PROFILE:-}"
KEY="${COPS_REPO_KEY:-}"
CA_PEM="${COPS_CA_PEM:-}"
CA_FILE=/etc/cops-agent/ca.crt
UPGRADE=0
ROLES="compute management cluster-head cluster-login cpu gpu storage smp oob dtn login controller vm-guest hypervisor generic auto"

is_role() { case " $ROLES " in *" $1 "*) return 0 ;; esac; return 1; }

for a in "$@"; do
    case "$a" in
        repo-*|enr-*) KEY="$a" ;;
    esac
    is_role "$a" && ROLE="$a"
done
while [ $# -gt 0 ]; do
    case "$1" in
        --server)  SERVER="$2"; shift 2 ;;
        --key)     KEY="$2"; shift 2 ;;
        --ca)      CA_FILE="$2"; shift 2 ;;
        --upgrade) UPGRADE=1; shift ;;      # in-place update, keep enrollment
        repo-*|enr-*) shift ;;              # already captured
        *) is_role "$1" && shift || { echo "unknown arg: $1" >&2; exit 2; } ;;
    esac
done
# tolerate line-wrapped pastes — keys are single-line but may arrive
# with embedded whitespace from terminal wraps
KEY="$(printf '%s' "$KEY" | tr -d '[:space:]')"
SERVER="${SERVER%/}"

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

# Upgrade mode reuses the staged repo key when none was passed — the node
# is already enrolled, the key only unlocks the package repo.
if [ -z "$KEY" ] && [ "$UPGRADE" = 1 ] && [ -s /etc/cops-agent/repo.key ]; then
    KEY="$(tr -d '[:space:]' < /etc/cops-agent/repo.key)"
fi

if [ -z "$KEY" ]; then
    log "no repo key — mint one in Agent Management, then:"
    log "  curl -fsSLk $SERVER/install.sh | bash -s -- <repo-key> [role]"
    exit 2
fi

# Auto-detect platform before installing: a VM guest never wants the
# bare-metal collector surface.  Explicit role always wins; 'auto' lets
# the management server resolve the profile from inventory.  Skipped on
# --upgrade: the enrolled profile is authoritative and must not change.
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
# in-place upgrade, which proceeds to refresh the package and restart.
if [ "$UPGRADE" != 1 ] && systemctl is-active --quiet cops-agent 2>/dev/null \
        && [ -s /var/lib/cops-agent/agent_id ]; then
    log "already installed and active — skipping"
    exit 0
fi

mkdir -p /etc/cops-agent
printf '%s\n' "$KEY" > /etc/cops-agent/repo.key
chmod 600 /etc/cops-agent/repo.key

# 0. TLS trust when the server is https (self-signed COPS CA): pinned CA
#    wins; else trust-on-first-use fetch once, then verify everything.
CA_ARG=""
if [ "${SERVER#https://}" != "$SERVER" ]; then
    if [ -n "$CA_PEM" ]; then
        printf '%s\n' "$CA_PEM" > "$CA_FILE"
    elif [ ! -s "$CA_FILE" ]; then
        curl -fsSL --insecure "$SERVER/api/v1/agents/ca" -o "$CA_FILE" \
            || { log "CA fetch FAILED"; exit 1; }
    fi
    CA_ARG="--ca-cert $CA_FILE"
fi

# 1. Package install.  RPM systems use the keyed dnf repo; anything else
#    (Debian/Ubuntu/etc.) takes the generic payload tarball — same key
#    gate, same enrollment flow.
SCHEME="${SERVER%%://*}"
HOSTPORT="${SERVER#*://}"
CURL_KEY="--user cops:$KEY"
[ -n "$CA_ARG" ] && CURL_KEY="--cacert $CA_FILE $CURL_KEY"

if command -v dnf >/dev/null 2>&1; then
    cat > /etc/yum.repos.d/cops-agent.repo <<EOF
[cops-agent]
name=COPS Target Agent repository
baseurl=$SCHEME://cops:$KEY@$HOSTPORT/repo
enabled=1
gpgcheck=0
$( [ -n "$CA_ARG" ] && printf 'sslverify=1\nsslcacert=%s\n' "$CA_FILE" )
EOF
    log "installing cops-target-agent from $SERVER (rpm)"
    dnf --disablerepo='*' --enablerepo=cops-agent --refresh install -y \
        cops-target-agent || { log "dnf install FAILED (bad repo key?)"; exit 1; }
else
    log "no dnf — installing cops-agent from generic payload ($SERVER)"
    command -v python3 >/dev/null 2>&1 || { log "python3 required"; exit 1; }
    command -v openssl >/dev/null 2>&1 || { log "openssl required"; exit 1; }
    PAYLOAD="$(mktemp -d)"
    curl -fsSL $CURL_KEY "$SERVER/repo/files/cops-agent-payload.tar.gz" \
        -o "$PAYLOAD/payload.tar.gz" \
        || { log "payload fetch FAILED (bad repo key?)"; exit 1; }
    tar xzf "$PAYLOAD/payload.tar.gz" -C "$PAYLOAD" \
        || { log "payload extract FAILED"; exit 1; }
    SRC="$(find "$PAYLOAD" -maxdepth 1 -type d -name 'cops-agent-*' | head -1)"
    [ -n "$SRC" ] || { log "payload layout unexpected"; exit 1; }
    mkdir -p /usr/lib/cops-agent /usr/share/cops-agent \
             /var/lib/cops-agent /run/cops
    cp -a "$SRC/agent/cops_agent" /usr/lib/cops-agent/
    install -m 0755 "$SRC/bin/cops-agent" "$SRC/bin/cops-privd" /usr/bin/
    sed '/^Group=/d' "$SRC/packaging/rpm/systemd/cops-privd.service" \
        > /etc/systemd/system/cops-privd.service
    install -m 0644 "$SRC/packaging/rpm/systemd/cops-agent.service" \
        /etc/systemd/system/
    PVER="${SRC##*cops-agent-}"
    printf '%s\n' "$PVER" > /usr/share/cops-agent/VERSION
    rm -rf "$PAYLOAD"
    systemctl daemon-reload
    log "installed cops-agent $PVER (generic payload)"
fi

# 2. Enroll now when a role was given; otherwise leave `cops-agent setup
#    <role>` for the operator (the repo key is already staged).
#    --upgrade skips enrollment entirely — the existing identity, cert and
#    profile are authoritative; only the package + services are refreshed.
if [ "$UPGRADE" = 1 ]; then
    log "upgrading in place (enrollment preserved)"
    systemctl daemon-reload
    systemctl enable cops-privd cops-agent >/dev/null 2>&1 || :
    # restart (not --now): tarball installs overwrite files under a running
    # agent, and dnf %postun only try-restarts active units.
    systemctl restart cops-privd cops-agent \
        || { log "restart FAILED"; exit 1; }
elif [ -n "$ROLE" ]; then
    log "enrolling (role=$ROLE)"
    cops-agent setup "$ROLE" --non-interactive \
        --server "$SERVER" $CA_ARG || { log "setup FAILED"; exit 1; }
    # The agent runs as root with an empty CapabilityBoundingSet — the
    # state dir must be root-owned or the agent cannot read its enrolled
    # agent_id (silent fallback to a machine-hash identity = dup assets).
    chown -R root:root /var/lib/cops-agent /etc/cops-agent 2>/dev/null
    systemctl disable --now cops-exporter 2>/dev/null
    systemctl enable --now cops-privd cops-agent \
        || { log "start FAILED"; exit 1; }
else
    log "installed; enroll with:  cops-agent setup <role>"
    log "roles: compute cpu gpu storage management cluster-head cluster-login"
fi

# 3. Report.
sleep 1
VER="$(rpm -q cops-target-agent --qf '%{VERSION}-%{RELEASE}' 2>/dev/null)"
[ -n "$VER" ] || VER="$(cat /usr/share/cops-agent/VERSION 2>/dev/null)"
STATE="$(systemctl is-active cops-agent 2>/dev/null)"
log "done: cops-target-agent $VER  agent=$STATE"

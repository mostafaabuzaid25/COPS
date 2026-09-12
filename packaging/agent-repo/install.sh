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
SERVER="${COPS_SERVER:-__DEFAULT_SERVER__}"
case "$SERVER" in *__DEFAULT_SERVER__*) SERVER="https://hpcmgmt1:3836" ;; esac
ROLE="${COPS_AGENT_PROFILE:-}"
KEY="${COPS_REPO_KEY:-}"
CA_PEM="${COPS_CA_PEM:-}"
CA_FILE=/etc/cops-agent/ca.crt
ROLES="compute management cluster-head cluster-login cpu gpu storage login controller vm-guest hypervisor generic"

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
        repo-*|enr-*) shift ;;              # already captured
        *) is_role "$1" && shift || { echo "unknown arg: $1" >&2; exit 2; } ;;
    esac
done
# tolerate line-wrapped pastes — keys are single-line but may arrive
# with embedded whitespace from terminal wraps
KEY="$(printf '%s' "$KEY" | tr -d '[:space:]')"
SERVER="${SERVER%/}"

log() { echo "[cops-install] $*"; }

if [ -z "$KEY" ]; then
    log "no repo key — mint one in Agent Management, then:"
    log "  curl -fsSLk $SERVER/install.sh | bash -s -- <repo-key> [role]"
    exit 2
fi

# Already enrolled + running? nothing to do.
if systemctl is-active --quiet cops-agent 2>/dev/null \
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

# 1. Keyed repo: the key rides in the baseurl userinfo so dnf/curl
#    authenticate transparently.
SCHEME="${SERVER%%://*}"
HOSTPORT="${SERVER#*://}"
cat > /etc/yum.repos.d/cops-agent.repo <<EOF
[cops-agent]
name=COPS Target Agent repository
baseurl=$SCHEME://cops:$KEY@$HOSTPORT/repo
enabled=1
gpgcheck=0
$( [ -n "$CA_ARG" ] && printf 'sslverify=1\nsslcacert=%s\n' "$CA_FILE" )
EOF
log "installing cops-target-agent from $SERVER"
dnf --disablerepo='*' --enablerepo=cops-agent --refresh install -y \
    cops-target-agent || { log "dnf install FAILED (bad repo key?)"; exit 1; }

# 2. Enroll now when a role was given; otherwise leave `cops-agent setup
#    <role>` for the operator (the repo key is already staged).
if [ -n "$ROLE" ]; then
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
STATE="$(systemctl is-active cops-agent 2>/dev/null)"
log "done: cops-target-agent $VER  agent=$STATE"

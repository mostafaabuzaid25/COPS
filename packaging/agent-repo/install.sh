#!/bin/sh
# cops-agent-install — canonical COPS Target Agent bootstrap.
#
# Served from the agent repo:
#   curl -fsSL http://<mgmt>:8001/api/v1/repo/files/install.sh | bash
#
# Idempotent: re-running on an enrolled, active node is a no-op.
#
# Configuration (env or flags):
#   COPS_SERVER   management URL      (default = host the script was fetched from)
#   COPS_PROFILE  agent profile       (default compute)
#   COPS_TOKEN    enrollment token    — or staged at
#                 /etc/cops-agent/enroll.token before running
#   COPS_CA_PEM   CA cert PEM string  (pins TLS; else fetched once insecurely)
#   --ca <file>   existing CA file    (skips the TOFU fetch)
#
# On nodes whose image purges local accounts the agent simply runs as
# root (unit default); no cops-agent account is required.

set -u
# Simplest usage:
#   curl http://<cops-host>/cops-agent.sh -o cops-agent.sh
#   bash cops-agent.sh <TOKEN>
# __DEFAULT_SERVER__ is rewritten to the fetching host when served as
# /cops-agent.sh; the static repo copy falls back to the site default.
SERVER="${COPS_SERVER:-__DEFAULT_SERVER__}"
case "$SERVER" in *__DEFAULT_SERVER__*) SERVER="http://hpcmgmt1:8001" ;; esac
PROFILE="${COPS_PROFILE:-compute}"
TOKEN="${COPS_TOKEN:-}"
CA_PEM="${COPS_CA_PEM:-}"
CA_FILE=/etc/cops-agent/ca.crt
TOKEN_FILE=/etc/cops-agent/enroll.token

for a in "$@"; do
    case "$a" in
        enr-*) TOKEN="$a" ;;
    esac
done
while [ $# -gt 0 ]; do
    case "$1" in
        --server)  SERVER="$2"; shift 2 ;;
        --profile) PROFILE="$2"; shift 2 ;;
        --token)   TOKEN="$2"; shift 2 ;;
        --ca)      CA_FILE="$2"; shift 2 ;;
        enr-*)     shift ;;   # already captured
        [0-9a-f-]*) [ -n "$TOKEN" ] && TOKEN="$TOKEN$1"; shift ;;  # wrapped-paste fragment
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done
# tolerate line-wrapped pastes — tokens are single-line but may arrive
# with embedded whitespace from terminal wraps
TOKEN="$(printf '%s' "$TOKEN" | tr -d '[:space:]')"
SERVER="${SERVER%/}"

log() { echo "[cops-install] $*"; }

# Already enrolled + running? nothing to do.
if systemctl is-active --quiet cops-agent 2>/dev/null \
        && [ -s /var/lib/cops-agent/agent_id ]; then
    log "already installed and active — skipping"
    exit 0
fi

mkdir -p /etc/cops-agent

# 0. TLS trust first when the server is https (self-signed COPS CA):
#    pinned CA from --ca/COPS_CA_PEM wins; else trust-on-first-use fetch.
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

# 1. Package from the hosted repo (this also leaves the repo configured
#    so `agent.update` can dnf-upgrade later).
if [ -n "$CA_ARG" ]; then
    cat > /etc/yum.repos.d/cops-agent.repo <<EOF
[cops-agent]
name=COPS Target Agent repository
baseurl=$SERVER/api/v1/repo
enabled=1
gpgcheck=0
sslverify=1
sslcacert=$CA_FILE
EOF
else
    cat > /etc/yum.repos.d/cops-agent.repo <<EOF
[cops-agent]
name=COPS Target Agent repository
baseurl=$SERVER/api/v1/repo
enabled=1
gpgcheck=0
EOF
fi
log "installing cops-target-agent from $SERVER"
dnf --disablerepo='*' --enablerepo=cops-agent --refresh install -y \
    cops-target-agent || { log "dnf install FAILED"; exit 1; }

# 2. Enrollment token: env/flag, else staged file.
if [ -z "$TOKEN" ] && [ -s "$TOKEN_FILE" ]; then
    TOKEN="$(cat "$TOKEN_FILE")"
fi

if [ -n "$TOKEN" ]; then
    log "enrolling (profile=$PROFILE)"
    cops-agent setup --non-interactive \
        --server "$SERVER" --profile "$PROFILE" \
        --enrollment-token "$TOKEN" $CA_ARG || { log "setup FAILED"; exit 1; }
    rm -f "$TOKEN_FILE"
else
    log "no token — local profile only (enroll later with cops-agent setup)"
    cops-agent setup --non-interactive \
        --server "$SERVER" --profile "$PROFILE" $CA_ARG || exit 1
fi

# 4. Services; retire the legacy exporter if present.
#    The agent runs as root with an empty CapabilityBoundingSet — the state
#    dir must be root-owned or the agent cannot read its enrolled agent_id
#    (silent fallback to a machine-hash identity = duplicate assets).
chown -R root:root /var/lib/cops-agent /etc/cops-agent 2>/dev/null
systemctl disable --now cops-exporter 2>/dev/null
systemctl enable --now cops-privd cops-agent || { log "start FAILED"; exit 1; }

# 5. Report.
sleep 2
VER="$(rpm -q cops-target-agent --qf '%{VERSION}' 2>/dev/null)"
STATE="$(systemctl is-active cops-agent)"
log "done: cops-target-agent $VER  agent=$STATE"

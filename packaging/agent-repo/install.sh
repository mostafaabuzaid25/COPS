#!/bin/sh
# cops-agent-install — canonical COPS Target Agent bootstrap.
#
# Served from the agent repo:
#   curl -fsSL http://<mgmt>:8001/api/v1/repo/files/install.sh | bash
#
# Idempotent: re-running on an enrolled, active node is a no-op.
#
# Configuration (env or flags):
#   COPS_SERVER   management URL      (default http://hpcmgmt1:8001)
#   COPS_PROFILE  agent profile       (default compute)
#   COPS_TOKEN    one-time enrollment token — or staged at
#                 /etc/cops-agent/enroll.token before running
#
# On nodes whose image purges local accounts the agent simply runs as
# root (unit default); no cops-agent account is required.

set -u
SERVER="${COPS_SERVER:-http://hpcmgmt1:8001}"
PROFILE="${COPS_PROFILE:-compute}"
TOKEN="${COPS_TOKEN:-}"
TOKEN_FILE=/etc/cops-agent/enroll.token

while [ $# -gt 0 ]; do
    case "$1" in
        --server)  SERVER="$2"; shift 2 ;;
        --profile) PROFILE="$2"; shift 2 ;;
        --token)   TOKEN="$2"; shift 2 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done
SERVER="${SERVER%/}"

log() { echo "[cops-install] $*"; }

# Already enrolled + running? nothing to do.
if systemctl is-active --quiet cops-agent 2>/dev/null \
        && [ -s /var/lib/cops-agent/agent_id ]; then
    log "already installed and active — skipping"
    exit 0
fi

# 1. Package from the hosted repo (this also leaves the repo configured
#    so `agent.update` can dnf-upgrade later).
cat > /etc/yum.repos.d/cops-agent.repo <<EOF
[cops-agent]
name=COPS Target Agent repository
baseurl=$SERVER/api/v1/repo
enabled=1
gpgcheck=0
EOF
log "installing cops-target-agent from $SERVER"
dnf --disablerepo='*' --enablerepo=cops-agent --refresh install -y \
    cops-target-agent || { log "dnf install FAILED"; exit 1; }

# 2. Enrollment token: env/flag, else staged file.
if [ -z "$TOKEN" ] && [ -s "$TOKEN_FILE" ]; then
    TOKEN="$(cat "$TOKEN_FILE")"
fi
mkdir -p /etc/cops-agent

# 3. Bootstrap.  Plain-http management needs no TLS flags; for https with
#    the private COPS CA pin it explicitly (fetch CA first if missing).
CA_ARG=""
if [ "${SERVER#https://}" != "$SERVER" ]; then
    if [ ! -s /etc/cops-agent/ca.crt ]; then
        curl -fsSL "$SERVER/api/v1/agents/ca" -o /etc/cops-agent/ca.crt \
            || { log "CA fetch FAILED"; exit 1; }
    fi
    CA_ARG="--ca-cert /etc/cops-agent/ca.crt"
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
systemctl disable --now cops-exporter 2>/dev/null
systemctl enable --now cops-privd cops-agent || { log "start FAILED"; exit 1; }

# 5. Report.
sleep 2
VER="$(rpm -q cops-target-agent --qf '%{VERSION}' 2>/dev/null)"
STATE="$(systemctl is-active cops-agent)"
log "done: cops-target-agent $VER  agent=$STATE"

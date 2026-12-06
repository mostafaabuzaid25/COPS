#!/usr/bin/env bash
# Fixture-only regression for the installer's active-node enrollment probe.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL="$REPO/packaging/agent-repo/install.sh"
TMP="$(mktemp -d /tmp/cops-installer-probe.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/etc-cops-agent" "$TMP/var-cops-agent"

SNIPPET="$TMP/probe.sh"
python3 - "$INSTALL" "$TMP" "$SNIPPET" <<'PY'
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text()
root = sys.argv[2]
probe_start = source.index("# Stale-enrollment reset")
probe_end = source.index('\nif [ "$MODE" = "one_command" ]; then', probe_start)
noop_start = source.index(
    "    if systemctl is-active --quiet cops-agent", probe_end)
noop_end = source.index("\n    command -v python3", noop_start)

def fixture_paths(block):
    return (block
            .replace("/etc/cops-agent", root + "/etc-cops-agent")
            .replace("/var/lib/cops-agent", root + "/var-cops-agent"))

header = """#!/usr/bin/env bash
set -u
log() { printf '[cops-install] %s\\n' "$*"; }
systemctl() { return 0; }
curl() {
    case "$*" in
        *api/v1/agents/ca*)
            printf '%s\\n' "${PROBE_CA_PEM:-}"
            return "${PROBE_CA_RC:-0}" ;;
        *)
            printf '%s\\n%s' "${PROBE_BODY:-}" "${PROBE_STATUS:-000}"
            return "${PROBE_CURL_RC:-0}" ;;
    esac
}
UPGRADE=0
_creds_ok=1
CURL_NET=()
SERVER=https://edge.test:3836
MODE=one_command
PIN_VER=
"""
Path(sys.argv[3]).write_text(
    header
    + fixture_paths(source[probe_start:probe_end])
    + "\n"
    + fixture_paths(source[noop_start:noop_end])
    + "\n")
PY

pass=0
fail=0
reset_node_state() {
    rm -f "$TMP/etc-cops-agent/"* "$TMP/var-cops-agent/"*
    printf 'agent-123\n' > "$TMP/var-cops-agent/agent_id"
    printf 'fixture cert\n' > "$TMP/etc-cops-agent/agent.crt"
    printf 'fixture key\n' > "$TMP/etc-cops-agent/agent.key"
    printf 'fixture CA\n' > "$TMP/etc-cops-agent/ca.crt"
    printf 'fixture repo key\n' > "$TMP/etc-cops-agent/repo.key"
}
run_case() {
    local name="$1" body="$2" status="$3" curl_rc="${4:-0}" rc
    if PROBE_BODY="$body" PROBE_STATUS="$status" PROBE_CURL_RC="$curl_rc" \
        PROBE_CA_PEM="${PROBE_CA_PEM:-}" PROBE_CA_RC="${PROBE_CA_RC:-0}" \
        bash "$SNIPPET" > "$TMP/$name.log" 2>&1; then
        rc=0
    else
        rc=$?
    fi
    printf '%s\n' "$rc" > "$TMP/$name.rc"
}
check() {
    local description="$1"
    shift
    if "$@"; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL: %s\n' "$description" >&2
    fi
}

reset_node_state
run_case verified \
    '{"message":"reported certificate_fingerprint does not match the TLS peer"}' \
    403
check "verified binding is a successful no-op" \
    test "$(cat "$TMP/verified.rc")" = 0
check "verified binding is reported explicitly" \
    grep -q "management confirms this agent ID" "$TMP/verified.log"
check "verified binding preserves local identity" \
    test -s "$TMP/var-cops-agent/agent_id"

reset_node_state
run_case inconclusive '{"message":"temporary edge failure"}' 503
check "inconclusive probe does not report success" \
    test "$(cat "$TMP/inconclusive.rc")" = 2
check "inconclusive probe is visible" \
    grep -q "management enrollment could not be confirmed" "$TMP/inconclusive.log"
check "inconclusive probe preserves local credentials" \
    test -s "$TMP/etc-cops-agent/agent.crt"

reset_node_state
run_case generic_ok '{"ok":true}' 200
check "generic HTTP success cannot confirm the probe" \
    test "$(cat "$TMP/generic_ok.rc")" = 2
check "generic HTTP success remains visibly unconfirmed" \
    grep -q "management enrollment could not be confirmed" "$TMP/generic_ok.log"

reset_node_state
run_case partial \
    '{"message":"reported certificate_fingerprint does not match the TLS peer"}' \
    403 18
check "partial curl response cannot confirm enrollment" \
    test "$(cat "$TMP/partial.rc")" = 2
check "partial response preserves identity and reports uncertainty" \
    grep -q "management enrollment could not be confirmed" "$TMP/partial.log"

reset_node_state
run_case transport \
    '{"message":"reported certificate_fingerprint does not match the TLS peer"}' \
    403 7
check "curl transport failure cannot confirm enrollment" \
    test "$(cat "$TMP/transport.rc")" = 2
check "curl transport failure preserves local identity" \
    test -s "$TMP/var-cops-agent/agent_id"

reset_node_state
rm -f "$TMP/etc-cops-agent/ca.crt"
run_case no_ca '' 000
check "missing CA does not report successful enrollment" \
    test "$(cat "$TMP/no_ca.rc")" = 2
check "missing CA preserves the existing identity" \
    test -s "$TMP/var-cops-agent/agent_id"

reset_node_state
run_case stale '{"message":"peer certificate is not enrolled"}' 403
check "stale identity is cleared for bootstrap repair" \
    test ! -e "$TMP/var-cops-agent/agent_id"
check "stale certificate and key are removed together" \
    test ! -e "$TMP/etc-cops-agent/agent.crt"
check "stale identity is identified in the log" \
    grep -q "enrollment stale" "$TMP/stale.log"

# Real CA material for the trust-anchor precheck — fingerprints differ
# only when the certs do.
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP/edge-ca.key" -out "$TMP/edge-ca.crt" \
    -days 1 -subj "/CN=edge-ca" 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP/local-ca.key" -out "$TMP/local-ca.crt" \
    -days 1 -subj "/CN=local-ca" 2>/dev/null

reset_node_state
cp "$TMP/local-ca.crt" "$TMP/etc-cops-agent/ca.crt"
PROBE_CA_PEM="$(cat "$TMP/edge-ca.crt")" run_case stale_ca '' 000
check "stale CA resets the enrolled identity" \
    test ! -e "$TMP/var-cops-agent/agent_id"
check "stale CA removes the dead trust anchor" \
    test ! -e "$TMP/etc-cops-agent/ca.crt"
check "stale CA reset is identified in the log" \
    grep -q "does not match the edge" "$TMP/stale_ca.log"

reset_node_state
cp "$TMP/edge-ca.crt" "$TMP/etc-cops-agent/ca.crt"
PROBE_CA_PEM="$(cat "$TMP/edge-ca.crt")" run_case ca_match \
    '{"message":"reported certificate_fingerprint does not match the TLS peer"}' 403
check "matching CA defers to the mTLS probe verdict" \
    test "$(cat "$TMP/ca_match.rc")" = 0
check "matching CA preserves the enrolled identity" \
    test -s "$TMP/var-cops-agent/agent_id"

reset_node_state
cp "$TMP/local-ca.crt" "$TMP/etc-cops-agent/ca.crt"
PROBE_CA_RC=7 run_case ca_fetch_fail \
    '{"message":"peer certificate is not enrolled"}' 403
check "unreachable CA endpoint falls back to the probe verdict" \
    test ! -e "$TMP/var-cops-agent/agent_id"

printf 'installer enrollment probe tests: %s passed, %s failed\n' "$pass" "$fail"
test "$fail" -eq 0
echo "installer enrollment probe tests: OK"

#!/usr/bin/env bash
# bootstrap.sh — validate a step-ca install before first service start.
# Runs ON the CA node (ca01/ca02) as root during pki-ca deployment.
# Fails closed: any missing/invalid input aborts before systemd start.
set -euo pipefail

STEPCA_ETC="${STEPCA_ETC:-/etc/step-ca}"
STEPCA_LIB="${STEPCA_LIB:-/var/lib/step-ca}"
CA_JSON="${STEPCA_ETC}/config/ca.json"
ROOT_CRT="${STEPCA_ETC}/certs/root_ca.crt"
INT_CRT="${STEPCA_ETC}/certs/intermediate_ca.crt"
INT_KEY="${STEPCA_ETC}/secrets/intermediate_ca.key"

fail() { echo "bootstrap: FAIL — $*" >&2; exit 1; }
note() { echo "bootstrap: $*"; }

# --- toolchain + version gate -----------------------------------------
command -v step-ca >/dev/null || fail "step-ca binary not installed"
command -v step    >/dev/null || fail "step CLI not installed"
command -v openssl >/dev/null || fail "openssl not installed"
STEP_VER="$(step-ca --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
note "step-ca version: ${STEP_VER:-unknown}"
case "${STEP_VER:-}" in
  0.27.*|0.28.*|0.29.*) : ;;   # tested config-schema range — extend after lab validation
  *) fail "step-ca ${STEP_VER} outside tested range 0.27–0.29 — verify ca.json schema keys before proceeding" ;;
esac

# --- identity files ----------------------------------------------------
for f in "$CA_JSON" "$ROOT_CRT" "$INT_CRT" "$INT_KEY"; do
  [ -f "$f" ] || fail "missing $f"
done
[ "$(stat -c '%a' "$INT_KEY")" = "600" ] || fail "$INT_KEY must be 0600"
[ "$(stat -c '%U:%G' "$INT_KEY")" = "step:step" ] || fail "$INT_KEY must be step:step"

# --- config parses -----------------------------------------------------
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$CA_JSON" \
  || fail "ca.json is not valid JSON"

# --- cert chain + identity ---------------------------------------------
ROOT_FP="$(openssl x509 -in "$ROOT_CRT" -noout -fingerprint -sha256)"
note "root CA SHA-256: $ROOT_FP"
[ -n "${EXPECTED_ROOT_FP:-}" ] && {
  [ "$ROOT_FP" = "$EXPECTED_ROOT_FP" ] || \
    fail "root fingerprint mismatch — expected $EXPECTED_ROOT_FP"
}
openssl verify -CAfile "$ROOT_CRT" "$INT_CRT" >/dev/null \
  || fail "intermediate does not chain to root"
openssl x509 -in "$INT_CRT" -noout -checkend 86400 >/dev/null \
  || fail "intermediate expired or <24h remaining"
INT_CN="$(openssl x509 -in "$INT_CRT" -noout -subject -nameopt RFC2253 | sed -n 's/.*CN=//p')"
note "intermediate subject: $INT_CN"
case "$INT_CN" in
  *"COPS Infrastructure Issuing CA"*) : ;;
  *) fail "unexpected intermediate CN — refusing to run a foreign CA" ;;
esac

# key matches cert
CRT_PUB="$(openssl x509 -in "$INT_CRT" -pubkey -noout | openssl sha256 | awk '{print $2}')"
KEY_PUB="$(openssl pkey -in "$INT_KEY" -pubout 2>/dev/null | openssl sha256 | awk '{print $2}')"
[ "$CRT_PUB" = "$KEY_PUB" ] || fail "intermediate key does not match certificate"

# --- DB reachability (via loopback sidecar → Patroni leader) ------------
DS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["db"]["dataSource"])' "$CA_JSON")"
case "$DS" in
  *sslmode=verify-full*|*sslmode=verify-ca*) : ;;
  *) fail "step-ca dataSource must use sslmode=verify-full or verify-ca" ;;
esac

# --- health probe (post-start smoke; run by ansible after service start) -
note "bootstrap validation complete — safe to start step-ca"

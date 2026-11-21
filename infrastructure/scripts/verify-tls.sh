#!/usr/bin/env bash
# verify-tls.sh — verified TLS endpoint check (chain + hostname + expiry).
#
#   verify-tls.sh <host[:port]> [expected-sni]
#   verify-tls.sh --file <cert.pem>     # local file check only
#
# Fails (exit 1) on: untrusted chain, hostname mismatch, <72h remaining.
# Read-only.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$HERE/lib/common.sh"
need openssl

MIN_SECONDS="${MIN_SECONDS:-259200}"   # 72h warning floor

if [ "${1:-}" = "--file" ]; then
  f="${2:?--file needs a path}"
  openssl x509 -in "$f" -noout -checkend "$MIN_SECONDS" >/dev/null \
    && green "PASS  $f valid >${MIN_SECONDS}s" \
    || die "FAIL  $f expired or <${MIN_SECONDS}s"
  exit 0
fi

TARGET="${1:?usage: verify-tls.sh <host[:port]> [sni] | --file pem}"
HOST="${TARGET%%:*}"; PORT="${TARGET##*:}"; [ "$PORT" = "$HOST" ] && PORT=443
SNI="${2:-$HOST}"
[ -f "$ROOT_PEM" ] || die "root PEM missing: $ROOT_PEM (set ROOT_PEM)"

out="$(echo | timeout 15 openssl s_client -connect "$HOST:$PORT" \
      -servername "$SNI" -CAfile "$ROOT_PEM" -verify_return_error 2>/dev/null)"
echo "$out" | grep -q 'Verify return code: 0' \
  && green "PASS  $HOST:$PORT chain verifies to COPS Root CA" \
  || die "FAIL  $HOST:$PORT chain/verify — $(echo "$out" | grep 'Verify return code' | head -1)"

cert="$(echo | timeout 15 openssl s_client -connect "$HOST:$PORT" \
       -servername "$SNI" 2>/dev/null | openssl x509 2>/dev/null)"
[ -n "$cert" ] || die "FAIL  $HOST:$PORT no certificate presented"

echo "$cert" | openssl x509 -noout -checkend "$MIN_SECONDS" >/dev/null \
  && green "PASS  $HOST:$PORT leaf has >${MIN_SECONDS}s remaining" \
  || die "FAIL  $HOST:$PORT leaf <${MIN_SECONDS}s remaining"

issuer="$(echo "$cert" | openssl x509 -noout -issuer -nameopt RFC2253)"
echo "      issuer: $issuer"
subj="$(echo "$cert" | openssl x509 -noout -subject -nameopt RFC2253)"
echo "      subject: $subj"
sans="$(echo "$cert" | openssl x509 -noout -ext subjectAltName 2>/dev/null | tr '\n' ' ')"
echo "      SAN: $sans"
echo "$cert" | openssl x509 -noout -checkhost "$SNI" >/dev/null 2>&1 \
  && green "PASS  hostname $SNI covered by SAN/CN" \
  || die "FAIL  hostname $SNI not covered"

echo "verify-tls: OK"

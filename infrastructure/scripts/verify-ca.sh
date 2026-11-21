#!/usr/bin/env bash
# verify-ca.sh — end-to-end CA health: endpoint TLS + ACME directory +
# per-node health + (with --issue) an authorized test issuance.
#
#   verify-ca.sh                # health only (read-only)
#   verify-ca.sh --issue <cn>   # mint a test cert via step CLI (PKI admin)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$HERE/lib/common.sh"
need curl; need openssl

ISSUE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --issue) ISSUE="$2"; shift 2 ;;
    *) die "usage: verify-ca.sh [--issue <test-cn>]" ;;
  esac
done
FAILS=0
chk() { if "$@" >/dev/null 2>&1; then green "  PASS  $2"; else red "  FAIL  $2"; FAILS=$((FAILS+1)); fi; }

echo "CA endpoint: https://$CA_ENDPOINT:$CA_PORT"

# 1. Verified TLS on the VIP.
"$HERE/verify-tls.sh" "$CA_ENDPOINT:$CA_PORT" >/dev/null \
  && green "  PASS  VIP TLS verifies" || { red "  FAIL  VIP TLS"; FAILS=$((FAILS+1)); }

# 2. ACME directory reachable + sane.
dir="$(curl -fsS --cacert "$ROOT_PEM" --max-time 10 \
      "https://$CA_ENDPOINT:$CA_PORT/acme/internal-acme/directory" 2>/dev/null)"
echo "$dir" | grep -q 'newOrder' \
  && green "  PASS  ACME directory serves newOrder" \
  || { red "  FAIL  ACME directory unusable"; FAILS=$((FAILS+1)); }

# 3. Per-node health through the VIP AND directly (catches a node the LB
#    is masking).
for node in ca01.cops.case.edu ca02.cops.case.edu; do
  code="$(curl -fsS --cacert "$ROOT_PEM" --max-time 8 -o /dev/null \
          -w '%{http_code}' "https://$node:$CA_PORT/health" 2>/dev/null || true)"
  [ "$code" = "200" ] && green "  PASS  $node /health 200" \
    || { red "  FAIL  $node /health ($code)"; FAILS=$((FAILS+1)); }
done

# 4. Issuer identity on the served chain.
issuer="$(echo | timeout 10 openssl s_client -connect "$CA_ENDPOINT:$CA_PORT" \
         -servername "$CA_ENDPOINT" 2>/dev/null \
         | openssl x509 -noout -issuer -nameopt RFC2253 2>/dev/null)"
echo "$issuer" | grep -q 'COPS Infrastructure Issuing CA' \
  && green "  PASS  served leaf issued by COPS Infrastructure Issuing CA" \
  || { red "  FAIL  unexpected issuer: $issuer"; FAILS=$((FAILS+1)); }

# 5. Optional authorized test issuance.
if [ -n "$ISSUE" ]; then
  need step
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  if step ca certificate "$ISSUE" "$tmp/leaf.crt" "$tmp/leaf.key" \
      --ca-url "https://$CA_ENDPOINT:$CA_PORT" --root "$ROOT_PEM" \
      --provisioner internal-acme >/dev/null 2>&1; then
    green "  PASS  test issuance for $ISSUE"
    openssl verify -CAfile "$ROOT_PEM" -untrusted <(openssl x509 -in "$tmp/leaf.crt" 2>/dev/null) \
      "$tmp/leaf.crt" >/dev/null 2>&1 \
      && green "  PASS  issued leaf verifies" \
      || warn "  WARN  issued leaf did not independently verify"
  else
    red "  FAIL  test issuance for $ISSUE"; FAILS=$((FAILS+1))
  fi
fi

echo "verify-ca: $([ "$FAILS" -eq 0 ] && echo OK || echo "$FAILS failure(s)")"
[ "$FAILS" -eq 0 ]

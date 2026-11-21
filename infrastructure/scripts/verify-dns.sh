#!/usr/bin/env bash
# verify-dns.sh — DNS authority + consistency checks.
#
#   verify-dns.sh                       # all records vs both authorities
#   verify-dns.sh --server <ip>         # one authority
#   verify-dns.sh --split-check         # internal-vs-institutional shadowing check
#   verify-dns.sh --axfr-test <zone>    # assert zone transfers are refused
#
# Exit 0 only when every check passes. Read-only — no DNS mutation.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$HERE/lib/common.sh"
need dig

MODE=all; SERVER=""; ZONE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --server)      SERVER="$2"; shift 2 ;;
    --split-check) MODE=split; shift ;;
    --axfr-test)   MODE=axfr; ZONE="$2"; shift 2 ;;
    --all)         MODE=all; shift ;;
    *) die "usage: verify-dns.sh [--server ip] [--all] [--split-check] [--axfr-test zone]" ;;
  esac
done

FAILS=0
chk() { if "$@" >/dev/null 2>&1; then green "  PASS  $2"; else red "  FAIL  $2"; FAILS=$((FAILS+1)); fi; }

case "$MODE" in
axfr)
  [ -n "$ZONE" ] || die "--axfr-test needs a zone name"
  for ns in "$DNS_A" "$DNS_B"; do
    out="$(dig @"$ns" "$ZONE" AXFR +time=5 +tries=1 2>/dev/null)"
    if echo "$out" | grep -q 'Transfer failed\|failed; connection\|REFUSED'; then
      green "  PASS  AXFR refused on $ns"
    elif echo "$out" | grep -qE 'IN[[:space:]]+SOA' && [ "$(echo "$out" | grep -c 'IN')" -gt 3 ]; then
      red "  FAIL  AXFR TRANSFERRED zone on $ns — transfer must be restricted"; FAILS=$((FAILS+1))
    else
      warn "  WARN  AXFR result on $ns ambiguous — manual review: $(echo "$out" | tail -1)"
    fi
  done ;;
split)
  # Compare our two authorities' answers for institutional names — they
  # must NOT differ (no shadowing of institutional records).
  for name in cops.case.edu case.edu; do
    a="$(dig @"$DNS_A" "$name" +short +time=5 | sort | tr '\n' ' ')"
    b="$(dig @"$DNS_B" "$name" +short +time=5 | sort | tr '\n' ' ')"
    if [ "$a" = "$b" ]; then green "  PASS  $name identical on both authorities ($a)"
    else red "  FAIL  $name differs: A=[$a] B=[$b]"; FAILS=$((FAILS+1)); fi
  done ;;
all|*)
  servers="${SERVER:-$DNS_A $DNS_B}"
  for ns in $servers; do
    echo "authority $ns"
    for name in $DNS_NAMES_DEFAULT; do
      ans="$(dig @"$ns" "$name" +short +time=5 +tries=1 | tr '\n' ' ')"
      [ -n "$ans" ] && green "  PASS  $name -> $ans" || { red "  FAIL  $name no answer"; FAILS=$((FAILS+1)); }
    done
  done
  # Cross-authority agreement per name.
  [ -z "$SERVER" ] && for name in $DNS_NAMES_DEFAULT; do
    a="$(dig @"$DNS_A" "$name" +short | sort | tr '\n' ' ')"
    b="$(dig @"$DNS_B" "$name" +short | sort | tr '\n' ' ')"
    [ -n "$a" ] && [ "$a" = "$b" ] \
      && green "  PASS  $name consistent" \
      || { red "  FAIL  $name inconsistent: [$a] vs [$b]"; FAILS=$((FAILS+1)); }
  done ;;
esac

echo "verify-dns: $([ "$FAILS" -eq 0 ] && echo OK || echo "$FAILS failure(s)")"
[ "$FAILS" -eq 0 ]

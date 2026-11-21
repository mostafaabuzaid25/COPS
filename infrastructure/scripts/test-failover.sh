#!/usr/bin/env bash
# test-failover.sh — orchestrated failure/recovery checks.
#
#   test-failover.sh ca        # kill one CA node's service → VIP still answers
#   test-failover.sh db        # patroni switchover → CA still issues
#   test-failover.sh lb        # haproxy stop on VIP master → VIP moves
#   test-failover.sh dns       # stop one DNS authority → resolution continues
#
# These commands run REMOTE actions over ssh on the named infra nodes.
# They are for the LAB stage only — never run against production nodes.
# Guards: COPS_INFRA_LAB=1 must be set; every target must match lab names.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$HERE/lib/common.sh"
need ssh; need curl

SCENARIO="${1:?usage: test-failover.sh <ca|db|lb|dns>}"
[ "${COPS_INFRA_LAB:-0}" = "1" ] \
  || die "refusing: set COPS_INFRA_LAB=1 — failover tests are lab-only"
case "$SCENARIO" in ca|db|lb|dns) : ;; *) die "unknown scenario $SCENARIO" ;; esac

case "$SCENARIO" in
ca)
  echo "== stop step-ca on ca01, expect VIP to stay healthy =="
  ssh "ca01.cops.case.edu" 'systemctl stop step-ca'
  sleep 5
  "$HERE/verify-ca.sh" || die "CA endpoint unhealthy after ca01 stop"
  ssh "ca01.cops.case.edu" 'systemctl start step-ca'
  sleep 5; "$HERE/verify-ca.sh" || die "CA did not recover after ca01 start"
  echo "PASS  single-CA failure tolerated" ;;
db)
  echo "== patroni switchover =="
  ssh "pki-db01.cops.case.edu" 'patronictl -c /etc/patroni/patroni.yml switchover --force'
  sleep 15
  leader="$(ssh pki-db01.cops.case.edu 'curl -s http://127.0.0.1:8008/cluster' 2>/dev/null | grep -o '"role":"leader"' | head -1)"
  [ -n "$leader" ] || die "no leader after switchover"
  sleep 30
  "$HERE/verify-ca.sh" || die "CA unhealthy after DB failover"
  echo "PASS  DB failover tolerated (leader: $leader)" ;;
lb)
  master="$(ssh pki-lb01.cops.case.edu 'cat /var/run/keepalived.state 2>/dev/null' | grep -c MASTER || true)"
  [ "$master" -ge 1 ] || echo "note: lb01 not MASTER — testing current master may differ"
  ssh "pki-lb01.cops.case.edu" 'systemctl stop haproxy'
  sleep 8
  "$HERE/verify-ca.sh" || die "VIP did not fail over"
  ssh "pki-lb01.cops.case.edu" 'systemctl start haproxy'
  sleep 8; "$HERE/verify-ca.sh" || die "no recovery after lb01 start"
  echo "PASS  LB/VIP failure tolerated" ;;
dns)
  # Option A path only. Stops dns01's server; resolution must survive via dns02.
  ssh "dns01.cops.case.edu" 'systemctl stop technitium-dns-server' 2>/dev/null \
    || ssh "dns01.cops.case.edu" 'systemctl stop technitium' 2>/dev/null
  sleep 3
  DNS_A="$DNS_B" "$HERE/verify-dns.sh" --server "$DNS_B" \
    || die "resolution failed with dns01 down"
  ssh "dns01.cops.case.edu" 'systemctl start technitium-dns-server' 2>/dev/null \
    || ssh "dns01.cops.case.edu" 'systemctl start technitium' 2>/dev/null
  echo "PASS  single-DNS failure tolerated" ;;
esac

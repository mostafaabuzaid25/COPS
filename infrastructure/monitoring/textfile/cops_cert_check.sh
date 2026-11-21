#!/usr/bin/env bash
# cops_cert_check.sh — node_exporter textfile collector.
# Emits expiry metadata for local cert files + renewal counters.
# Installed by pki_monitoring role into /var/lib/node_exporter/textfile/.
set -uo pipefail

OUT_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}"
OUT="${OUT_DIR}/cops_pki.prom.$$"
CERTS_FILE="${CERTS_FILE:-/etc/cops-pki/watched-certs.txt}"   # path-per-line
NOW="$(date +%s)"

{
  echo "# HELP cops_cert_not_after_seconds Seconds until leaf expiry."
  echo "# TYPE cops_cert_not_after_seconds gauge"
  while IFS= read -r f; do
    case "$f" in ''|\#*) continue;; esac
    [ -f "$f" ] || continue
    end="$(openssl x509 -in "$f" -noout -enddate 2>/dev/null | cut -d= -f2)"
    [ -n "$end" ] || continue
    epoch="$(date -d "$end" +%s 2>/dev/null)" || continue
    echo "cops_cert_not_after_seconds{file=\"${f}\"} $((epoch - NOW))"
  done < "$CERTS_FILE" 2>/dev/null

  echo "# HELP cops_cert_renew_failures_total Renewal failure count."
  echo "# TYPE cops_cert_renew_failures_total counter"
  fails="$(journalctl -u 'cops-cert-renew@*' --since '1970-01-01' -o cat 2>/dev/null | grep -c 'result=error' || true)"
  echo "cops_cert_renew_failures_total ${fails:-0}"

  echo "# HELP cops_vrrp_state keepalived state (2=MASTER,1=BACKUP,0=FAULT)."
  echo "# TYPE cops_vrrp_state gauge"
  state=0
  [ -f /var/run/keepalived.state ] && . /var/run/keepalived.state 2>/dev/null || true
  [ "${VRRP_STATE:-}" = "MASTER" ] && state=2
  [ "${VRRP_STATE:-}" = "BACKUP" ] && state=1
  echo "cops_vrrp_state ${state}"
} > "$OUT"

mv -T "$OUT" "${OUT_DIR}/cops_pki.prom"

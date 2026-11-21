#!/usr/bin/env bash
# test-renewal.sh — exercise the renewal path for one enrolled cert.
#
#   test-renewal.sh --check-only <name>   # report days remaining, exit 0
#   test-renewal.sh <name>                # run the renewal unit once
#   test-renewal.sh --force-fail <name>   # sabotage hook → prove rollback
#
# Runs on the SERVICE HOST (where the cert + timer live), as root.
set -uo pipefail
need() { command -v "$1" >/dev/null 2>&1 || { echo "missing tool: $1" >&2; exit 1; }; }
need openssl; need systemctl

MODE=run; NAME=""
case "${1:-}" in
  --check-only) MODE=check; NAME="${2:?}" ;;
  --force-fail) MODE=fail; NAME="${2:?}" ;;
  '')           echo "usage: test-renewal.sh [--check-only|--force-fail] <name>" >&2; exit 1 ;;
  *)            MODE=run; NAME="$1" ;;
esac

ENV="/etc/cops-pki/certs.d/${NAME}.env"
[ -f "$ENV" ] || { echo "no enrolled cert env at $ENV" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ENV"

case "$MODE" in
check)
  end="$(openssl x509 -in "$CERT_FILE" -noout -enddate | cut -d= -f2)"
  epoch="$(date -d "$end" +%s)"; now="$(date +%s)"
  echo "$NAME: $(( (epoch - now) / 86400 )) days remaining ($end)"
  ;;
run)
  before="$(openssl x509 -in "$CERT_FILE" -noout -serial)"
  systemctl start "cops-cert-renew@${NAME}.service" \
    && echo "renewal unit completed" \
    || { echo "renewal unit FAILED — see journalctl -u cops-cert-renew@${NAME}" >&2; exit 1; }
  after="$(openssl x509 -in "$CERT_FILE" -noout -serial)"
  [ "$before" != "$after" ] && echo "PASS  serial rotated ($after)" \
    || echo "NOTE  serial unchanged — cert was still outside renewal window"
  ;;
fail)
  # Prove rollback: point the hook at a guaranteed failure, run the unit,
  # confirm the original pair is restored and service stays up.
  [ -n "${DEPLOY_HOOK:-}" ] || { echo "no DEPLOY_HOOK in $ENV — nothing to sabotage" >&2; exit 1; }
  orig="$(cat "$ENV")"
  cp -a "$ENV" "$ENV.test-bak"
  trap 'mv -f "$ENV.test-bak" "$ENV"' EXIT
  serial_before="$(openssl x509 -in "$CERT_FILE" -noout -serial)"
  sed -i 's|^DEPLOY_HOOK=.*|DEPLOY_HOOK=/bin/false|' "$ENV"
  if systemctl start "cops-cert-renew@${NAME}.service" >/dev/null 2>&1; then
    echo "FAIL  renewal succeeded with broken hook — rollback not proven" >&2
    exit 1
  fi
  serial_after="$(openssl x509 -in "$CERT_FILE" -noout -serial)"
  [ "$serial_before" = "$serial_after" ] \
    && echo "PASS  failed deploy rolled back to original pair" \
    || { echo "FAIL  cert changed despite failed hook" >&2; exit 1; }
  ;;
esac

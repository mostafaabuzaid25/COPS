#!/usr/bin/env bash
# install-root.sh — fingerprint-verified COPS Root CA install.
# Manual equivalent of the ca_trust Ansible role for a single host.
# Usage: install-root.sh <root-ca.pem> <expected-sha256-fingerprint>
set -euo pipefail

PEM="${1:?usage: install-root.sh <pem> <expected-sha256-fp>}"
EXPECTED="${2:?expected SHA-256 fingerprint required}"
TAG="cops-ca-trust"

[ -f "$PEM" ] || { echo "install-root: $PEM not found" >&2; exit 1; }
openssl x509 -in "$PEM" -noout >/dev/null 2>&1 \
  || { echo "install-root: $PEM is not a parseable certificate" >&2; exit 1; }
CN="$(openssl x509 -in "$PEM" -noout -subject -nameopt RFC2253 | sed -n 's/.*CN=//p')"
case "$CN" in
  *"COPS Root CA"*) : ;;
  *) echo "install-root: refusing — subject CN '$CN' is not COPS Root CA" >&2; exit 1 ;;
esac

FP="$(openssl x509 -in "$PEM" -noout -fingerprint -sha256 | tr 'A-F' 'a-f')"
EXP="$(echo "$EXPECTED" | tr 'A-F' 'a-f')"
[ "$FP" = "$EXP" ] || {
  echo "install-root: FINGERPRINT MISMATCH" >&2
  echo "  got:      $FP" >&2
  echo "  expected: $EXP" >&2
  logger -t "$TAG" "action=install result=fingerprint_mismatch cn=$CN"
  exit 1
}

if [ -d /etc/pki/ca-trust/source/anchors ]; then          # RHEL family
  install -m 0644 "$PEM" /etc/pki/ca-trust/source/anchors/cops-root-ca.pem
  update-ca-trust extract
elif [ -d /usr/local/share/ca-certificates ]; then         # Debian/Ubuntu/PVE
  install -m 0644 "$PEM" /usr/local/share/ca-certificates/cops-root-ca.crt
  update-ca-certificates
else
  echo "install-root: no known trust anchor directory" >&2; exit 1
fi
logger -t "$TAG" "action=install result=ok cn=$CN fingerprint=$FP"
echo "install-root: trusted $CN ($FP)"

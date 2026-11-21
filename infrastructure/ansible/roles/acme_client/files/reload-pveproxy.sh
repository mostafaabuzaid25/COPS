#!/usr/bin/env bash
# Deploy hook: install the renewed pair into the node-local pveproxy slot
# via the SUPPORTED interface, then reload. pveproxy-ssl files under
# /etc/pve/nodes/ are Proxmox-managed — never write them directly.
set -euo pipefail
CERT_ENV="${CERT_ENV:-/etc/cops-pki/certs.d/proxmox.env}"
[ -f "$CERT_ENV" ] || { echo "reload-pveproxy: missing $CERT_ENV" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CERT_ENV"
: "${CERT_FILE:?}" "${KEY_FILE:?}"

openssl x509 -in "$CERT_FILE" -checkend 3600 >/dev/null \
  || { echo "reload-pveproxy: candidate cert <1h validity" >&2; exit 1; }

pvenode cert set "$CERT_FILE" "$KEY_FILE" --restart 0 \
  || { echo "reload-pveproxy: pvenode cert set failed" >&2; exit 1; }
systemctl reload pveproxy
sleep 2
systemctl is-active --quiet pveproxy || { echo "reload-pveproxy: pveproxy inactive" >&2; exit 1; }

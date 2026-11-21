#!/usr/bin/env bash
# keepalived vrrp_script — VIP is healthy only if haproxy is alive AND
# at least one CA backend is up (per the stats socket).
set -u
systemctl is-active --quiet haproxy || exit 1
# Ask the admin socket for backend status; any UP server suffices.
if command -v socat >/dev/null 2>&1; then
  echo "show stat" | socat stdio /run/haproxy/admin.sock 2>/dev/null \
    | awk -F, '$1=="be_ca" && $18=="UP" {f=1} END{exit !f}' || exit 1
fi
exit 0

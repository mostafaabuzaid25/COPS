#!/usr/bin/env bash
# Deploy hook: validate then reload haproxy (master process re-exec).
set -euo pipefail
CFG="${HAPROXY_CFG:-/etc/haproxy/haproxy.cfg}"
haproxy -c -f "$CFG" >/dev/null 2>&1 || { echo "reload-haproxy: config check failed" >&2; exit 1; }
systemctl reload haproxy
sleep 1
systemctl is-active --quiet haproxy || { echo "reload-haproxy: haproxy inactive" >&2; exit 1; }

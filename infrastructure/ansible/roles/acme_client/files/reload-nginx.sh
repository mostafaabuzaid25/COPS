#!/usr/bin/env bash
# Deploy hook: verify config then reload nginx. Used by renew-cert.sh.
set -euo pipefail
nginx -t >/dev/null 2>&1 || { echo "reload-nginx: nginx -t failed" >&2; exit 1; }
systemctl reload nginx
sleep 1
systemctl is-active --quiet nginx || { echo "reload-nginx: nginx inactive after reload" >&2; exit 1; }

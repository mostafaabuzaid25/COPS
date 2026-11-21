#!/usr/bin/env bash
# Deploy hook: reload postgres to pick up the renewed server cert.
# Patroni propagates a pg reload without dropping the leader.
set -euo pipefail
systemctl reload postgresql 2>/dev/null || systemctl reload postgres 2>/dev/null || {
  # inside Patroni setups 'postgresql' may not be a unit; use patroni REST
  curl -sf -X POST "http://127.0.0.1:8008/reload" \
    || { echo "reload-postgres: no unit and patroni /reload failed" >&2; exit 1; }
}
sleep 1
pg_isready -q -h 127.0.0.1 -p 5432 || { echo "reload-postgres: pg_isready failed" >&2; exit 1; }

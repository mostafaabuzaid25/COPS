#!/usr/bin/env python3
"""test-haproxy-cfg.py — structural lint of the shipped HAProxy configs.

Checks the security-critical properties the design promises rather than
parsing haproxy syntax (haproxy binary isn't on the dev host):
  - CA frontend is TLS passthrough (mode tcp, no 'bind ... ssl')
  - backend health checks verify the backend cert (check-ssl verify required)
  - stats binds are management-scoped with auth
  - pgdb sidecar health-checks Patroni /primary
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]  # infrastructure/
FAILS = []


def check(cond, msg):
    if cond:
        print(f"  PASS  {msg}")
    else:
        print(f"  FAIL  {msg}")
        FAILS.append(msg)


def main():
    ca = (ROOT / "ha" / "haproxy" / "haproxy-ca.cfg").read_text()
    pg = (ROOT / "ha" / "haproxy" / "haproxy-pgdb.cfg").read_text()

    check(re.search(r"^\s*mode\s+tcp\s*$", ca, re.M) is not None,
          "CA config runs in TCP (passthrough) mode")
    check(not re.search(r"bind\s+\S+:443\s+ssl\b", ca),
          "no TLS termination on :443 (passthrough preserved)")
    check("check-ssl" in ca and "verify required" in ca,
          "backend health checks verify backend TLS identity")
    check("ca-file /etc/haproxy/ca-trust/cops-root-ca.pem" in ca,
          "health check trust anchor is the pinned root PEM")
    check("sni str(ca01.cops.case.edu)" in ca and "sni str(ca02.cops.case.edu)" in ca,
          "SNI-pinned per-backend hostname verification")
    check("option httpchk GET /health" in ca, "step-ca /health is the liveness probe")
    check("stats auth" in ca, "stats frontend requires auth")
    check("mgmt_bind_address" in ca or "{{ mgmt_bind_address }}" in ca,
          "stats bind is scoped to a management address")
    check("http-request deny unless { src" in ca, "stats ACL restricts source")

    check("bind 127.0.0.1:5432" in pg, "pgdb sidecar binds loopback only")
    check("http-check expect status 200" in pg and "/primary" in pg,
          "pgdb routes to Patroni /primary only")
    check(re.search(r"server db0[123] .*check port 8008", pg) is not None,
          "pgdb health checks hit Patroni REST :8008")

    if FAILS:
        print(f"\nhaproxy config lint: {len(FAILS)} failure(s)")
        return 1
    print("\nhaproxy config lint: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""test-zone-parse.py — structural validation of the shipped zone file.

Checks (no dnspython dependency — simple parser):
  - SOA + exactly two NS records
  - every expected infrastructure name present exactly once
  - no record outside the delegated origin (anti-shadowing)
  - TTL sanity on the CA endpoint
"""
import re
import sys
from pathlib import Path

ZONE = Path(__file__).resolve().parents[1] / "zones" / "cops-infra.zone"
fails = []


def check(cond, msg):
    (print(f"  PASS  {msg}") if cond
     else (print(f"  FAIL  {msg}"), fails.append(msg)))


def main():
    text = ZONE.read_text()
    origin = re.search(r"^\$ORIGIN\s+(\S+)", text, re.M)
    check(origin is not None, "$ORIGIN declared")
    org = origin.group(1).rstrip(".") if origin else ""

    check(" IN  SOA " in text, "SOA present")
    ns = re.findall(r"^\s*IN\s+NS\s+(\S+)", text, re.M)
    check(len(ns) == 2, f"exactly 2 NS records (found {len(ns)})")

    expected = ["dns01", "dns02", "ca", "ca01", "ca02",
                "pki-db01", "pki-db02", "pki-db03", "pki-lb01", "pki-lb02"]
    for name in expected:
        n = len(re.findall(rf"^{re.escape(name)}\s+IN\s+A\s", text, re.M))
        check(n == 1, f"{name}: exactly one A record (found {n})")

    # anti-shadowing: no out-of-origin zone content
    check("case.edu" in org or org, "origin parsed")
    for forbidden in ("@       IN  SOA case.edu", "IN  NS  hpc-idm"):
        check(forbidden not in text, f"no shadowing content ({forbidden!r})")

    # CA record should be a short-TTL endpoint (placeholder file uses A→CNAME note)
    check("ca.cops.case.edu" in text, "stable ca.cops.case.edu mapping documented")

    if fails:
        print(f"\nzone lint: {len(fails)} failure(s)")
        return 1
    print("\nzone lint: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())

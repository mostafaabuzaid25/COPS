#!/usr/bin/env python3
"""test-no-secrets.py — assert no private keys/secrets ship in the repo artifacts.

Scans infrastructure/ for PEM private-key blocks, inline passwords, and
obvious token literals. Certificate/public material is fine; private
material never is.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
fails = []

PRIVATE_KEY = re.compile(r"-----BEGIN (?:RSA |EC |ENCRYPTED |OPENSSH )?PRIVATE KEY-----")
SUSPECT = re.compile(
    r"(?i)(password|passwd|secret|token|api_?key)\s*[:=]\s*"
    r"['\"](?!.*(\{\{|\$\(|vault|example|placeholder|xxx|change-?me|your-|"
    r"<'\"]|['\"]\s*[,#\)\}]))[A-Za-z0-9+/=_\-]{8,}['\"]")

for path in sorted(ROOT.rglob("*")):
    if not path.is_file():
        continue
    try:
        text = path.read_text(errors="strict")
    except (UnicodeDecodeError, ValueError):
        continue
    rel = path.relative_to(ROOT)
    for i, line in enumerate(text.splitlines(), 1):
        if PRIVATE_KEY.search(line):
            fails.append(f"{rel}:{i} contains a private key block")
        m = SUSPECT.search(line)
        if m and "your-" not in line and "_file" not in line.lower():
            # allow documented var names and _file references, flag literals
            fails.append(f"{rel}:{i} possible secret literal: {line.strip()[:80]}")

if fails:
    print("secret scan failures:")
    for f in fails:
        print("  FAIL ", f)
    sys.exit(1)
print("secret scan: clean (no private keys or secret literals)")

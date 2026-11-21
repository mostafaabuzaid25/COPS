#!/usr/bin/env python3
"""test-template-lint.py — structural lints for shipped configs.

- every JSON/JSON-with-Jinja file parses after Jinja substitution
- every YAML file parses after Jinja substitution
- every .service unit has [Unit]/[Service]/[Install]
- every .timer has [Timer]
- ca.json.tmpl carries the required security keys
"""
import json
import re
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    yaml = None

ROOT = Path(__file__).resolve().parents[1]
fails = []


def check(cond, msg):
    (print(f"  PASS  {msg}") if cond
     else (print(f"  FAIL  {msg}"), fails.append(msg)))


def dejinja(text, repl="X"):
    text = re.sub(r"\{%.*?%\}", "", text, flags=re.S)
    text = re.sub(r"\{\{.*?\}\}", repl, text, flags=re.S)
    return text


def main():
    jsons = list(ROOT.rglob("*.json")) + [ROOT / "pki/smallstep/ca.json.tmpl"]
    for p in sorted(jsons):
        if not p.is_file():
            continue
        try:
            json.loads(dejinja(p.read_text(), repl="0"))
            print(f"  PASS  json parses: {p.relative_to(ROOT)}")
        except Exception as e:  # noqa: BLE001
            print(f"  FAIL  json parse {p.relative_to(ROOT)}: {e}")
            fails.append(str(p))

    if yaml:
        for p in sorted(ROOT.rglob("*.yml")):
            try:
                yaml.safe_load(dejinja(p.read_text()))
                print(f"  PASS  yaml parses: {p.relative_to(ROOT)}")
            except Exception as e:  # noqa: BLE001
                print(f"  FAIL  yaml parse {p.relative_to(ROOT)}: {e}")
                fails.append(str(p))

    for p in sorted(ROOT.rglob("*.service")):
        t = p.read_text()
        for sec in ("[Unit]", "[Service]", "[Install]"):
            check(sec in t, f"{p.relative_to(ROOT)} has {sec}")
    for p in sorted(ROOT.rglob("*.timer")):
        check("[Timer]" in p.read_text(), f"{p.relative_to(ROOT)} has [Timer]")

    ca = (ROOT / "pki/smallstep/ca.json.tmpl").read_text()
    for key in ('"internal-acme"', '"internal-wildcard-acme"',
                '"allowWildcardNames"', '"postgresql"',
                '"maxTLSCertDuration": "168h"',
                'TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256'):
        check(key in ca, f"ca.json.tmpl contains {key}")
    check('"sslmode' not in ca or 'verify' in ca,
          "ca.json dataSource requires verified TLS")

    if fails:
        print(f"\ntemplate lint: {len(fails)} failure(s)")
        return 1
    print("\ntemplate lint: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())

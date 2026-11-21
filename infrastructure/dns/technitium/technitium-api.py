#!/usr/bin/env python3
"""technitium-api.py — minimal Technitium admin API client.

Used by the dns role and by DNS-01 automation to create/delete records
in the delegated zone. Token comes from a root-only file, never argv.

  usage: technitium-api.py <base-url> <token-file> <action> [args]

  actions:
    add    <zone> <name> <type> <value> [ttl]
    delete <zone> <name> <type> <value>
    list   <zone>
    health

Requires: python3, urllib only (stdlib). TLS verification is ON and
required — pass https:// urls; the CA bundle is the system store.
"""
import json
import ssl
import sys
import urllib.parse
import urllib.request


def fail(msg, code=1):
    print(f"technitium-api: {msg}", file=sys.stderr)
    sys.exit(code)


def api(base, token, path, params):
    url = f"{base.rstrip('/')}/api/{path}?" + urllib.parse.urlencode(
        {**params, "token": token})
    ctx = ssl.create_default_context()
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=10, context=ctx) as r:
        body = json.loads(r.read().decode())
    if body.get("status") != "ok":
        fail(f"API error on {path}: {body.get('errorMessage', body)}")
    return body


def main():
    if len(sys.argv) < 4:
        fail("usage: technitium-api.py <base-url> <token-file> <action> [args]")
    base, tokenfile, action, *args = sys.argv[1:]
    if not base.startswith("https://"):
        fail("base URL must be https:// (no plaintext API)")
    try:
        token = open(tokenfile).read().strip()
    except OSError as e:
        fail(f"cannot read token file {tokenfile}: {e}")
    if not token:
        fail("empty token")

    if action == "health":
        body = api(base, token, "dashboard/stats/get", {})
        print(json.dumps({"status": "ok", "response": body.get("response", {})}))
    elif action == "list":
        (zone,) = args
        body = api(base, token, "zones/records/get",
                   {"domain": zone, "zone": zone, "listZone": "true"})
        print(json.dumps(body.get("response", {}), indent=2))
    elif action == "add":
        zone, name, rtype, value, *rest = args
        api(base, token, "zones/records/add",
            {"domain": name, "zone": zone, "type": rtype,
             "value": value, "ttl": rest[0] if rest else "300"})
        print(f"added {name} {rtype} {value}")
    elif action == "delete":
        zone, name, rtype, value = args
        api(base, token, "zones/records/delete",
            {"domain": name, "zone": zone, "type": rtype, "value": value})
        print(f"deleted {name} {rtype} {value}")
    else:
        fail(f"unknown action {action}")


if __name__ == "__main__":
    main()

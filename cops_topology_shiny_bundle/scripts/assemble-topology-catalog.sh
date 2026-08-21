#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PARTS="$ROOT/.parts/topologies.xz.b64.*"
OUT="$ROOT/config/topologies.json"
EXPECTED="e0d16b8bdb398723236f3ab835385a0d79f5fee098fd142776e002fadedf0456"

mkdir -p "$ROOT/config"
cat $PARTS | base64 -d | xz -d > "$OUT"
printf '%s  %s\n' "$EXPECTED" "$OUT" | sha256sum -c -
python3 -m json.tool "$OUT" >/dev/null
printf 'Assembled %s\n' "$OUT"

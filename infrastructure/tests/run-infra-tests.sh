#!/usr/bin/env bash
# run-infra-tests.sh — the local, safe verification suite for the
# infrastructure artifacts. No production targets, no credentials.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA="$(dirname "$HERE")"
PASS=0; FAIL=0

run() {
  echo "=== $* ==="
  if "$@"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "  ^^ FAILED: $*"; fi
}

# 1. bash syntax check on every shipped shell script.
echo "=== bash -n on all shell scripts ==="
sfail=0
while IFS= read -r f; do
  if ! bash -n "$f" 2>/dev/null; then echo "  FAIL  bash -n $f"; sfail=$((sfail+1)); fi
done < <(find "$INFRA" -name '*.sh' -type f | sort)
[ "$sfail" -eq 0 ] && { echo "  all shell scripts parse"; PASS=$((PASS+1)); } \
                  || { echo "  $sfail shell script(s) failed"; FAIL=$((FAIL+1)); }

# 2. executable fixture PKI chain test (real openssl crypto).
run bash "$INFRA/pki/tests/test-pki-fixture.sh"

# 3. structural lints.
run python3 "$HERE/test-template-lint.py"
run python3 "$HERE/test-no-secrets.py"
run python3 "$INFRA/dns/tests/test-zone-parse.py"
run python3 "$INFRA/ha/tests/test-haproxy-cfg.py"

# 4. executable bits sane on scripts.
echo "=== executable bits ==="
xmiss=0
while IFS= read -r f; do
  [ -x "$f" ] || { echo "  not executable: $f"; xmiss=$((xmiss+1)); }
done < <(find "$INFRA/scripts" "$INFRA/pki" "$INFRA/dns" "$INFRA/monitoring" \( -name '*.sh' -o -name 'technitium-api.py' \) ! -path '*/lib/*' | sort)
[ "$xmiss" -eq 0 ] && { echo "  all scripts executable"; PASS=$((PASS+1)); } \
                  || { echo "  $xmiss missing +x"; FAIL=$((FAIL+1)); }

echo "============================================================="
echo "infra test suite: $PASS group(s) passed, $FAIL group(s) failed"
[ "$FAIL" -eq 0 ]

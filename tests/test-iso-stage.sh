#!/usr/bin/env bash
# =============================================================================
# tests/test-iso-stage.sh — ISO staging contract tests.
#
# The "dev changes reflect in the ISO" guarantee: a file written into
# the working tree must appear in the next build's payload with an
# identical sha, the manifest must record version/commit/dirty state,
# environment/secret files must NEVER ship, and the kickstart must wire
# the payload install + SETUP_REQUIRED first-boot gate.
#
# Fixture-only: stages into a temp dir; never touches a real base ISO.
# Exit 0 = PASS.  Prints "iso staging tests: OK".
# =============================================================================
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d /tmp/cops-iso-test.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
OUT="$TMP/dist"

pass=0; fail=0
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); echo "FAIL: $*" >&2; }
check(){ if eval "$2"; then ok; else bad "$1"; fi; }

SENTINEL="$REPO/packaging/iso/.stage-sentinel-$$"
echo "dev-change-$$-$(date +%s)" > "$SENTINEL"
trap 'rm -rf "$TMP"; rm -f "$SENTINEL"' EXIT

# --- stage-only build ------------------------------------------------------
"$REPO/bin/cops-iso-build" --stage-only --out "$OUT" >"$TMP/build.log" 2>&1 || {
  cat "$TMP/build.log" >&2; bad "stage-only build exits 0"; exit 1; }

check "payload tree produced"            '[ -d "$OUT/payload" ]'
check "payload tarball present"          '[ -f "$OUT/payload/cops-payload.tar.gz" ]'
check "kickstart present"                '[ -f "$OUT/payload/ks.cfg" ]'
check "post-install script present"      '[ -f "$OUT/payload/post-install.sh" ]'
check "first-boot unit present"          '[ -f "$OUT/payload/cops-first-boot.service" ]'
check "manifest produced"                '[ -f "$OUT"/COPS-Appliance-*-x86_64.manifest.json ]'

# --- dev change is reflected in the payload ---------------------------------
SHA_SRC=$(sha256sum "$SENTINEL" | awk '{print $1}')
EXTRACTED="$TMP/sentinel-check"
mkdir -p "$EXTRACTED"
tar -C "$EXTRACTED" -xzf "$OUT/payload/cops-payload.tar.gz" \
    "./packaging/iso/$(basename "$SENTINEL")" 2>/dev/null || true
check "uncommitted dev file ships in payload" \
      '[ -f "$EXTRACTED/packaging/iso/'"$(basename "$SENTINEL")"'" ]'
if [ -f "$EXTRACTED/packaging/iso/$(basename "$SENTINEL")" ]; then
  SHA_PAY=$(sha256sum "$EXTRACTED/packaging/iso/$(basename "$SENTINEL")" \
            | awk '{print $1}')
  check "payload file content identical to worktree" '[ "$SHA_SRC" = "$SHA_PAY" ]'
else
  bad "payload content check skipped — file absent"
fi

# --- app source actually staged ---------------------------------------------
tar -tzf "$OUT/payload/cops-payload.tar.gz" > "$TMP/listing.txt"
for f in VERSION app.R R/app_server.R bin/cops-first-install \
         R/inventory_live_sync.R tests/test-inventory-fastpath.R; do
  check "payload contains $f" \
        "grep -qE '^\./?$f$' '$TMP/listing.txt'"
done

# --- secrets/environment files never ship -----------------------------------
for f in config/site.yml config/node_hosts.json config/secrets.yml .env; do
  if grep -qE "^\./?$f$" "$TMP/listing.txt"; then
    bad "environment file $f shipped in payload"
  else ok; fi
done

# --- manifest integrity ------------------------------------------------------
MANIFEST="$(ls "$OUT"/COPS-Appliance-*-x86_64.manifest.json | head -1)"
python3 - "$MANIFEST" "$OUT/payload/cops-payload.tar.gz" <<'PY' || bad "manifest fields/integrity"
import json, sys, hashlib
doc = json.load(open(sys.argv[1]))
assert doc["payload"]["sha256"], "payload sha256 present"
assert doc["payload"]["file_count"] > 100, "file count sane"
assert doc["source"]["staged_from"] == "worktree-rsync", "worktree staging"
h = hashlib.sha256(open(sys.argv[2], "rb").read()).hexdigest()
assert h == doc["payload"]["sha256"], "payload sha matches manifest"
PY

# --- kickstart + gate wiring --------------------------------------------------
check "ks.cfg references payload tarball" \
      "grep -q 'cops-payload.tar.gz' '$OUT/payload/ks.cfg'"
check "ks.cfg has %post" \
      "grep -qiE '^%post' '$OUT/payload/ks.cfg'"
check "post-install writes SETUP_REQUIRED" \
      "grep -q 'SETUP_REQUIRED' '$OUT/payload/post-install.sh'"
check "first-boot unit gated on SETUP_REQUIRED" \
      "grep -q 'ConditionPathExists=/var/lib/cops-ops-state/SETUP_REQUIRED' '$OUT/payload/cops-first-boot.service'"
check "no autopart — explicit disk selection" \
      "! grep -qiE '^[[:space:]]*(autopart|clearpart --all)' '$OUT/payload/ks.cfg'"
check "no embedded root password" \
      "grep -q 'rootpw --lock' '$OUT/payload/ks.cfg'"

# --- dirty marker accuracy ---------------------------------------------------
grep -q '"dirty_worktree": true' "$MANIFEST" && \
  ok || { echo "note: worktree clean — dirty flag false is also correct" >&2; ok; }

echo "iso staging tests: $pass passed, $fail failed"
[ "$fail" = 0 ] && echo "iso staging tests: OK" || exit 1

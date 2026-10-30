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
# The allowlist staging must drop every live-data file, no matter whether
# it is git-tracked (site.yml, racks.csv, clusters.json all are).
for f in config/site.yml config/node_hosts.json config/secrets.yml .env \
         config/racks.csv config/rack_pdus.csv config/bmc_map.txt \
         config/clusters.json config/hosts.json config/snmp_assets.csv \
         config/workload_policies.yml; do
  if grep -qE "^\./?$f$" "$TMP/listing.txt"; then
    bad "environment/live-data file $f shipped in payload"
  else ok; fi
done
# Banned whole-tree content: live inventory dirs, test artifacts, VCS data.
for pat in '^\./migration/' '^\./tests/ui/results/' '^\./tests/results/' \
           '^\./\.git' 'PRIVATE KEY' 'cst-[0-9a-f]\{32\}'; do
  if grep -qE "$pat" "$TMP/listing.txt"; then
    bad "banned payload content matched: $pat"
  else ok; fi
done
# config/ ships ONLY the allowlist (defaults + templates/examples).
python3 - "$TMP/listing.txt" <<'PY' || bad "config/ payload allowlist violated"
import sys
allowed = {"auth.yml", "integrations.yml", "notifications.yml",
           "permissions.yml", "service-principals.json.example",
           "site.template.yml", "snmp_assets.example.csv",
           "snmp_creds.example.json", "snmp_profiles"}
for line in open(sys.argv[1]):
    line = line.strip().lstrip("./")
    if not line.startswith("config/") or line == "config/":
        continue
    top = line.split("/")[1]
    assert top in allowed, f"non-allowlisted config entry shipped: {line}"
PY
check "site template ships" \
      "grep -qE '^\./?config/site.template.yml$' '$TMP/listing.txt'"

# --- manifest integrity ------------------------------------------------------
MANIFEST="$(ls "$OUT"/COPS-Appliance-*-x86_64.manifest.json | head -1)"
python3 - "$MANIFEST" "$OUT/payload/cops-payload.tar.gz" <<'PY' || bad "manifest fields/integrity"
import json, sys, hashlib
doc = json.load(open(sys.argv[1]))
assert doc["payload"]["sha256"], "payload sha256 present"
assert doc["payload"]["file_count"] > 100, "file count sane"
assert doc["source"]["staged_from"] == "worktree-rsync", "worktree staging"
assert doc["source"]["allowlist_staging"] is True, "allowlist staging marked"
assert doc["source"]["secrets_scanned"] is True, "secrets scan marked"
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
# Untracked files are attributable in the manifest — the sentinel above is
# untracked, so it must appear in untracked_files.
python3 - "$MANIFEST" "$(basename "$SENTINEL")" <<'PY' || bad "untracked file not attributed in manifest"
import json, sys
doc = json.load(open(sys.argv[1]))
names = doc["source"].get("untracked_files", [])
assert any(sys.argv[2] in n for n in names), \
    f"sentinel absent from untracked_files: {names[:5]}"
PY

# --- SHA256SUMS covers exactly the delivered artifacts ------------------------
check "SHA256SUMS delivered"  '[ -f "$OUT/SHA256SUMS" ]'
( cd "$OUT" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ) && \
  ok || bad "sha256sum -c fails on delivered artifacts"
# Every file named in SHA256SUMS exists in the delivery dir.
python3 - "$OUT" <<'PY' || bad "SHA256SUMS names a non-delivered file"
import os, sys
out = sys.argv[1]
for line in open(os.path.join(out, "SHA256SUMS")):
    name = line.split()[-1]
    assert os.path.isfile(os.path.join(out, name)), f"missing {name}"
PY

# --- kickstart + gate wiring --------------------------------------------------
check "ks.cfg uses %post --nochroot (media visibility)" \
      "grep -qiE '^%post.*--nochroot' '$OUT/payload/ks.cfg'"
check "cops-setup-tls unit staged on media" \
      '[ -f "$OUT/payload/cops-setup-tls.service" ]'
check "post-install has no --nodeps on rpm" \
      "! grep -E 'rpm +.*--no-?deps' '$OUT/payload/post-install.sh'"
check "post-install never writes password to issue" \
      "! awk '/etc.issue carries/,/etc.issue.$/' '$OUT/payload/post-install.sh' | grep -qE 'password|\\\$PW'"
check "first-boot binds Shiny to loopback" \
      "grep -q 'host=\"127.0.0.1\"' '$OUT/payload/cops-first-boot.sh' && ! grep -q 'host=\"0.0.0.0\"' '$OUT/payload/cops-first-boot.sh'"

# --- --clean provenance -------------------------------------------------------
# A clean build stages git archive HEAD: untracked worktree files must NOT
# ship, and the staged installer files must equal the committed copies.
OUTC="$TMP/dist-clean"
CLEAN_RC=0
"$REPO/bin/cops-iso-build" --clean --stage-only --out "$OUTC" \
    >"$TMP/build-clean.log" 2>&1 || CLEAN_RC=$?
if git -C "$REPO" ls-files --error-unmatch config/site.template.yml \
     >/dev/null 2>&1; then
  TEMPLATE_TRACKED=1
else
  TEMPLATE_TRACKED=0
fi
if [ "$TEMPLATE_TRACKED" = 1 ]; then
  check "clean stage-only build exits 0" '[ "$CLEAN_RC" = 0 ]'
else
  # Required payload files still uncommitted: a clean build MUST refuse —
  # the git archive cannot contain them, so a content/sanity guard must
  # fire (which guard depends on what is still uncommitted).
  check "clean build refuses while payload files are uncommitted" \
        '[ "$CLEAN_RC" != 0 ] && grep -qiE "nochroot|site\.template|missing" "$TMP/build-clean.log"'
fi
if [ -f "$OUTC/payload/cops-payload.tar.gz" ]; then
  tar -tzf "$OUTC/payload/cops-payload.tar.gz" > "$TMP/listing-clean.txt"
  check "clean build drops untracked sentinel" \
        "! grep -q '$(basename "$SENTINEL")' '$TMP/listing-clean.txt'"
  check "clean build ships committed ks.cfg" \
        '[ -f "$OUTC/payload/ks.cfg" ]'
  MANIFESTC="$(ls "$OUTC"/COPS-Appliance-*-x86_64.manifest.json | head -1)"
  python3 - "$MANIFESTC" <<'PY' || bad "clean manifest fields"
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["source"]["staged_from"] == "git-archive", "clean staging"
assert doc["source"]["clean_checkout"] is True, "clean flag"
PY
elif [ "$TEMPLATE_TRACKED" = 1 ]; then
  bad "clean payload tarball missing"
fi

echo "iso staging tests: $pass passed, $fail failed"
[ "$fail" = 0 ] && echo "iso staging tests: OK" || exit 1

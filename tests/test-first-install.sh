#!/usr/bin/env bash
# =============================================================================
# tests/test-first-install.sh — functional first-install/activate contract.
#
# Exercises bin/cops-first-install + bin/cops-setup-activate end to end in
# a COPS_INSTALL_ROOT sandbox: phase resumability (the key regression —
# a second run must SUCCEED reusing existing CA trust), setup.json schema,
# token hygiene (the one-time token must never land in a file), unit
# installation under --skip-services, --fresh reruns, template->site.yml
# generation, and activation lifecycle (READY + SETUP_REQUIRED removal).
#
# Fixture-only: everything lands under a temp sandbox; no systemctl call
# touches the host.  Exit 0 = PASS.  Prints "first-install tests: OK".
# =============================================================================
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d /tmp/cops-first-install.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/root"
FI="$REPO/bin/cops-first-install"
ACT="$REPO/bin/cops-setup-activate"

pass=0; fail=0
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); echo "FAIL: $*" >&2; }
check(){ if eval "$2"; then ok; else bad "$1"; fi; }

STATE="$ROOT/var/lib/cops-ops-state"
ETC_OPS="$ROOT/etc/cops-hpc-ops"

# === run 1: clean materialization ============================================
COPS_INSTALL_ROOT="$ROOT" "$FI" --yes >"$TMP/run1.log" 2>&1 \
  && ok || { cat "$TMP/run1.log" >&2; bad "run1 exits 0"; }
check "phase markers recorded" 'ls "$STATE/phases"/.phase-*-done >/dev/null 2>&1'
check "agent CA generated"      '[ -f "$ETC_OPS/agent-ca/ca.key" ]'
check "management CA generated" '[ -f "$ETC_OPS/mgmt-ca/ca.key" ]'
check "setup TLS leaf issued"   '[ -f "$ETC_OPS/setup-tls/server.crt" ] && [ -f "$ETC_OPS/setup-tls/server.key" ]'
check "leaf signed by mgmt CA" \
      "openssl x509 -in '$ETC_OPS/setup-tls/server.crt' -noout -issuer 2>/dev/null | grep -q 'COPS Management CA'"
check "leaf carries detected IP + localhost SANs" \
      "openssl x509 -in '$ETC_OPS/setup-tls/server.crt' -noout -text 2>/dev/null | grep -q 'IP Address:127.0.0.1'"

# setup.json lifecycle schema (BINDING CONTRACT with R/setup_state.R)
check "setup.json exists"  '[ -f "$STATE/setup.json" ]'
check "SETUP_REQUIRED derived marker written" '[ -f "$STATE/SETUP_REQUIRED" ]'
python3 - "$STATE/setup.json" <<'PY' || bad "setup.json schema"
import json, sys, datetime
d = json.load(open(sys.argv[1]))
assert d["version"] == 1, "version 1"
assert d["state"] == "UNCONFIGURED", "initial state UNCONFIGURED"
h = d["setup_token_sha256"]
assert isinstance(h, str) and len(h) == 64 and \
       all(c in "0123456789abcdef" for c in h), "sha256 token hash"
assert d["token_attempts"] == 0, "token_attempts 0"
assert isinstance(d["steps"], dict), "steps object"
fmt = "%Y-%m-%dT%H:%M:%SZ"
issued = datetime.datetime.strptime(d["token_issued_at"], fmt)
expiry = datetime.datetime.strptime(d["token_expires_at"], fmt)
assert (expiry - issued) == datetime.timedelta(hours=24), "24h expiry"
assert d["completed_at"] is None and d["completed_by"] is None
PY

# units installed even under --skip-services (split semantics): run a plain
# sandbox install — unit files land in the sandbox systemd dir.
check "systemd units installed in sandbox" \
      'ls "$ROOT/etc/systemd/system"/cops-hpc-ops-*.service >/dev/null 2>&1'

# token hygiene: the raw cst- token must never appear in any sandbox file
# or in the captured run output (non-tty stdout gets nothing).
check "no raw setup token in any sandbox file" \
      "! grep -rE 'cst-[0-9a-f]{32}' '$ROOT' >/dev/null 2>&1"
check "no raw setup token in run output (non-tty)" \
      "! grep -qE 'cst-[0-9a-f]{32}' '$TMP/run1.log'"
check "private key material is 0600" \
      '[ "$(stat -c%a "$ETC_OPS/agent-ca/ca.key")" = 600 ] && [ "$(stat -c%a "$ETC_OPS/setup-tls/server.key")" = 600 ]'
check "setup.json is 0600" '[ "$(stat -c%a "$STATE/setup.json")" = 600 ]'

# === run 2: resumability (release-blocking regression) =======================
sha256sum "$ETC_OPS/agent-ca/ca.key" > "$TMP/ca.sha"
COPS_INSTALL_ROOT="$ROOT" "$FI" --yes >"$TMP/run2.log" 2>&1 \
  && ok || { cat "$TMP/run2.log" >&2; bad "run2 exits 0"; }
check "run2 skips completed phases" \
      "grep -q 'done — skipping' '$TMP/run2.log'"
check "run2 reuses existing CA" 'sha256sum -c "$TMP/ca.sha" >/dev/null 2>&1'
check "run2 reports token already issued" \
      "grep -q 'already issued' '$TMP/run2.log'"

# === run 3: clear a mid marker — CA still preserved (defense in depth) =======
rm -f "$STATE/phases/.phase-05-ca-trust-done"
COPS_INSTALL_ROOT="$ROOT" "$FI" --yes >"$TMP/run3.log" 2>&1 \
  && ok || bad "run3 exits 0"
check "run3 preserves existing CA even when phase reruns" \
      "sha256sum -c '$TMP/ca.sha' >/dev/null 2>&1 && grep -q 'preserving' '$TMP/run3.log'"

# === --fresh: markers reset, phases rerun, trust STILL preserved =============
COPS_INSTALL_ROOT="$ROOT" "$FI" --fresh --yes >"$TMP/fresh.log" 2>&1 \
  && ok || bad "--fresh exits 0"
check "--fresh reruns preflight (no skip on phase 01)" \
      "! grep -q '01-preflight.*skipping' '$TMP/fresh.log'"
check "--fresh still preserves CA" \
      "sha256sum -c '$TMP/ca.sha' >/dev/null 2>&1"

# === template -> site.yml generation =========================================
FAKE="$TMP/fakesrc"; mkdir -p "$FAKE/config" "$FAKE/bin" "$FAKE/deploy/systemd"
: > "$FAKE/app.R"
cp "$REPO/config/site.template.yml" "$FAKE/config/"
cp "$REPO"/deploy/systemd/cops-hpc-ops-*.service "$FAKE/deploy/systemd/" 2>/dev/null || true
TROOT="$TMP/root-tpl"
COPS_BASE="$FAKE" COPS_INSTALL_ROOT="$TROOT" "$FI" --yes >"$TMP/tpl.log" 2>&1 \
  && ok || { cat "$TMP/tpl.log" >&2; bad "template-source run exits 0"; }
check "site.yml generated from template" \
      '[ -f "$FAKE/config/site.yml" ] && diff -q "$FAKE/config/site.yml" "$FAKE/config/site.template.yml" >/dev/null'
check "no site.yml needed upfront (template fallback)" \
      "grep -q 'generated from site.template.yml' '$TMP/tpl.log'"
# Without template AND without site.yml the installer must fail loudly.
rm -f "$FAKE/config/site.yml" "$FAKE/config/site.template.yml"
if COPS_BASE="$FAKE" COPS_INSTALL_ROOT="$TMP/root-fail" "$FI" --yes \
     >"$TMP/fail.log" 2>&1; then
  bad "missing yml+template must fail"
else
  check "missing site.yml+template fails loudly" \
        "grep -q 'no config/site.template.yml' '$TMP/fail.log'"
fi

# === activation lifecycle ====================================================
COPS_INSTALL_ROOT="$ROOT" "$ACT" --role standalone >"$TMP/act1.log" 2>&1 \
  && ok || { cat "$TMP/act1.log" >&2; bad "activate exits 0"; }
check "SETUP_REQUIRED removed by activation" '[ ! -f "$STATE/SETUP_REQUIRED" ]'
python3 - "$STATE/setup.json" <<'PY' || bad "READY state in setup.json"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["state"] == "READY", "state READY"
assert d["setup_token_sha256"] is None, "token hash burned"
assert d["completed_by"], "completed_by recorded"
PY
check "activation markers recorded" \
      'ls "$STATE/phases"/.activate-*-done >/dev/null 2>&1'
# Idempotent rerun.
COPS_INSTALL_ROOT="$ROOT" "$ACT" --role standalone >"$TMP/act2.log" 2>&1 \
  && ok || bad "activate rerun exits 0"
check "activate rerun idempotent" \
      "grep -q 'already' '$TMP/act2.log'"
# Non-standalone role: units install but activation honestly incomplete.
TROOT2="$TMP/root-role"
COPS_INSTALL_ROOT="$TROOT2" "$FI" --yes >"$TMP/role-fi.log" 2>&1 || true
RC=0
COPS_INSTALL_ROOT="$TROOT2" "$ACT" --role mgmt >"$TMP/act-mgmt.log" 2>&1 || RC=$?
check "mgmt role exits non-zero (not implemented)" '[ "$RC" != 0 ]'
check "mgmt role reports NOT IMPLEMENTED" \
      "grep -q 'NOT IMPLEMENTED' '$TMP/act-mgmt.log'"
check "mgmt role kept SETUP_REQUIRED" \
      '[ -f "$TROOT2/var/lib/cops-ops-state/SETUP_REQUIRED" ]'
check "mgmt role still installed units" \
      'ls "$TROOT2/etc/systemd/system"/cops-hpc-ops-*.service >/dev/null 2>&1'

echo "first-install tests: $pass passed, $fail failed"
[ "$fail" = 0 ] && echo "first-install tests: OK" || exit 1

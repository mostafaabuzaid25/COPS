#!/usr/bin/env bash
# =============================================================================
# tests/test-installer-freeipmi.sh — freeipmi block contract in the agent
# installer (packaging/agent-repo/install.sh).
#
# The block runs under `set -u` inside MODE=one_command BEFORE the bootstrap
# session exports PIP_INDEX_URL and before /etc/cops-agent/repo.key exists.
# Regression: `bash: line 623: PIP_INDEX_URL: unbound variable` killed every
# fresh install (seen live on compt360, 2026-12).
#
# Contract under test:
#   1. fresh node (no repo.key, no index env): no unbound-variable crash, pip
#      is NEVER invoked without a keyed edge index (never PyPI), and the
#      os-package fallback still installs the toolset.
#   2. enrolled re-run (repo.key + ca.crt, no index env): the keyed edge
#      index + CA bundle are reconstructed and the pip wheel path is used.
#   3. tooling already on PATH: "already present" — no pip/os package work.
#   4. index env already exported (no repo.key): wheel path honors it.
#
# Fixture-only: the real block is extracted from install.sh and sed-rewritten
# onto temp paths (/etc/cops-agent, /usr/local/sbin); `command -v` and the
# venv python are stubs.  Exit 0 = PASS.  Prints "installer freeipmi tests: OK".
# =============================================================================
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL="$REPO/packaging/agent-repo/install.sh"
TMP="$(mktemp -d /tmp/cops-freeipmi-inst.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); echo "FAIL: $*" >&2; }
check(){ if eval "$2"; then ok; else bad "$1"; fi; }

# Extract the real shipped block: marker comment through the state log line.
BLOCK="$TMP/block.sh"
awk '/# --- freeipmi toolset/,/^log "freeipmi:/' "$INSTALL" > "$BLOCK"
check "freeipmi block extracted from install.sh" '[ -s "$BLOCK" ]'
check "extracted block is balanced shell" 'bash -n "$BLOCK"'

# Build one runnable scenario.  Generation-time knobs: ETC_KEY (repo.key
# content), ETC_CA (stage ca.crt), HAVE_DNF.  Runtime knobs (env at exec):
# HAVE_IPMI, PIP_RC, PIP_INDEX_URL.
make_run() {
    local n="$1" etc="$TMP/etc.$1" sbin="$TMP/sbin.$1" bin="$TMP/bin.$1"
    mkdir -p "$etc" "$sbin" "$bin/venv"
    [ -n "${ETC_KEY:-}" ] && printf '%s\n' "$ETC_KEY" > "$etc/repo.key"
    [ -n "${ETC_CA:-}" ]  && printf 'stub ca\n' > "$etc/ca.crt"
    # venv python: records the pip env the block would hand pip, honors PIP_RC.
    cat > "$bin/venv/python" <<'PY'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "${PIP_INDEX_URL:-}" "${PIP_CERT:-}" \
    "${REQUESTS_CA_BUNDLE:-}" >> "$MARKER_PIP"
exit "${PIP_RC:-0}"
PY
    # ipmi-sel in the venv bin dir — the block copies it to sbin on wheel success.
    printf '#!/bin/sh\n' > "$bin/venv/ipmi-sel"
    chmod +x "$bin/venv/python" "$bin/venv/ipmi-sel"
    if [ -n "${HAVE_DNF:-}" ]; then
        printf '#!/usr/bin/env bash\necho run >> "$MARKER_OS"\nexit 0\n' > "$bin/dnf"
        chmod +x "$bin/dnf"
    fi
    sed -e "s|/etc/cops-agent|$etc|g" -e "s|/usr/local/sbin|$sbin|g" \
        "$BLOCK" > "$TMP/block.$n.sh"
    cat > "$TMP/run.$n.sh" <<EOF
#!/usr/bin/env bash
set -u
export PATH="$bin:\$PATH"
export MARKER_PIP="$TMP/pip.$n" MARKER_OS="$TMP/os.$n"
log() { echo "[cops-install] \$*"; }
VPY="$bin/venv/python"
command() {
    if [ "\$1" = "-v" ]; then
        case "\$2" in
            ipmipower|ipmi-power)
                [ "\${HAVE_IPMI:-0}" = 1 ] && { echo "/sbin/\$2"; return 0; } || return 1 ;;
            ipmi-sel)
                [ -x "$sbin/ipmi-sel" ] && { echo "$sbin/ipmi-sel"; return 0; } || return 1 ;;
            *) builtin command -v "\$2" ;;
        esac
    fi
    builtin command "\$@"
}
EOF
    cat "$TMP/block.$n.sh" >> "$TMP/run.$n.sh"
}

# === scenario 1: fresh node — the compt360 crash ==============================
ETC_KEY="" ETC_CA="" HAVE_DNF=1 make_run fresh
OUT="$(HAVE_IPMI=0 PIP_RC=0 bash -u "$TMP/run.fresh.sh" 2>&1)" && RC=0 || RC=$?
check "fresh node: block exits 0 under set -u" '[ "$RC" = 0 ]'
check "fresh node: no unbound-variable crash" \
      '! grep -q "unbound variable" <<<"$OUT"'
check "fresh node: pip never runs without a keyed index (never PyPI)" \
      '[ ! -f "$TMP/pip.fresh" ]'
check "fresh node: os-package fallback installs" \
      'grep -q "freeipmi: os-package dnf" <<<"$OUT" && [ -f "$TMP/os.fresh" ]'

# === scenario 2: enrolled re-run — repo.key reconstruction ====================
ETC_KEY="edgeKEYabc" ETC_CA=1 HAVE_DNF=1 make_run enrolled
OUT="$(HAVE_IPMI=0 PIP_RC=0 bash -u "$TMP/run.enrolled.sh" 2>&1)" && RC=0 || RC=$?
check "enrolled node: block exits 0 under set -u" '[ "$RC" = 0 ]'
check "enrolled node: no unbound-variable crash" \
      '! grep -q "unbound variable" <<<"$OUT"'
check "enrolled node: pip wheel path used" \
      'grep -q "freeipmi: pip wheel freeipmi-tools" <<<"$OUT"'
check "enrolled node: index reconstructed from repo.key" \
      'grep -q "^https://cops:edgeKEYabc@cops-mgmt:3836/pypi/simple|$TMP/etc.enrolled/ca.crt|$TMP/etc.enrolled/ca.crt$" "$TMP/pip.enrolled"'
check "enrolled node: wheel binaries staged to sbin" \
      '[ -x "$TMP/sbin.enrolled/ipmi-sel" ]'

# === scenario 3: tooling already on PATH ======================================
ETC_KEY="" ETC_CA="" HAVE_DNF=1 make_run present
OUT="$(HAVE_IPMI=1 bash -u "$TMP/run.present.sh" 2>&1)" && RC=0 || RC=$?
check "already-present: exits 0" '[ "$RC" = 0 ]'
check "already-present: reported, no package work" \
      'grep -q "freeipmi: already present" <<<"$OUT" && [ ! -f "$TMP/pip.present" ] && [ ! -f "$TMP/os.present" ]'

# === scenario 4b: enrolled re-run on a DNS-less node — PIN_IP branch =========
# compt254 (2026-12): cops-mgmt unresolvable, installer fetched via edge IP —
# the reconstruction must ride PIN_IP, not a name pip cannot resolve.
ETC_KEY="edgeKEYabc" ETC_CA=1 HAVE_DNF=1 make_run dnsless
OUT="$(HAVE_IPMI=0 PIP_RC=0 PIN_IP=10.9.9.9 bash -u "$TMP/run.dnsless.sh" 2>&1)" && RC=0 || RC=$?
check "dnsless re-run: pip wheel path used" \
      'grep -q "freeipmi: pip wheel freeipmi-tools" <<<"$OUT"'
check "dnsless re-run: index rides the proven edge IP, never the dead name" \
      'grep -q "^https://cops:edgeKEYabc@10\.9\.9\.9:3836/pypi/simple|" "$TMP/pip.dnsless"'

# === scenario 4: index env already exported, no repo.key ======================
ETC_KEY="" ETC_CA="" HAVE_DNF=1 make_run preset
OUT="$(PIP_INDEX_URL="https://cops:preSet@edge:3836/pypi/simple" \
       bash -u "$TMP/run.preset.sh" 2>&1)" && RC=0 || RC=$?
check "preset index: wheel path used with given index" \
      'grep -q "freeipmi: pip wheel freeipmi-tools" <<<"$OUT" && grep -q "^https://cops:preSet@edge:3836/pypi/simple||$" "$TMP/pip.preset"'

# === static contracts =========================================================
# pip ignores REQUESTS_CA_BUNDLE (requests-lib var) — every CA export site
# must ALSO export PIP_CERT, the env pip itself honors (compt360
# CERTIFICATE_VERIFY_FAILED, 2026-12).
check "every CA export site exports PIP_CERT for pip" \
      '[ "$(grep -c "PIP_CERT=/etc/cops-agent/ca.crt" "$INSTALL")" -ge 2 ]'
# The pinned venv-pip wheel is fetched over -k transport — a pinned sha256
# must gate the install or a tampered wheel lands in the venv.
check "venv pip wheel carries a pinned sha256" \
      'grep -q "^_VPIP_SHA=" "$INSTALL"'
check "fetched wheel is sha256-verified before install" \
      'grep -q "sha256sum -c --status" "$INSTALL"'

echo "installer freeipmi tests: $pass passed, $fail failed"
[ "$fail" = 0 ] && echo "installer freeipmi tests: OK" || exit 1

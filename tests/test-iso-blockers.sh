#!/usr/bin/env bash
# =============================================================================
# tests/test-iso-blockers.sh — appliance release-blocker regression tests.
#
# One static contract per fixed release blocker so none can silently
# regress, plus a live loopback smoke test of the setup TLS terminator.
# Functional install/activate coverage lives in test-first-install.sh.
#
# Fixture-only: reads source, stages into temp dirs; never touches real
# infrastructure.  Exit 0 = PASS.  Prints "iso blocker tests: OK".
# =============================================================================
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cops-iso-blockers.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); echo "FAIL: $*" >&2; }
check(){ if eval "$2"; then ok; else bad "$1"; fi; }

ISO="$REPO/packaging/iso"
FI="$REPO/bin/cops-first-install"
IB="$REPO/bin/cops-iso-build"

# --- B1: site.template.yml exists, sanitized, used by first-install ---------
check "site template exists"            '[ -f "$REPO/config/site.template.yml" ]'
python3 - "$REPO/config/site.template.yml" <<'PY' || bad "template parse/sanitization"
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
assert isinstance(doc, dict) and doc, "template parses to a map"
# Active (uncommented) content must be site-agnostic — comments may
# document real provider ids (e.g. cwru_ldap) and example values.
raw = "\n".join(line.split("#", 1)[0]
                for line in open(sys.argv[1]).read().splitlines())
for site in ("case.edu", "cwru", "192.168.", "login.case.edu",
             "ldap.case.edu", "markov", "pioneer", "ollama", "11434"):
    assert site not in raw, f"site-specific value in template: {site}"
assert doc.get("racks_file"), "racks_file present"
PY
check "first-install generates site.yml from template" \
      "grep -q 'site.template.yml' '$FI'"
check "first-install fails when neither yml exists" \
      "grep -q 'no config/site.template.yml to generate from' '$FI'"

# --- B2: kickstart %post --nochroot (media visibility) -----------------------
check "ks.cfg %post uses --nochroot" \
      "grep -qiE '^%post.*--nochroot' '$ISO/ks.cfg'"
check "ks.cfg has no chrooted %post" \
      "! grep -qiE '^%post[[:space:]]*$|^%post --log' '$ISO/ks.cfg'"
check "ks.cfg %post fails loudly" \
      "grep -q -- '--erroronfail' '$ISO/ks.cfg'"
check "ks.cfg passes target root to post-install" \
      "grep -q 'post-install.sh /mnt/sysroot' '$ISO/ks.cfg'"
check "post-install runs from media repo dir" \
      "grep -q '/run/install/repo' '$ISO/ks.cfg'"

# --- B3: required dependency failures are fatal ------------------------------
check "no --nodeps on rpm in post-install" \
      "! grep -E 'rpm +.*--no-?deps' '$ISO/post-install.sh'"
check "bundled rpm failure is fatal" \
      "grep -q 'die \"bundled rpm install failed' '$ISO/post-install.sh'"
check "dependency failure is fatal" \
      "grep -q 'die \"runtime dependencies missing' '$ISO/post-install.sh'"
check "no WARN-degraded required steps in post-install" \
      "! grep -q 'WARN' '$ISO/post-install.sh'"

# --- B4: credential hygiene ---------------------------------------------------
# The /dev/console print legitimately shows $PW; the /etc/issue write
# block must never contain it — extract just that block and scan it.
check "no password persisted to /etc/issue" \
      "! awk '/etc.issue carries/,/etc.issue.$/' '$ISO/post-install.sh' | grep -qE 'password|\\\$PW'"
check "issue carries URL not credentials" \
      "grep -q 'https://<this-host>/' '$ISO/post-install.sh'"
check "password printed to /dev/console (transient)" \
      "grep -q '/dev/console' '$ISO/post-install.sh'"
check "credential staged 0600 for one-time first-boot print" \
      "grep -q '.setup-console-credentials' '$ISO/post-install.sh'"
check "chpasswd failure is fatal" \
      "grep -q 'die \"setting cops-setup password failed\"' '$ISO/post-install.sh'"
check "first-boot deletes credential file after printing" \
      "grep -q 'rm -f \"\$CRED_FILE\"' '$ISO/cops-first-boot.sh'"
check "first-boot prints creds to /dev/console once (marked)" \
      "grep -q 'console-credential-printed' '$ISO/cops-first-boot.sh'"

# --- B5: setup listener loopback + TLS terminator -----------------------------
check "setup Shiny bound to 127.0.0.1" \
      "grep -q 'host=\"127.0.0.1\"' '$ISO/cops-first-boot.sh'"
check "setup Shiny never bound to 0.0.0.0" \
      "! grep -q 'host=\"0.0.0.0\"' '$ISO/cops-first-boot.sh'"
check "cops-setup-tls exists + executable" '[ -x "$REPO/bin/cops-setup-tls" ]'
python3 -m py_compile "$REPO/bin/cops-setup-tls" && ok || bad "cops-setup-tls compiles"
check "cops-setup-tls proxies to loopback backend" \
      "grep -q '127.0.0.1' '$REPO/bin/cops-setup-tls'"
check "tls unit staged + gated on SETUP_REQUIRED" \
      "grep -q 'ConditionPathExists=/var/lib/cops-ops-state/SETUP_REQUIRED' '$ISO/cops-setup-tls.service'"
check "post-install enables both setup units" \
      "grep -q 'cops-setup-tls.service' '$ISO/post-install.sh' && grep -q 'cops-first-boot.service' '$ISO/post-install.sh'"
check "mgmt CA leaf issued by first-install" \
      "grep -q 'setup_tls_leaf' '$FI' && grep -q 'setup-tls' '$FI'"

# --- B6: resumability + trust preservation ------------------------------------
check "phase markers under STATE_DIR/phases" \
      "grep -q 'PHASES_DIR=.*phases' '$FI'"
check "phase_done + run_phase implemented" \
      "grep -q 'phase_done()' '$FI' && grep -q 'run_phase()' '$FI'"
check "--fresh flag exists" \
      "grep -q -- '--fresh)' '$FI'"
check "existing agent CA preserved (never regenerate/refuse)" \
      "grep -q 'preserving' '$FI' && ! grep -q 'refusing to overwrite trust material' '$FI'"
check "--skip-services still installs units (split semantics)" \
      "awk '/p11_systemd_units/,/^}/' '$FI' | grep -q 'cp \"\$u\" \"\$SYSTEMD/\"'"

# --- B7: setup token hygiene ---------------------------------------------------
check "first-install token emitted via /dev/console" \
      "grep -q '/dev/console' '$FI'"
check "first-install token on stdout only for tty" \
      "grep -q '\[ -t 1 \]' '$FI'"
check "token written only to /dev/console+stdout (no file redirect)" \
      "! grep -nE 'SETUP_TOKEN.*(>|\| *tee)' '$FI' | grep -v '/dev/console' >/dev/null"
check "first-boot filters cst-* out of the log" \
      "grep -q 's/cst-' '$ISO/cops-first-boot.sh'"

# --- B8: setup.json lifecycle schema -------------------------------------------
check "setup.json written with version 1 schema" \
      "grep -q '\"version\": 1' '$FI' && grep -q '\"state\": \"UNCONFIGURED\"' '$FI'"
check "token hash + expiry + attempts in schema" \
      "grep -q 'setup_token_sha256' '$FI' && grep -q 'token_expires_at' '$FI' && grep -q 'token_attempts' '$FI'"
check "SETUP_REQUIRED derived from state" \
      "grep -q 'SETUP_REQUIRED' '$FI'"

# --- B9/10/11: build provenance + payload hygiene ------------------------------
check "dirty detects untracked files (git status --porcelain)" \
      "grep -q 'status --porcelain' '$IB'"
check "untracked list recorded in manifest" \
      "grep -q 'untracked_files' '$IB'"
check "--clean installer files from staged payload (not live tree)" \
      "grep -q 'STAGED_ISO_DIR=.*PAYLOAD_SRC' '$IB' && grep -q 'cp -a \"\$STAGED_ISO_DIR' '$IB'"
check "allowlist staging implemented" \
      "grep -q 'ALLOW_TOP=' '$IB' && grep -q 'ALLOW_CONFIG=' '$IB'"
check "secrets scan fails the build" \
      "grep -q 'secrets scan failed' '$IB' && grep -q 'PRIVATE KEY' '$IB'"
check "banned live-data files asserted" \
      "grep -q 'config/site.yml' '$IB' && grep -q 'racks.csv' '$IB'"

# --- B12/13: sums + remaster ---------------------------------------------------
check "SHA256SUMS written via sums_write for delivered files" \
      "grep -q 'sums_write()' '$IB' && grep -q 'SHA256SUMS covers exactly the delivered artifacts' '$IB'"
check "mkksiso preferred over xorrisofs" \
      "grep -q 'remastering with mkksiso' '$IB' && grep -q 'lorax (mkksiso, preferred)' '$IB'"
check "--base-sha256 verify flag implemented" \
      "grep -q -- '--base-sha256' '$IB' && grep -q 'base ISO sha256 mismatch' '$IB'"
check "base boot config verified before flag build" \
      "grep -q 'isolinux.bin missing from base' '$IB'"

# --- B14: kickstart packages + firewall ----------------------------------------
for pkg in iproute sudo firewalld shadow-utils openssl sqlite python3; do
  check "ks.cfg installs $pkg" "grep -qE '^$pkg' '$ISO/ks.cfg'"
done
check "firewall opens https (setup TLS)" \
      "grep -q 'service=https' '$ISO/ks.cfg'"
check "firewall keeps ssh" \
      "grep -q 'service=ssh' '$ISO/ks.cfg'"

# --- B14b: dependency manifest + bundle coverage ------------------------------
# deps.txt is the single source of truth: dvd: packages must all appear in
# ks.cfg %packages; rpm:/rlib: groups are covered by cops-iso-deps bundles.
DEPS="$ISO/deps.txt"
check "deps.txt manifest exists" '[ -f "$DEPS" ]'
dep_items() {  # $1 group -> item list
  awk -v grp="$1" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    { sub(/#.*/, ""); gsub(/\\/, "")
      if ($1 ~ /^(dvd|rpm|rlib):$/) { g = substr($1,1,length($1)-1); $1="" }
      if (g == grp) for (i=1;i<=NF;i++) print $i }' "$DEPS"
}
check "deps.txt declares all three groups" \
      '[ -n "$(dep_items dvd)" ] && [ -n "$(dep_items rpm)" ] && [ -n "$(dep_items rlib)" ]'
while IFS= read -r p; do
  [ -n "$p" ] && check "ks.cfg installs dvd dep $p" "grep -qE '^$p([[:space:]]|$)' '$ISO/ks.cfg'"
done < <(dep_items dvd)
check "EPEL R-core NOT in %packages (would break DVD install)" \
      "! grep -qE '^R-core([[:space:]]|$)' '$ISO/ks.cfg'"
check "freeipmi NOT in %packages (EPEL — goes via cops-rpms)" \
      "! grep -qE '^freeipmi([[:space:]]|$)' '$ISO/ks.cfg'"

# post-install must handle the vendored library + run a real preflight.
PI="$ISO/post-install.sh"
check "post-install untars r-library.tar.gz" \
      "grep -q 'r-library.tar.gz' '$PI' && grep -q 'usr/lib64/R' '$PI'"
check "post-install reads deps.txt from media" \
      "grep -q 'deps.txt' '$PI'"
check "post-install verifies required binaries" \
      "grep -q 'REQ_BINS' '$PI' && grep -q 'missing_bins' '$PI'"
check "post-install verifies required R packages" \
      "grep -q 'REQ_RLIBS' '$PI' && grep -q 'installed.packages' '$PI'"
check "post-install dies naming missing deps" \
      "grep -q 'runtime dependencies missing' '$PI'"
check "post-install verifies novnc dir" \
      "grep -q 'usr/share/novnc' '$PI'"
# Bundle/target release integrity: the rpm closure is releasever-specific
# — it must be derived from the installed sysroot and cross-checked
# against the bundle stamp, never a hardcoded default.
check "post-install derives releasever from target os-release" \
      "grep -q 'etc/os-release' '$PI'"
check "post-install reads the bundle .releasever stamp" \
      "grep -q 'cops-rpms/.releasever' '$PI'"
check "bundle/target release mismatch is fatal" \
      "grep -q 'bin/cops-iso-deps --releasever' '$PI'"
check "no silent releasever default remains" \
      "! grep -q 'COPS_OS_RELEASE:-8' '$PI'"
check "iso-build warns on bundle/media release mismatch" \
      "grep -q 'rebuild with .bin/cops-iso-deps --releasever 9' '$IB'"
for bin in ipmi-sensors ipmi-sel ipmipower ipmiconsole websockify snmpget git jq tmux; do
  check "post-install preflight covers $bin" "grep -q '$bin' '$PI'"
done

# cops-iso-deps: populate + check the bundle.
ID="$REPO/bin/cops-iso-deps"
check "cops-iso-deps exists + executable" '[ -x "$ID" ]'
bash -n "$ID" && ok || bad "cops-iso-deps syntax"
check "iso-deps --check fails loudly on empty bundle" \
      'F="$TMP/iso-empty"; mkdir -p "$F"; cp "$DEPS" "$F/deps.txt";
       ! "$ID" --dir "$F" --check >/dev/null 2>&1'
check "iso-deps --check reports which entries are missing" \
      'F="$TMP/iso-empty"; { "$ID" --dir "$F" --check || true; } 2>&1 | grep -q "MISSING rpm:"'
check "iso-deps --check passes on complete fabricated bundle" \
      'F="$TMP/iso-full"; mkdir -p "$F/rpms"; cp "$DEPS" "$F/deps.txt";
       for p in $(dep_items rpm); do : > "$F/rpms/$p-1.0-1.x86_64.rpm"; done;
       mkdir -p "$F/stage/library"; for p in $(dep_items rlib); do mkdir -p "$F/stage/library/$p"; done;
       tar -C "$F/stage" -czf "$F/r-library.tar.gz" library;
       "$ID" --dir "$F" --check >/dev/null 2>&1'
check "iso-deps --dry-run touches nothing" \
      'F="$TMP/iso-dry"; mkdir -p "$F"; cp "$DEPS" "$F/deps.txt";
       "$ID" --dir "$F" --dry-run --all >/dev/null 2>&1;
       [ ! -f "$F/r-library.tar.gz" ] && [ ! -d "$F/rpms" ]'
check "iso-build injects r-library.tar.gz into media root" \
      "grep -q 'r-library.tar.gz' '$IB' && grep -q 'ROOTFS/r-library' '$IB'"
check "r-library + rpms are gitignored build inputs" \
      "grep -q 'packaging/iso/rpms' '$REPO/.gitignore' && grep -q 'r-library.tar.gz' '$REPO/.gitignore'"

# --- B15: cops-setup-activate contract -----------------------------------------
check "cops-setup-activate exists + executable" '[ -x "$REPO/bin/cops-setup-activate" ]'
bash -n "$REPO/bin/cops-setup-activate" && ok || bad "cops-setup-activate syntax"
check "activate is phase-marked" \
      "grep -q '.activate-' '$REPO/bin/cops-setup-activate'"
check "activate marks setup.json READY + burns token" \
      "grep -qE 'state.{0,5}=.{0,5}READY' '$REPO/bin/cops-setup-activate' && grep -q 'setup_token_sha256.*None' '$REPO/bin/cops-setup-activate'"
check "activate removes SETUP_REQUIRED" \
      "grep -q 'rm -f \"\$SETUP_FLAG\"' '$REPO/bin/cops-setup-activate'"
check "non-standalone roles report NOT IMPLEMENTED" \
      "grep -q 'NOT IMPLEMENTED' '$REPO/bin/cops-setup-activate'"
check "activate installs all deploy/systemd units" \
      "grep -q 'deploy/systemd/cops-hpc-ops' '$REPO/bin/cops-setup-activate'"
check "activate verifies is-active" \
      "grep -q 'is-active --quiet' '$REPO/bin/cops-setup-activate'"

# --- cops-setup-tls loopback smoke ---------------------------------------------
# Real TLS termination proof: a plaintext HTTP backend behind the
# terminator must be reachable only via https:// through the proxy.
SMOKE="$TMP/tls"; mkdir -p "$SMOKE"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$SMOKE/key.pem" \
  -out "$SMOKE/cert.pem" -days 1 -subj "/CN=smoke-test" 2>/dev/null
BPORT=$((24000 + RANDOM % 9000)); TPORT=$((BPORT + 1))
python3 - "$BPORT" >"$SMOKE/backend.log" 2>&1 <<'PY' &
import http.server, socketserver, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"cops-tls-smoke-ok"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
BPID=$!
COPS_SETUP_TLS_LISTEN=127.0.0.1 COPS_SETUP_TLS_PORT=$TPORT \
  COPS_SETUP_TLS_BACKEND_HOST=127.0.0.1 COPS_SETUP_TLS_BACKEND_PORT=$BPORT \
  COPS_SETUP_TLS_CERT="$SMOKE/cert.pem" COPS_SETUP_TLS_KEY="$SMOKE/key.pem" \
  python3 "$REPO/bin/cops-setup-tls" >"$SMOKE/tls.log" 2>&1 &
TPID=$!
sleep 1.5
HTTPS_OUT="$(curl -sk --max-time 5 "https://127.0.0.1:$TPORT/" || echo CURL-FAIL)"
# Plain http on the TLS port must NOT answer (it's a TLS listener).
PLAIN_OUT="$(curl -s --max-time 3 "http://127.0.0.1:$TPORT/" 2>/dev/null || echo DENIED)"
kill "$BPID" "$TPID" 2>/dev/null || true
wait "$BPID" "$TPID" 2>/dev/null || true
check "TLS terminator proxies https to backend" '[ "$HTTPS_OUT" = "cops-tls-smoke-ok" ]'
check "TLS port rejects plaintext http"        '[ "$PLAIN_OUT" != "cops-tls-smoke-ok" ]'
check "terminator logged startup" \
      "grep -q 'https://127.0.0.1' '$SMOKE/tls.log'"
check "terminator fails closed without certs" \
      "! COPS_SETUP_TLS_CERT=/nonexistent COPS_SETUP_TLS_KEY=/nonexistent \
         python3 '$REPO/bin/cops-setup-tls' 2>/dev/null"

echo "iso blocker tests: $pass passed, $fail failed"
[ "$fail" = 0 ] && echo "iso blocker tests: OK" || exit 1

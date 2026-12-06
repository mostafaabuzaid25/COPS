#!/bin/bash
# Fresh-node end-to-end validation — runs the REAL install.sh, the REAL
# cops-agent/cops-updater Python code, real TLS, and real systemd-style
# service launches inside a user+mount+net namespace, so /etc/cops-agent,
# /var/lib/*, /etc/systemd/system and /usr/local/bin are all sandboxed to
# a tempdir and ports 3835/3836/3837 never touch the host network.
#
# Proves the clean-slate lifecycle:
#   CA trust -> pip install (stubbed index) -> enroll (real CSR signed by
#   a real test CA on a real TLS edge) -> units written -> services
#   LAUNCHED FOR REAL -> running-version verified through each service's
#   own API.
#
# Requires: unshare (user+net ns), bwrap, openssl, python3.  Skips with
# exit 77 when the sandbox is unavailable.

set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d /tmp/cops-fresh-e2e.XXXXXX)
E2E_KEEP=${E2E_KEEP:-}
cleanup() {
    # services were setsid'd inside the sandbox — kill by process group;
    # without a pid namespace they outlive each inner run otherwise.
    for p in "$T"/svc/*.pid; do
        [ -f "$p" ] && kill -- "-$(cat "$p")" 2>/dev/null
    done
    [ -n "$E2E_KEEP" ] || rm -rf "$T"
}
trap cleanup EXIT

for c in unshare bwrap openssl; do
    command -v "$c" >/dev/null 2>&1 || { echo "SKIP: no $c"; exit 77; }
done
unshare -rmn sh -c 'true' 2>/dev/null || { echo "SKIP: no userns"; exit 77; }

VER=1.1.0.dev16
VER2=1.1.0.dev17
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
# Kill sandbox-launched services (by pgid) and reset stub state between
# scenarios — each run_sandbox is a fresh mount+net namespace but the
# service processes and the $T/svc bookkeeping persist on the host.
stop_svcs() {
    for p in "$T"/svc/*.pid; do
        [ -f "$p" ] && kill -- "-$(cat "$p")" 2>/dev/null
    done
    rm -f "$T"/svc/*.pid "$T"/svc/*.active "$T"/svc/*.enabled 2>/dev/null
    sleep 0.3
}
reset_node() {  # back to a truly clean slate
    stop_svcs
    rm -rf "$T/etc-cops" "$T/var-cops" "$T/var-updater" "$T/systemd"/* \
           "$T/lbin"/* "$T/pylib"/* "$T/venv"
    mkdir -p "$T/etc-cops" "$T/var-cops" "$T/var-updater"
}

mkdir -p "$T"/{pki,stubs,lbin,pylib,systemd,etc-cops,var-cops,var-updater,logs,svc,edge}

# ---------------------------------------------------------------- PKI ---
cd "$T/pki"
openssl genrsa -out agent-ca.key 2048 2>/dev/null
openssl req -x509 -new -key agent-ca.key -subj "/CN=COPS Agent CA" \
    -out agent-ca.crt -days 1 2>/dev/null
openssl genrsa -out mgmt-ca.key 2048 2>/dev/null
openssl req -x509 -new -key mgmt-ca.key -subj "/CN=COPS Management CA" \
    -out mgmt-ca.crt -days 1 2>/dev/null
# edge server cert — CN=edge.test, SAN DNS:edge.test + IP:127.0.0.1,
# signed by the agent CA (nodes verify it against ca.crt).
openssl req -new -newkey rsa:2048 -nodes -keyout edge.key -out edge.csr \
    -subj "/CN=edge.test" 2>/dev/null
printf 'subjectAltName=DNS:edge.test,IP:127.0.0.1\n' > edge.ext
openssl x509 -req -in edge.csr -CA agent-ca.crt -CAkey agent-ca.key \
    -CAcreateserial -out edge.crt -days 1 -extfile edge.ext 2>/dev/null
# a WRONG CA for negative tests
openssl req -x509 -new -newkey rsa:2048 -nodes -keyout wrong.key \
    -subj "/CN=Wrong CA" -out wrong-ca.crt -days 1 2>/dev/null
cd "$REPO"

# Publish the REAL installer artifact into a scratch repo — the same
# stamped bytes cops-api serves.  This is the exact surface that once
# went stale in production; the e2e must exercise the published copy,
# never the raw source.
python3 "$REPO/bin/cops-repo-publish" --installer-only \
    --dir "$T/repo" >/dev/null \
    || { echo "SKIP: installer publish failed"; exit 77; }
INSTALL="$T/repo/files/install.sh"
grep -q 'COPS_INSTALLER_SHA256="[0-9a-f]\{64\}"' "$INSTALL" \
    || { echo "FAIL: published installer lacks build stamp"; exit 1; }

# --------------------------------------------------------- fake edge ---
cat > "$T/fake_edge.py" <<PYEOF
import http.server, json, os, re, socket, socketserver, ssl, subprocess, sys, tempfile

D = os.environ["E2E_T"]
PKI = os.path.join(D, "pki")
BS_FILE = os.path.join(D, "bootstrap_state.json")
BS_TOKEN = "bst-E2ETOKEN"
BS_JOB = "inst-e2e1"
VER = os.environ.get("E2E_VER", "")
# Serve the PUBLISHED installer artifact — the same bytes the real edge
# serves (build stamp included), never the raw repo source.
INSTALL_SRC = os.environ["E2E_INSTALL_SRC"]

def bs_state():
    try:
        return json.load(open(BS_FILE))
    except Exception:
        return {"claimed": False, "consumed": False, "stages": []}

def bs_save(s):
    open(BS_FILE, "w").write(json.dumps(s))

def edge_pin():
    spki = subprocess.check_output(
        ["openssl", "x509", "-in", os.path.join(PKI, "edge.crt"),
         "-noout", "-pubkey"])
    der = subprocess.check_output(
        ["openssl", "pkey", "-pubin", "-outform", "DER"], input=spki)
    import base64, hashlib
    return "sha256//" + base64.b64encode(hashlib.sha256(der).digest()).decode()

def ca_fp():
    out = subprocess.check_output(
        ["openssl", "x509", "-in", os.path.join(PKI, "agent-ca.crt"),
         "-noout", "-fingerprint", "-sha256"], universal_newlines=True)
    return out.split("=", 1)[-1].strip().replace(":", "").lower()

def ca_b64():
    import base64
    return base64.b64encode(
        open(os.path.join(PKI, "agent-ca.crt"), "rb").read()).decode()

# The production edge sniff TLS-vs-plaintext per connection and answers
# ONLY the bootstrap surface on plaintext.  Mirror that here: public
# bootstrap GETs + POST /api/v1/bootstrap/begin pass; every other
# plaintext route is a route-shaped 404 so a test can prove the
# installer really switched to HTTPS before credentials moved.
PUBLIC_GETS = ("/api/v1/agents/ca", "/ca.crt", "/api/v1/agents/mgmt-ca",
               "/cops-agent.sh", "/install.sh")

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _tls(self):
        return isinstance(self.request, ssl.SSLSocket)
    def _j(self, payload, status=200):
        b = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        p = self.path.split("?")[0]
        if not self._tls() and not (
                p in PUBLIC_GETS or
                re.match(r"^/cops-agent\.sh/bst-[A-Za-z0-9]{8,64}$", p)):
            self._j({"ok": False, "error": {"message":
                "agent-edge: route not served"}}, 404); return
        if p == "/cops-agent.sh" or p.startswith("/cops-agent.sh/"):
            # Same substitution contract as the real edge — embeds the
            # bst token (path), CA fingerprint, CA PEM (base64), SPKI pin.
            token = ""
            m = re.match(r"^/cops-agent\.sh/(bst-[A-Za-z0-9]{8,64})$", p)
            if m:
                token = m.group(1)
            body = open(INSTALL_SRC, "r", encoding="utf-8").read()
            # Same contract as the real edge: __DEFAULT_SERVER__ is the
            # scheme+host the client actually fetched from (http when the
            # bootstrap GET rode plaintext).
            scheme = "https" if self._tls() else "http"
            body = body.replace("__DEFAULT_SERVER__",
                                "%s://%s" % (scheme,
                                    self.headers.get("Host",
                                                     "edge.test:3836")))
            body = body.replace("__COPS_MGMT__", "edge.test")
            body = body.replace("__COPS_MGMT_DOMAIN__", "")
            body = body.replace("__COPS_MGMT_IP__", "127.0.0.1")
            body = body.replace("__COPS_BOOTSTRAP__", token)
            body = body.replace("__COPS_CA_FP__", ca_fp())
            body = body.replace("__COPS_CA_B64__", ca_b64())
            body = body.replace("__COPS_EDGE_PIN__", edge_pin())
            data = body.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/x-sh")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers(); self.wfile.write(data); return
        if p == "/api/v1/agents/ca":
            pem = open(os.path.join(PKI, "agent-ca.crt"), "rb").read()
            self.send_response(200)
            self.send_header("Content-Type", "application/x-pem-file")
            self.send_header("Content-Length", str(len(pem)))
            self.end_headers(); self.wfile.write(pem); return
        if p == "/api/v1/agents/mgmt-ca":
            pem = open(os.path.join(PKI, "mgmt-ca.crt"), "rb").read()
            self.send_response(200)
            self.send_header("Content-Type", "application/x-pem-file")
            self.send_header("Content-Length", str(len(pem)))
            self.end_headers(); self.wfile.write(pem); return
        self._j({"ok": False, "error": {"message": "nf"}}, 404)
    def do_POST(self):
        p = self.path.split("?")[0]
        n = int(self.headers.get("Content-Length") or "0")
        body = self.rfile.read(n)
        # Plaintext POSTs: bootstrap-begin only — claim/enroll/progress/
        # heartbeats must arrive over the CA-verified channel.
        if not self._tls() and p != "/api/v1/bootstrap/begin":
            self._j({"ok": False, "error": {"message":
                "agent-edge: route not served"}}, 404); return
        if p == "/api/v1/bootstrap/begin":
            # The ONE unauthenticated POST: the management network is the
            # trust boundary; the reply hands back the session token +
            # agent CA + canonical HTTPS edge.  $T/begin_fail injects an
            # HTTP 500 so a scenario can prove the installer fails closed
            # instead of falling through to the legacy credential prompt.
            if os.path.exists(os.path.join(D, "begin_fail")):
                self._j({"ok": False, "error": {
                    "status": "injected_failure",
                    "message": "begin boom"}}, 500); return
            st = bs_state(); st["begun"] = True; bs_save(st)
            self._j({"ok": True, "data": {
                "job_id": BS_JOB, "token": BS_TOKEN,
                "expires_in": 1800, "version": VER, "role": "auto",
                "edge": "https://edge.test:3836",
                "ca_b64": ca_b64(), "ca_fingerprint": ca_fp(),
                "mgmt": {"name": "edge.test", "domain": "",
                         "ip": "127.0.0.1"}}}); return
        if p == "/api/v1/bootstrap/claim":
            tok = (self.headers.get("Authorization") or "") \
                .replace("Bearer ", "")
            st = bs_state()
            if tok != BS_TOKEN:
                self._j({"ok": False, "error": {
                    "status": "invalid_bootstrap_token",
                    "message": "unknown bootstrap token"}}); return
            if st.get("consumed"):
                self._j({"ok": False, "error": {
                    "status": "already_completed",
                    "message": "this bootstrap already completed"},
                    "data": {"agent_id": "agent-e2e-1"}}); return
            if st.get("expired"):
                self._j({"ok": False, "error": {
                    "status": "bootstrap_expired",
                    "message": "expired"}}); return
            st["claimed"] = True
            st["claim_tls"] = isinstance(self.request, ssl.SSLSocket)
            bs_save(st)
            self._j({"ok": True, "data": {
                "job_id": BS_JOB, "repo_key": "repo-E2EKEY",
                "enroll_token": "enr-E2ETOK", "version": VER,
                "role": "auto"}}); return
        m = re.match(r"^/api/v1/bootstrap/([\w.:-]+)/progress$", p)
        if m:
            tok = (self.headers.get("Authorization") or "") \
                .replace("Bearer ", "")
            st = bs_state()
            if tok != BS_TOKEN or m.group(1) != BS_JOB:
                self._j({"ok": False, "error": {
                    "status": "wrong_job", "message": "not this job"}})
                return
            try:
                stage = json.loads(body.decode()).get("stage", "?")
            except Exception:
                stage = "?"
            st["stages"].append(stage); bs_save(st)
            self._j({"ok": True, "data": {"stage": stage}}); return
        if p == "/api/v1/agents/heartbeat":
            try:
                payload = json.loads(body.decode())
            except Exception:
                payload = {}
            if payload.get("certificate_fingerprint") == "sha256:install-probe":
                try:
                    mode = open(os.path.join(D, "enrollment_probe_mode")).read().strip()
                except OSError:
                    mode = "inconclusive"
                if mode == "verified":
                    self._j({"ok": False, "error": {"status": "certificate_mismatch",
                        "message": "reported certificate_fingerprint does not match the TLS peer"}}, 403)
                elif mode == "stale":
                    self._j({"ok": False, "error": {"status": "certificate_unknown",
                        "message": "peer certificate is not enrolled"}}, 403)
                else:
                    self._j({"ok": False, "error": {"status": "temporary_failure",
                        "message": "probe response is inconclusive"}}, 503)
                return
            self._j({"ok": True, "data": {}}); return
        if p != "/api/v1/agents/enroll":
            self._j({"ok": False, "error": {"message": "nf"}}, 404); return
        tok = (self.headers.get("Authorization") or "").replace("Bearer ", "")
        if not tok.startswith("enr-") or "BAD" in tok:
            self._j({"ok": False, "error": {"message": "enrollment refused"}},
                    200); return
        try:
            payload = json.loads(body.decode())
        except ValueError:
            self._j({"ok": False, "error": {"message": "bad json"}}, 400)
            return
        csr = payload.get("csr", "")
        # Sign the CSR with the agent CA — preserving requested SANs
        # (openssl 1.1.1 has no -copy_extensions: extract + re-apply).
        cd = tempfile.mkdtemp(dir=D)
        cp = os.path.join(cd, "in.csr"); op = os.path.join(cd, "out.crt")
        ext = os.path.join(cd, "e.ext")
        open(cp, "w").write(csr)
        txt = subprocess.Popen(["openssl", "req", "-in", cp, "-noout",
                                "-text"], stdout=subprocess.PIPE).communicate()[0]
        txt = txt.decode("utf-8", "replace")
        san = ""
        lines = txt.splitlines()
        for i, ln in enumerate(lines):
            if "Subject Alternative Name" in ln and i + 1 < len(lines):
                san = lines[i + 1].strip()
        # openssl 1.1.1 prints "IP Address:x" in CSR text but -extfile
        # wants "IP:x" — normalize before re-applying.
        san = san.replace("IP Address:", "IP:")
        if san:
            open(ext, "w").write("subjectAltName=" + san + "\n")
            cmd = ["openssl", "x509", "-req", "-in", cp, "-CA",
                   os.path.join(PKI, "agent-ca.crt"), "-CAkey",
                   os.path.join(PKI, "agent-ca.key"), "-CAcreateserial",
                   "-out", op, "-days", "1", "-extfile", ext]
        else:
            cmd = ["openssl", "x509", "-req", "-in", cp, "-CA",
                   os.path.join(PKI, "agent-ca.crt"), "-CAkey",
                   os.path.join(PKI, "agent-ca.key"), "-CAcreateserial",
                   "-out", op, "-days", "1"]
        r = subprocess.call(cmd, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
        if r != 0:
            self._j({"ok": False, "error": {"message": "sign failed"}}, 500)
            return
        cert = open(op).read()
        if tok == "enr-E2ETOK":
            st = bs_state(); st["consumed"] = True; bs_save(st)
        self._j({"ok": True, "data": {
            "certificate": cert,
            "ca_certificate": open(os.path.join(PKI, "agent-ca.crt")).read(),
            "mgmt_ca_certificate":
                open(os.path.join(PKI, "mgmt-ca.crt")).read(),
            "agent_id": "agent-e2e-1",
            "certificate_serial": "s-e2e",
            "profile": payload.get("profile") or "auto"}})

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    # Match the production EdgeServer: accept-queue sized for a fleet
    # burst, sniff/wrap per-connection inside the worker thread.
    request_queue_size = 1024

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(os.path.join(PKI, "edge.crt"),
                    os.path.join(PKI, "edge.key"))
# Serve the CA alongside the leaf exactly like the production edge —
# load_verify_locations feeds CERT_OPTIONAL client-cert verification AND
# OpenSSL chain completion, so clients see a leaf+self-signed-CA chain.
ctx.load_verify_locations(os.path.join(PKI, "agent-ca.crt"))
ctx.verify_mode = ssl.CERT_OPTIONAL

class DualStack(S):
    """One port, both protocols — a TLS ClientHello (0x16) gets the TLS
    wrap; anything else stays plaintext.  Same per-connection sniff the
    production EdgeServer performs — in the worker thread, never in the
    accept loop, so a stalled sender cannot serialize the herd."""
    def finish_request(self, request, client_address):
        try:
            request.settimeout(5)
            first = request.recv(1, socket.MSG_PEEK)
        except OSError:
            try:
                request.close()
            except OSError:
                pass
            return
        if first[:1] == b"\x16":
            try:
                request = ctx.wrap_socket(request, server_side=True)
            except Exception:
                try:
                    request.close()
                except OSError:
                    pass
                return
        request.settimeout(30)
        super().finish_request(request, client_address)

srv = DualStack(("127.0.0.1", 3836), H)
sys.stderr.write("fake edge on :3836 (TLS+plaintext bootstrap)\n")
srv.serve_forever()
PYEOF

# ------------------------------------------------------------- stubs ---
# python3: intercept only `-m pip ...`; everything else delegates to the
# real interpreter.  pip install "installs" dist-info into $PYLIB (which
# is on PYTHONPATH, so importlib.metadata reports it truthfully) and
# writes real console scripts into /usr/local/bin (sandbox-bound).
cat > "$T/stubs/python3" <<PYEOF
#!/bin/sh
PYLIB="$T/pylib"; LBIN="\${COPS_STUB_LBIN:-$T/lbin}"
AVAIL="$VER $VER2"
if [ "\$1" = "-m" ] && [ "\$2" = "venv" ]; then
    # Fabricate a venv: bin/python re-enters THIS stub so -m pip inside
    # the "venv" keeps installing into \$PYLIB and writing console
    # scripts into the venv bin dir (via COPS_STUB_LBIN).
    VD=""; for a in "\$@"; do case "\$a" in -*|venv) ;; *) VD="\$a" ;; esac; done
    [ -n "\$VD" ] || exit 1
    mkdir -p "\$VD/bin"
    printf 'home = /usr/bin\\ninclude-system-site-packages = false\\n' \
        > "\$VD/pyvenv.cfg"
    cat > "\$VD/bin/python" <<SHIMEOF
#!/bin/sh
# Resolve the bin dir at runtime — the installer builds the venv under a
# temp name then mv's it into place, so a baked-in path goes stale.
export COPS_STUB_LBIN="\\\$(CDPATH= cd -- "\\\$(dirname -- "\\\$0")" && pwd)"
exec "$T/stubs/python3" "\\\$@"
SHIMEOF
    chmod 755 "\$VD/bin/python"
    exit 0
fi
if [ "\$1" = "-m" ] && [ "\$2" = "pip" ]; then
    shift 2
    case "\$1" in
        --version|"")
            # Must print a version: the installer's venv-pip gate reads
            # pip --version to decide whether provisioning is needed —
            # a silent exit 0 means "no pip" and triggers a wheel fetch.
            printf 'pip 25.1.1 from %s/pip (python 3.x)\n' "\$PYLIB"; exit 0 ;;
        show)
            PKG="\$2"
            D=\$(ls -d "\$PYLIB"/\$(echo "\$PKG" | tr '-' '_')-*.dist-info 2>/dev/null | head -1)
            [ -n "\$D" ] || exit 1
            V=\$(basename "\$D" | sed 's/\\.dist-info\$//; s/^[^-]*-//')
            printf 'Name: %s\nVersion: %s\n' "\$PKG" "\$V"; exit 0 ;;
        install)
            shift
            for spec in "\$@"; do
                case "\$spec" in
                    --*) continue ;;
                    *==*)
                        P=\${spec%%==*}; V=\${spec##*==}
                        case " \$AVAIL " in *" \$V "*) ;; *)
                            echo "ERROR: No matching distribution for \$spec" >&2
                            exit 1 ;; esac
                        ;;
                    cops-*) P="\$spec"; V="$VER" ;;
                    *) continue ;;
                esac
                # Replace any previous dist-info — real pip removes the
                # old version's metadata, and version evidence must be
                # unambiguous for probes.
                B=\$(echo "\$P" | tr '-' '_')
                rm -rf "\$PYLIB"/\$B-*.dist-info "\$PYLIB/\$B"
                D="\$PYLIB/\$B-\$V.dist-info"
                mkdir -p "\$D"
                printf 'Name: %s\nVersion: %s\n' "\$P" "\$V" > "\$D/METADATA"
                # A HEALTHY install needs the package dir on sys.path,
                # entry_points.txt declaring the console script, and a
                # RECORD whose listed files all exist — the integrity
                # preflight gates ALREADY_CURRENT on exactly that.
                cp -r "$REPO/agent/\$B" "\$PYLIB/\$B" 2>/dev/null \
                    || mkdir -p "\$PYLIB/\$B"
                cat > "\$D/entry_points.txt" <<EPEOF
[console_scripts]
\$P = \$B.cli:main
EPEOF
                ( cd "\$PYLIB" && find "\$B" -type f -print \\
                    | sed 's/\$/,,/' ) > "\$D/RECORD"
                cat > "\$LBIN/\$P" <<SCPEOF
#!/bin/sh
exec env PYTHONPATH="\$PYLIB:$REPO/agent" /usr/bin/python3 \\
    -c 'import sys; from \$B.cli import main; sys.exit(main())' "\\\$@"
SCPEOF
                chmod 755 "\$LBIN/\$P"
            done
            exit 0 ;;
        *) exit 0 ;;
    esac
fi
exec /usr/bin/python3 "\$@"
PYEOF
chmod 755 "$T/stubs/python3"

# systemctl: tracks enabled/active state in $T/svc; `enable --now` and
# `restart` LAUNCH the real services (cops-agent serve, cops-updater
# serve) so install.sh's running-version probes hit live processes.
cat > "$T/stubs/systemctl" <<SYSEOF
#!/bin/sh
SVC="$T/svc"; LBIN="$T/lbin"; LOGS="$T/logs"
VBIN_SVC="${COPS_AGENT_VENV:-$T/venv}/bin"
mkdir -p "\$SVC"
launch() {
    unit="\$1"
    B=""
    case "\$unit" in
        cops-agent|cops-updater)
            [ -x "\$VBIN_SVC/\$unit" ] && B="\$VBIN_SVC/\$unit"
            [ -z "\$B" ] && [ -x "\$LBIN/\$unit" ] && B="\$LBIN/\$unit" ;;
        *) return 0 ;;
    esac
    [ -x "\$B" ] || return 0
    pidfile="\$SVC/\$unit.pid"
    if [ -f "\$pidfile" ] && kill -0 "\$(cat "\$pidfile")" 2>/dev/null; then
        kill "\$(cat "\$pidfile")" 2>/dev/null; sleep 0.3
    fi
    COPS_AGENT_CONFIG=/etc/cops-agent/agent.yml \\
    COPS_AGENT_STATE_DIR=/var/lib/cops-agent \\
        setsid "\$B" serve >>"\$LOGS/\$unit.log" 2>&1 &
    echo \$! > "\$pidfile"
    touch "\$SVC/\$unit.active"
}
stop() {
    unit="\$1"; pidfile="\$SVC/\$unit.pid"
    [ -f "\$pidfile" ] && kill "\$(cat "\$pidfile")" 2>/dev/null
    rm -f "\$pidfile" "\$SVC/\$unit.active"
}
NOW=0; ACT=""; UNITS=""
for a in "\$@"; do
    case "\$a" in
        --now) NOW=1 ;;
        --quiet) ;;
        -*) ;;
        is-active|enable|disable|restart|start|stop|daemon-reload)
            [ -z "\$ACT" ] && ACT="\$a" || UNITS="\$UNITS \$a" ;;
        *) UNITS="\$UNITS \$a" ;;
    esac
done
case "\$ACT" in
    is-active)
        u=\$(echo "\$UNITS" | awk '{print \$1}')
        [ -f "\$SVC/\$u.active" ] && [ -f "\$SVC/\$u.pid" ] \\
            && kill -0 "\$(cat "\$SVC/\$u.pid")" 2>/dev/null \\
            && { echo active; exit 0; }
        echo inactive; exit 3 ;;
    enable)
        for u in \$UNITS; do
            touch "\$SVC/\$u.enabled"
            [ "\$NOW" = 1 ] && launch "\$u"
        done; exit 0 ;;
    start)   for u in \$UNITS; do launch "\$u"; done; exit 0 ;;
    restart) for u in \$UNITS; do launch "\$u"; done; exit 0 ;;
    stop)    for u in \$UNITS; do stop "\$u"; done; exit 0 ;;
    disable)
        for u in \$UNITS; do
            rm -f "\$SVC/\$u.enabled"; [ "\$NOW" = 1 ] && stop "\$u"
        done; exit 0 ;;
    daemon-reload) exit 0 ;;
esac
exit 0
SYSEOF
chmod 755 "$T/stubs/systemctl"

cat > "$T/stubs/hostname" <<'HNEOF'
#!/bin/sh
# -I mirrors a real multihomed node: every local IP, including the
# fixture NIC's (e2e0 127.0.0.2) the selector binds the agent to.
case "$1" in
    -I) echo "127.0.0.1 127.0.0.2" ;;
    -f) echo "edge-node.test" ;;
    *)  echo "edge-node" ;;
esac
HNEOF
chmod 755 "$T/stubs/hostname"

# ip: the netns only has loopback, so `ip -o addr show` is stubbed with a
# fixture management NIC (e2e0 127.0.0.2/8 — a non-"lo" name the real
# selector accepts; curl --interface 127.0.0.2 still binds on loopback).
# This exercises the REAL embedded selector end-to-end — the exact code
# path that crashed on hpcmaster1.
cat > "$T/stubs/ip" <<IPEOF
#!/bin/sh
case "\$*" in
    *"addr show"*)
        printf '2: e2e0    inet 127.0.0.2/8 brd 127.255.255.255 scope global e2e0\n' ;;
    *) exit 0 ;;
esac
IPEOF
chmod 755 "$T/stubs/ip"

# hosts: the edge name resolves inside the sandbox
printf '127.0.0.1 localhost edge.test edge-node edge-node.test\n' > "$T/hosts"

# -------------------------------------------------------- inner run ---
# Runs inside the namespace: real edge server, then install.sh.
cat > "$T/inner.sh" <<INNEOF
#!/bin/sh
E2E_T="$T"
E2E_VER="$VER"
E2E_REPO="$REPO"
E2E_INSTALL_SRC="$INSTALL"
export E2E_T E2E_VER E2E_REPO E2E_INSTALL_SRC
# The stubbed pip "site-packages" must be on sys.path so the embedded
# integrity preflight sees the install exactly as a real node would.
export PYTHONPATH="$T/pylib"
# The per-host venv lands inside the sandbox (production default is
# /<hostname>_cops_agent; the override keeps the fixture writable).
export COPS_AGENT_VENV="$T/venv"
/usr/bin/python3 "$T/fake_edge.py" >>"$T/logs/edge.log" 2>&1 &
EDGE=\$!
# wait for the edge to answer
i=0
while [ \$i -lt 40 ]; do
    /usr/bin/python3 -c "import socket; s=socket.create_connection(('127.0.0.1',3836),1); s.close()" \
        2>/dev/null && break
    sleep 0.25; i=\$((i+1))
done
exec /bin/sh "$T/scenario.sh"
INNEOF

run_sandbox() {  # $1 = scenario script written to $T/scenario.sh
    cat > "$T/scenario.sh"
    # The dev host itself has a cops_agent install in site-packages;
    # --dev-bind / / would leak it into the "fresh node" fixture and the
    # integrity preflight would (correctly) report the host's damaged
    # metadata.  Mask every host site dir that carries a cops_* dist so
    # the sandbox is genuinely fresh.
    SITE_MASKS=""
    mkdir -p "$T/empty-site"
    for d in $(/usr/bin/python3 -c 'import sysconfig,sys
ps=set(sysconfig.get_paths().values()); ps.update(p for p in sys.path if "site-packages" in p or "dist-packages" in p)
print(" ".join(sorted(ps)))' 2>/dev/null); do
        [ -d "$d" ] || continue
        ls "$d"/cops_* >/dev/null 2>&1 || continue
        SITE_MASKS="$SITE_MASKS --bind $T/empty-site $d"
    done
    unshare -rmn sh -c '
        ip link set lo up 2>/dev/null || true
        exec bwrap --dev-bind / / '"$SITE_MASKS"' \
            --dir /etc/cops-agent \
            --bind "'"$T"'/etc-cops" /etc/cops-agent \
            --dir /var/lib/cops-agent \
            --bind "'"$T"'/var-cops" /var/lib/cops-agent \
            --dir /var/lib/cops-updater \
            --bind "'"$T"'/var-updater" /var/lib/cops-updater \
            --bind "'"$T"'/systemd" /etc/systemd/system \
            --bind "'"$T"'/lbin" /usr/local/bin \
            --bind "'"$T"'/hosts" /etc/hosts \
            --setenv PATH "'"$T"'/stubs:'"$T"'/lbin:/usr/bin:/bin" \
            /bin/sh "'"$T"'/inner.sh"
    '
    return $?
}

CA_OP="$T/pki/agent-ca.crt"   # operator-supplied trusted CA
SRC() { cat "$T/$1.rc" 2>/dev/null || echo 99; }

echo "== fresh-node E2E (sandboxed) =="

# --- Scenarios 1-3 in ONE sandbox (services stay up between phases) ---
#   fresh install+enroll (dev16) -> idempotent re-run (dev16) ->
#   --version in-place upgrade (dev17)
run_sandbox <<S1
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --version $VER repo-TESTKEY enr-TESTTOK cpu >"$T/s1.log" 2>&1
echo \$? > "$T/s1.rc"
# re-run while services are still up -> must no-op at the same version
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --version $VER repo-TESTKEY enr-TESTTOK cpu >"$T/rerun.log" 2>&1
echo \$? > "$T/rerun.rc"
# different --version on the enrolled node -> in-place upgrade
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --version $VER2 repo-TESTKEY >"$T/upg.log" 2>&1
echo \$? > "$T/upg.rc"
S1
rc=$(SRC s1)
if [ "$rc" -eq 0 ]; then ok "fresh install+enroll exits 0"
else bad "fresh install+enroll rc=$rc"; fi
grep -q "running versions verified" "$T/s1.log" \
    && ok "running versions verified via service APIs" \
    || bad "running-version verification absent"
grep -q "installer build [0-9a-f]" "$T/s1.log" \
    && ok "published installer build stamp logged" \
    || bad "installer build stamp absent from run log"
# The legacy failure shapes can never return: no Python tracebacks and
# no repo-key fallthrough on any install path exercised here.
if grep -q "AttributeError\|mint one in Agent Management" "$T/s1.log"; then
    bad "legacy failure shape resurfaced in install output"
else ok "no traceback/repo-key fallthrough in install output"; fi

E="$T/etc-cops"; L="$T/var-cops"
for f in ca.crt repo.key agent.key agent.crt mgmt-ca.crt pip-repo.conf \
         agent.yml; do
    [ -s "$E/$f" ] && ok "persisted /etc/cops-agent/$f" \
                   || bad "missing /etc/cops-agent/$f"
done
[ "$(stat -c %a "$E/repo.key" 2>/dev/null)" = 600 ] \
    && ok "repo.key mode 0600" || bad "repo.key not 0600"
[ "$(cat "$L/agent_id" 2>/dev/null)" = "agent-e2e-1" ] \
    && ok "agent_id persisted" || bad "agent_id missing"
[ -s "$T/systemd/cops-agent.service" ] \
    && [ -s "$T/systemd/cops-updater.service" ] \
    && ok "both systemd units written" || bad "units missing"
[ -f "$T/svc/cops-agent.active" ] && [ -f "$T/svc/cops-updater.active" ] \
    && ok "both services launched" || bad "services not running"
# Part J: an explicit operator role IS the lock path — profile_mode:
# locked + profile: cpu on disk; detection never silently overrides it.
if grep -q "profile_mode: locked" "$E/agent.yml" \
        && grep -q "^profile: cpu" "$E/agent.yml"; then
    ok "explicit role -> profile_mode: locked, profile: cpu"
else bad "explicit-role agent.yml missing locked profile"; fi
# Registration is identity-only — no 'enrolling (role=...)' line.
if grep -q "enrolling (role=" "$T/s1.log"; then
    bad "enrollment carried a profile role (role= semantics banned)"
else ok "registration is identity-only (no role= enrollment)"; fi
grep -q "registering agent identity" "$T/s1.log" \
    && ok "identity registration logged" \
    || bad "identity-registration message missing"

rc=$(SRC rerun)
if [ "$rc" -eq 0 ] && grep -q "ALREADY_CURRENT" "$T/rerun.log"; then
    ok "re-run at same version is ALREADY_CURRENT (no pip uninstall)"
else bad "re-run did not reach ALREADY_CURRENT (rc=$rc)"; fi
# Part J: same-version healthy -> pip install is never invoked at all.
if grep -q "pip install" "$T/rerun.log"; then
    bad "same-version healthy re-run invoked pip install"
else ok "same-version healthy re-run skipped pip entirely"; fi

# Part J: same-version CORRUPT (node298t class) -> REPAIR, never a
# normal uninstall.  Remove the console script; the entry_points.txt
# declaration makes the preflight judge the install corrupt, so the
# rerun must repair via --ignore-installed and restore the script.
rm -f "$T/venv/bin/cops-agent"
run_sandbox <<SREPAIR
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \
    --version $VER repo-TESTKEY enr-TESTTOK >"$T/repair.log" 2>&1
echo \$? > "$T/repair.rc"
SREPAIR
rc=$(SRC repair)
if [ "$rc" -eq 0 ]; then ok "same-version corrupt re-run exits 0"
else bad "same-version corrupt re-run rc=$rc"; fi
if grep -q "ALREADY_CURRENT" "$T/repair.log"; then
    bad "corrupt install misjudged as ALREADY_CURRENT"
else ok "corrupt same-version install did not skip"; fi
if grep -q "repair mode" "$T/repair.log"; then
    ok "corrupt same-version install entered repair mode"
else bad "corrupt install did not enter repair mode"; fi
if [ -x "$T/venv/bin/cops-agent" ]; then
    ok "repair restored the missing console script"
else bad "repair did not restore cops-agent script"; fi
if grep -q "Attempting uninstall" "$T/repair.log"; then
    bad "repair used a normal pip uninstall path"
else ok "repair avoided normal uninstall"; fi
# Re-run once more — post-repair the install is healthy again, so the
# ALREADY_CURRENT contract must now hold (repair converged).
run_sandbox <<SREPAIR2
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \
    --version $VER repo-TESTKEY enr-TESTTOK >"$T/repair2.log" 2>&1
echo \$? > "$T/repair2.rc"
SREPAIR2
rc=$(SRC repair2)
if [ "$rc" -eq 0 ] && grep -q "ALREADY_CURRENT" "$T/repair2.log"; then
    ok "post-repair re-run reaches ALREADY_CURRENT"
else bad "post-repair re-run not ALREADY_CURRENT (rc=$rc)"; fi

rc=$(SRC upg)
if [ "$rc" -eq 0 ] && grep -q "upgrading in place" "$T/upg.log" \
        && grep -q "agent=$VER2" "$T/upg.log"; then
    ok "--version upgrade path taken on enrolled node"
else bad "--version upgrade rc=$rc"; fi
stop_svcs

# --- Scenario 3b: AUTO install — detection must NOT become a lock ----
# req 33/Part J: no explicit role -> BS_ROLE=auto -> setup auto ->
# agent.yml carries profile_mode: auto and NO profile: line, even when
# the detector reports gpu.
reset_node
run_sandbox <<S3B
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --version $VER repo-TESTKEY enr-TESTTOK >"$T/auto.log" 2>&1
echo \$? > "$T/auto.rc"
S3B
rc=$(SRC auto)
E="$T/etc-cops"
if [ "$rc" -eq 0 ]; then ok "auto install+enroll exits 0"
else bad "auto install+enroll rc=$rc"; fi
if grep -q "profile_mode: auto" "$E/agent.yml"; then
    ok "auto install writes profile_mode: auto"
else bad "auto install missing profile_mode: auto"; fi
if grep -q "^profile:" "$E/agent.yml"; then
    bad "auto install persisted a profile: lock"
else ok "auto install persists no profile: lock"; fi
if grep -q "profile_mode: locked" "$E/agent.yml"; then
    bad "auto install created an operator lock"
else ok "auto install created no lock"; fi
# The installer reports detection as evidence, never as the config.
grep -q "profile mode: auto" "$T/auto.log" \
    && ok "installer logs profile mode: auto" \
    || bad "installer did not log profile mode: auto"
if grep -q "setup gpu\|ROLE=gpu\|enrolling (role=" "$T/auto.log"; then
    bad "installer turned detection into a role/lock"
else ok "detection stayed informational (no role/lock conversion)"; fi

# --- Scenario 4: fresh node, WRONG CA -> must fail ---------------------
reset_node
run_sandbox <<S4
bash "$INSTALL" --server https://edge.test:3836 --ca "$T/pki/wrong-ca.crt" \\
    --version $VER repo-TESTKEY enr-TESTTOK cpu >"$T/wrong.log" 2>&1
echo \$? > "$T/wrong.rc"
S4
rc=$(SRC wrong)
if [ "$rc" -ne 0 ] && [ ! -s "$E/agent.crt" ]; then
    ok "wrong CA fails, no cert persisted"
else bad "wrong CA should fail (rc=$rc)"; fi

# --- Scenario 5: no CA at all -> fail with instructions ---------------
reset_node
run_sandbox <<S5
bash "$INSTALL" --server https://edge.test:3836 \\
    --version $VER repo-TESTKEY enr-TESTTOK cpu >"$T/noca.log" 2>&1
echo \$? > "$T/noca.rc"
S5
rc=$(SRC noca)
if [ "$rc" -ne 0 ] && grep -q "no trusted agent CA" "$T/noca.log"; then
    ok "missing CA refuses with instructions"
else bad "missing CA should refuse (rc=$rc)"; fi

# Edge-rendered installer — the same substitutions the real edge
# performs when serving /cops-agent.sh (embedded CA, fingerprint, pin).
# S6/S7 run this rendered copy: it carries the CA PEM inline, so the
# --ca-fp path never needs the (pin-only, old-curl-unsafe) CA fetch.
CA_FP_HEX=$(openssl x509 -in "$T/pki/agent-ca.crt" -noout \
    -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')
CA_B64=$(openssl base64 -A -in "$T/pki/agent-ca.crt")
EDGE_PIN=$(openssl x509 -in "$T/pki/edge.crt" -noout -pubkey \
    | openssl pkey -pubin -outform DER 2>/dev/null \
    | openssl dgst -sha256 -binary | openssl base64)
sed -e "s|__DEFAULT_SERVER__|https://edge.test:3836|g" \
    -e "s|__COPS_MGMT_DOMAIN__||g" \
    -e "s|__COPS_MGMT_IP__|127.0.0.1|g" \
    -e "s|__COPS_MGMT__|edge.test|g" \
    -e "s|__COPS_BOOTSTRAP__||g" \
    -e "s|__COPS_CA_FP__|$CA_FP_HEX|g" \
    -e "s|__COPS_CA_B64__|$CA_B64|g" \
    -e "s|__COPS_EDGE_PIN__|sha256//$EDGE_PIN|g" \
    "$INSTALL" > "$T/install-rendered.sh"
if grep -q "__COPS_" "$T/install-rendered.sh"; then
    bad "rendered script still has __COPS_ placeholders"
else
    ok "edge-rendered script has all placeholders substituted"
fi

# --- Scenario 6: --ca-fp wrong fingerprint -> abort --------------------
run_sandbox <<S6
bash "$T/install-rendered.sh" --server https://edge.test:3836 \
    --ca-fp deadbeef \\
    --version $VER repo-TESTKEY enr-TESTTOK cpu >"$T/badfp.log" 2>&1
echo \$? > "$T/badfp.rc"
S6
rc=$(SRC badfp)
if [ "$rc" -ne 0 ] && grep -q "fingerprint mismatch" "$T/badfp.log"; then
    ok "wrong fingerprint aborts before credentials"
else bad "bad fingerprint should abort (rc=$rc)"; fi

# --- Scenario 7: --ca-fp correct -> fingerprint-pinned bootstrap -------
reset_node
FP=$(openssl x509 -in "$T/pki/agent-ca.crt" -noout -fingerprint -sha256 \
     | sed 's/.*=//; s/://g')
run_sandbox <<S7
bash "$T/install-rendered.sh" --server https://edge.test:3836 \
    --ca-fp "$FP" \\
    --version $VER repo-TESTKEY enr-TESTTOK cpu >"$T/fp.log" 2>&1
echo \$? > "$T/fp.rc"
S7
rc=$(SRC fp)
if [ "$rc" -eq 0 ] && grep -q "verified by fingerprint" "$T/fp.log" \
        && [ -s "$E/agent.crt" ]; then
    ok "fingerprint-pinned bootstrap succeeds end-to-end"
else bad "fingerprint bootstrap failed (rc=$rc)"; fi

# --- Scenario 8: bad enr token -> enrollment refused ------------------
reset_node
run_sandbox <<S8
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --version $VER repo-TESTKEY enr-BADTOKEN cpu >"$T/badenr.log" 2>&1
echo \$? > "$T/badenr.rc"
S8
rc=$(SRC badenr)
if [ "$rc" -ne 0 ]; then ok "refused enrollment fails the install"
else bad "bad enr token should fail"; fi

# --- Scenario 9: unavailable --version -> fail -------------------------
run_sandbox <<S9
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --version 9.9.9 repo-TESTKEY enr-TESTTOK cpu >"$T/badver.log" 2>&1
echo \$? > "$T/badver.rc"
S9
rc=$(SRC badver)
if [ "$rc" -ne 0 ] && grep -q "No matching distribution\|pip install FAILED" \
        "$T/badver.log"; then
    ok "unavailable version fails loudly"
else bad "unavailable version should fail (rc=$rc)"; fi

# --- Scenario 10: deferred enrollment (key only, no enr token) ---------
reset_node
run_sandbox <<S10
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --version $VER repo-TESTKEY cpu >"$T/defer.log" 2>&1
echo \$? > "$T/defer.rc"
S10
rc=$(SRC defer)
if [ "$rc" -eq 0 ] && [ -s "$T/systemd/cops-agent.service" ] \
        && [ -f "$T/svc/cops-agent.active" ] \
        && [ ! -s "$E/agent.crt" ]; then
    ok "deferred enroll: units+services up, no cert, still exit 0"
else bad "deferred enroll failed (rc=$rc)"; fi
stop_svcs

# --- Scenario 11: --bootstrap one-command install, end to end ----------
# The generated-command path: claim redeems bst-* for job creds, stages
# are journaled on the install job, enrollment consumes the token, and a
# replayed run reports already_completed without minting anything.
reset_node
rm -f "$T/bootstrap_state.json"
run_sandbox <<S11
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --bootstrap bst-E2ETOKEN >"$T/bs.log" 2>&1
echo \$? > "$T/bs.rc"
# replay on the now-enrolled node -> already_completed -> exit 0
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --bootstrap bst-E2ETOKEN >"$T/bs2.log" 2>&1
echo \$? > "$T/bs2.rc"
S11
rc=$(SRC bs)
if [ "$rc" -eq 0 ] && grep -q "redeeming bootstrap token" "$T/bs.log"; then
    ok "--bootstrap install completes (rc=0)"
else bad "--bootstrap install failed (rc=$rc)"; fi

WANT_STAGES="NETWORK_VALIDATING NETWORK_SELECTED BOOTSTRAP_STARTED TRUST_VERIFIED PREFLIGHT_COMPLETE PACKAGES_INSTALLING PACKAGES_INSTALLED PROFILE_DETECTING PROFILE_DETECTED ENROLLING CERTIFICATE_ISSUED SERVICES_CONFIGURED SERVICES_STARTED HEARTBEAT_WAITING VERIFYING COMPLETED"
GOT_STAGES=$(/usr/bin/python3 -c \
    'import json; print(" ".join(json.load(open("'"$T"'/bootstrap_state.json"))["stages"]))' \
    2>/dev/null)
if [ "$GOT_STAGES" = "$WANT_STAGES" ]; then
    ok "install stages journaled in order"
else bad "stage journal mismatch: $GOT_STAGES"; fi

if /usr/bin/python3 -c 'import json,sys; s=json.load(open("'"$T"'/bootstrap_state.json")); sys.exit(0 if s.get("consumed") else 1)' \
        2>/dev/null; then
    ok "enrollment consumed the bootstrap session"
else bad "bootstrap token not consumed after enroll"; fi

rc=$(SRC bs2)
if [ "$rc" -eq 0 ] && grep -q "already completed" "$T/bs2.log"; then
    ok "replayed --bootstrap is a clean no-op"
else bad "replayed bootstrap rc=$rc"; fi
stop_svcs

# --- Scenario 12: invalid bst token -> claim refused -------------------
reset_node
rm -f "$T/bootstrap_state.json"
run_sandbox <<S12
bash "$INSTALL" --server https://edge.test:3836 --ca "$CA_OP" \\
    --bootstrap bst-WRONGTOKEN >"$T/bsbad.log" 2>&1
echo \$? > "$T/bsbad.rc"
S12
rc=$(SRC bsbad)
if [ "$rc" -ne 0 ] && grep -q "claim refused" "$T/bsbad.log"; then
    ok "invalid bst token refused at claim"
else bad "invalid bst should fail (rc=$rc)"; fi

# --- Scenario 13: the generated one-command, end to end ----------------
# Exact production shape: --cacert carries the (public) agent CA so the
# served leaf+CA chain verifies on ANY libcurl — regression coverage for
# the "self-signed certificate in certificate chain" bootstrap failure —
# while --pinnedpubkey authenticates the leaf.  The fetched script holds
# the embedded bst token + CA, so the whole install runs untouched.
reset_node
rm -f "$T/bootstrap_state.json"
run_sandbox <<S13
bash -c "curl -fsSL --cacert <(echo '$CA_B64' | base64 -d) \
    --pinnedpubkey 'sha256//$EDGE_PIN' \
    https://edge.test:3836/cops-agent.sh/bst-E2ETOKEN | bash" \
    >"$T/onecmd.log" 2>&1
echo \$? > "$T/onecmd.rc"
S13
rc=$(SRC onecmd)
if [ "$rc" -eq 0 ] && grep -q "redeeming bootstrap token" "$T/onecmd.log" \
        && [ -s "$E/agent.crt" ]; then
    ok "generated one-command (pin + embedded CA) installs end-to-end"
else bad "one-command install failed (rc=$rc)"; fi
if /usr/bin/python3 -c 'import json,sys; s=json.load(open("'"$T"'/bootstrap_state.json")); sys.exit(0 if s.get("consumed") else 1)' \
        2>/dev/null; then
    ok "one-command enrollment consumed the bootstrap session"
else bad "one-command bootstrap not consumed"; fi
stop_svcs

# The fetched script must be fully substituted — no literal __COPS_*.
reset_node
run_sandbox <<S14
bash -c "curl -fsSL --cacert <(echo '$CA_B64' | base64 -d) \
    --pinnedpubkey 'sha256//$EDGE_PIN' \
    https://edge.test:3836/cops-agent.sh" >"$T/served.sh" 2>"$T/served.err"
echo \$? > "$T/served.rc"
S14
rc=$(SRC served)
if [ "$rc" -eq 0 ] && [ -s "$T/served.sh" ] \
        && ! grep -q "__COPS_" "$T/served.sh"; then
    ok "served script is fully substituted over the pinned channel"
else bad "served script fetch/substitution failed (rc=$rc)"; fi

# --- Scenario 15: THE NEW PRIMARY PATH — plain HTTP bootstrap -----------
#   curl -fsSL http://edge.test:3836/cops-agent.sh | bash
# The exact operator command: no token, no CA, no pin.  The installer
# must (a) fetch over plaintext, (b) POST bootstrap-begin over plaintext,
# (c) switch to the CA-verified HTTPS edge for claim+enroll, and (d)
# never get a credential across plaintext — the mock 404s any non-begin
# plaintext POST and any non-public plaintext GET.
reset_node
rm -f "$T/bootstrap_state.json"
run_sandbox <<S15
bash -c "curl -fsSL http://edge.test:3836/cops-agent.sh | bash" \
    >"$T/http_boot.log" 2>&1
echo \$? > "$T/http_boot.rc"
# Plaintext claim must be refused — the bootstrap surface is begin-only.
code=\$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -H "Authorization: Bearer bst-E2ETOKEN" \
    http://edge.test:3836/api/v1/bootstrap/claim)
echo "\$code" > "$T/plain_claim.code"
# Plaintext telemetry/agent surface must be refused too.
code2=\$(curl -s -o /dev/null -w '%{http_code}' \
    http://edge.test:3836/api/v1/agents/enroll)
echo "\$code2" > "$T/plain_enroll.code"
S15
rc=$(SRC http_boot)
if [ "$rc" -eq 0 ] && [ -s "$E/agent.crt" ]; then
    ok "HTTP one-command bootstrap installs + enrolls end-to-end"
else bad "HTTP bootstrap failed (rc=$rc)"; fi
if grep -q "bootstrap session" "$T/http_boot.log" \
        && grep -q "switching to HTTPS" "$T/http_boot.log"; then
    ok "installer auto-began then switched to HTTPS"
else bad "auto-begin/HTTPS transition missing from log"; fi
if /usr/bin/python3 -c 'import json,sys; s=json.load(open("'"$T"'/bootstrap_state.json")); sys.exit(0 if s.get("claim_tls") else 1)' \
        2>/dev/null; then
    ok "credential claim ran over TLS — never plaintext"
else bad "claim did not arrive over TLS"; fi
if [ "$(cat "$T/plain_claim.code")" = "404" ] \
        && [ "$(cat "$T/plain_enroll.code")" = "404" ]; then
    ok "plaintext edge refuses claim/enroll (bootstrap surface only)"
else bad "plaintext surface leaked a non-bootstrap route"; fi
if /usr/bin/python3 -c 'import json,sys; s=json.load(open("'"$T"'/bootstrap_state.json")); sys.exit(0 if s.get("consumed") else 1)' \
        2>/dev/null; then
    ok "HTTP bootstrap enrollment consumed the session"
else bad "HTTP bootstrap session not consumed"; fi
# The REAL embedded selector ran end-to-end: it probed the resolved
# edge addresses through the stub NIC (e2e0 127.0.0.2/8) and pinned the
# proven path — the journal shows "management path: e2e0 (...)" plus
# the pinned resolve spec for every later edge call.
if grep -q "management path: e2e0 (127.0.0.2" "$T/http_boot.log" \
        && grep -q -- "-> 127.0.0.1" "$T/http_boot.log"; then
    ok "embedded selector probed+pinned the fixture NIC (real connect)"
else bad "network selection did not produce a proven path"; fi
if grep -q "edge_ip.*127.0.0.1\|edge_ip: 127.0.0.1" "$T/etc-cops/agent.yml" \
        2>/dev/null; then
    ok "proven edge_ip persisted to agent.yml"
else bad "edge_ip not persisted to agent.yml"; fi
GOT_STAGES=$(/usr/bin/python3 -c \
    'import json; print(" ".join(json.load(open("'"$T"'/bootstrap_state.json"))["stages"]))' \
    2>/dev/null)
if [ "$GOT_STAGES" = "$WANT_STAGES" ]; then
    ok "one-command stage sequence journaled in order"
else bad "one-command stage journal mismatch: $GOT_STAGES"; fi

# Re-run on the now-active node. Only the expected 403 fingerprint mismatch
# proves the certificate is bound to this local agent_id; an uncertain edge
# response must preserve credentials but must not report a successful no-op.
printf 'verified\n' > "$T/enrollment_probe_mode"
run_sandbox <<S17
bash -c "curl -fsSL http://edge.test:3836/cops-agent.sh | bash" \
    >"$T/probe_verified.log" 2>&1
echo \$? > "$T/probe_verified.rc"
S17
rc=$(SRC probe_verified)
if [ "$rc" -eq 0 ] \
        && grep -q "management confirms this agent ID" "$T/probe_verified.log" \
        && ! grep -q "opening bootstrap session" "$T/probe_verified.log"; then
    ok "active-node no-op requires confirmed management identity"
else bad "verified active-node no-op rc=$rc"; fi

printf 'inconclusive\n' > "$T/enrollment_probe_mode"
run_sandbox <<S18
bash -c "curl -fsSL http://edge.test:3836/cops-agent.sh | bash" \
    >"$T/probe_unknown.log" 2>&1
echo \$? > "$T/probe_unknown.rc"
S18
rc=$(SRC probe_unknown)
if [ "$rc" -ne 0 ] \
        && grep -q "management enrollment could not be confirmed" "$T/probe_unknown.log" \
        && [ -s "$T/var-cops/agent_id" ] \
        && [ -s "$T/etc-cops/agent.crt" ] \
        && [ -s "$T/etc-cops/agent.key" ]; then
    ok "inconclusive probe preserves credentials and fails honestly"
else bad "inconclusive active-node probe rc=$rc"; fi
stop_svcs

# --- Scenario 16: bootstrap-begin HTTP 500 -> fail closed -------------
# The exact live regression: the installer must STOP at begin failure —
# never fall through to the legacy "no repo key" operator prompt.
reset_node
rm -f "$T/bootstrap_state.json"
touch "$T/begin_fail"
run_sandbox <<S16
bash -c "curl -fsSL http://edge.test:3836/cops-agent.sh | bash" \
    >"$T/beginfail.log" 2>&1
echo \$? > "$T/beginfail.rc"
S16
rm -f "$T/begin_fail"
rc=$(SRC beginfail)
if [ "$rc" -ne 0 ] && grep -q "bootstrap_begin_failed" "$T/beginfail.log"; then
    ok "begin HTTP 500 aborts the install (bootstrap_begin_failed)"
else bad "begin failure did not fail closed (rc=$rc)"; fi
if ! grep -q "no repo key" "$T/beginfail.log" \
        && ! grep -q "mint one in Agent Management" "$T/beginfail.log" \
        && ! grep -q "bash install.sh <repo-key>" "$T/beginfail.log"; then
    ok "no legacy credential prompt on the one-command path"
else bad "legacy 'no repo key' fallthrough still reachable"; fi

echo "== fresh-node E2E: $PASS passed, $FAIL failed =="
[ $FAIL -eq 0 ]

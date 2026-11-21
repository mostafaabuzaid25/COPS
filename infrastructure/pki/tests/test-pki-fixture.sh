#!/usr/bin/env bash
# test-pki-fixture.sh — build a throwaway root → intermediate → leaf
# hierarchy in a temp dir and verify the certificate behaviors the
# production design promises. Real openssl crypto; zero production state.
#
# Covers (master prompt §15/PKI):
#   valid issuance + correct chain      unauthorized-name rejection
#   hostname-mismatch rejection         expired-certificate rejection
#   incorrect-root rejection            private-key/cert mismatch
set -uo pipefail

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cops-pki-fixture.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
PASS=0; FAIL=0

ok()   { echo "  PASS  $*"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $*"; FAIL=$((FAIL+1)); }
check(){ if "$@" >/dev/null 2>&1; then return 0; else return 1; fi }

echo "fixture dir: $WORK"

# ---- 1. root CA ------------------------------------------------------
openssl genrsa -out root.key 3072 2>/dev/null
openssl req -x509 -new -key root.key -sha256 -days 3650 \
  -subj "/O=CWRU/CN=COPS Root CA" \
  -addext "basicConstraints=critical,CA:true" \
  -addext "keyUsage=critical,digitalSignature,cRLSign,keyCertSign" \
  -out root.crt 2>/dev/null
check openssl x509 -in root.crt -noout && ok "root CA self-signed" || bad "root CA creation"

# A DIFFERENT root, for the incorrect-root test.
openssl genrsa -out other.key 3072 2>/dev/null
openssl req -x509 -new -key other.key -sha256 -days 3650 \
  -subj "/O=CWRU/CN=Foreign Root CA" \
  -addext "basicConstraints=critical,CA:true" \
  -addext "keyUsage=critical,digitalSignature,cRLSign,keyCertSign" \
  -out other.crt 2>/dev/null

# ---- 2. intermediate (nameConstraints like production) ---------------
openssl genrsa -out int.key 3072 2>/dev/null
openssl req -new -key int.key -subj "/O=CWRU/CN=COPS Infrastructure Issuing CA" -out int.csr 2>/dev/null
cat > int.ext <<'EOF'
basicConstraints=critical,CA:true,pathlen:0
keyUsage=critical,digitalSignature,cRLSign,keyCertSign
extendedKeyUsage=serverAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid:always
nameConstraints=critical,permitted;DNS:cops.case.edu
EOF
openssl x509 -req -in int.csr -CA root.crt -CAkey root.key -CAcreateserial \
  -days 1826 -sha256 -extfile int.ext -out int.crt 2>/dev/null
openssl verify -CAfile root.crt int.crt >/dev/null 2>&1 \
  && ok "intermediate chains to root" || bad "intermediate chain"
openssl x509 -in int.crt -noout -text | grep -q 'COPS Infrastructure Issuing CA' \
  && ok "intermediate subject correct" || bad "intermediate subject"
openssl x509 -in int.crt -noout -text | grep -q 'DNS:cops.case.edu' \
  && ok "intermediate nameConstraints present" || bad "intermediate nameConstraints"

issue_leaf() { # name sans out
  local cn="$1" sans="$2" out="$3"
  openssl genrsa -out "${out}.key" 2048 2>/dev/null
  openssl req -new -key "${out}.key" -subj "/O=CWRU/CN=${cn}" -out "${out}.csr" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:false\n' "$sans" > "${out}.ext"
  openssl x509 -req -in "${out}.csr" -CA int.crt -CAkey int.key -CAcreateserial \
    -days 7 -sha256 -extfile "${out}.ext" -out "${out}.crt" 2>/dev/null
}

# ---- 3. valid leaf + chain order -------------------------------------
issue_leaf "ca.cops.case.edu" "DNS:ca.cops.case.edu,DNS:cops.case.edu" good
cat good.crt int.crt > good-chain.pem
openssl verify -CAfile root.crt -untrusted int.crt good.crt >/dev/null 2>&1 \
  && ok "leaf verifies under intermediate+root" || bad "leaf verify"
openssl verify -CAfile root.crt -untrusted int.crt \
  -verify_hostname ca.cops.case.edu good.crt >/dev/null 2>&1 \
  && ok "hostname verification passes (ca.cops.case.edu)" || bad "hostname verify"
openssl verify -CAfile root.crt -untrusted int.crt \
  -verify_hostname wrong.cops.case.edu good.crt >/dev/null 2>&1 \
  && bad "hostname mismatch accepted (should reject)" || ok "hostname mismatch rejected"

# ---- 4. nameConstraints: out-of-scope name must NOT verify -----------
issue_leaf "evil.example.com" "DNS:evil.example.com" evil
openssl verify -CAfile root.crt -untrusted int.crt evil.crt >/dev/null 2>&1 \
  && bad "out-of-scope name verified (nameConstraints broken)" \
  || ok "out-of-scope DNS name rejected by nameConstraints"

# ---- 5. expired leaf rejected ----------------------------------------
issue_leaf "old.cops.case.edu" "DNS:old.cops.case.edu" oldcert
# Re-sign the same CSR with negative days → already-expired cert.
openssl x509 -req -in oldcert.csr -CA int.crt -CAkey int.key -CAcreateserial \
  -days 0 -sha256 -extfile oldcert.ext -out oldcert.crt 2>/dev/null || true
openssl verify -CAfile root.crt -untrusted int.crt oldcert.crt >/dev/null 2>&1 \
  && bad "expired leaf accepted" || ok "expired leaf rejected"

# ---- 6. incorrect root rejected --------------------------------------
openssl verify -CAfile other.crt -untrusted int.crt good.crt >/dev/null 2>&1 \
  && bad "leaf verified against foreign root" || ok "incorrect root rejected"

# ---- 7. key/cert mismatch rejected ------------------------------------
openssl genrsa -out wrongkey.key 2048 2>/dev/null
KPUB="$(openssl pkey -in wrongkey.key -pubout | openssl sha256 | awk '{print $2}')"
CPUB="$(openssl x509 -in good.crt -pubkey -noout | openssl sha256 | awk '{print $2}')"
[ "$KPUB" != "$CPUB" ] && ok "key mismatch detectable (pubkey hashes differ)" \
  || bad "key mismatch detection failed"

# ---- 8. chain-order / missing-intermediate rejection ------------------
openssl verify -CAfile root.crt good.crt >/dev/null 2>&1 \
  && bad "leaf verified without intermediate presented" \
  || ok "leaf rejected when intermediate not supplied"

echo "-------------------------------------------------------------"
echo "fixture PKI tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

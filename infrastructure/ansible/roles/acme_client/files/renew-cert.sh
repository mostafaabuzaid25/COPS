#!/usr/bin/env bash
# renew-cert.sh — one-cert-at-a-time renewal wrapper for `step`-managed
# services. Called by cops-cert-renew@<name>.service.
#
# Usage: renew-cert.sh <name>
#   <name> selects /etc/cops-pki/certs.d/<name>.env with:
#     CERT_FILE   public leaf path             (required)
#     KEY_FILE    private key path             (required)
#     CA_URL      https://ca.cops.case.edu     (default below)
#     ROOT_FILE   trusted root PEM             (default system store path)
#     DEPLOY_HOOK executable run after install (e.g. reload-nginx.sh)
#     MIN_REMAINING  renew when < this many seconds remain (default 1/3 of 7d)
#
# Guarantees: single-flier lock, atomic install, backup + rollback on
# post-deploy verification failure, metadata-only logging.
set -euo pipefail

NAME="${1:?usage: renew-cert.sh <name>}"
ENV="/etc/cops-pki/certs.d/${NAME}.env"
LOCK="/run/cops-cert-renew/${NAME}.lock"
TAG="cops-pki"
CA_URL_DEFAULT="https://ca.cops.case.edu"
ROOT_DEFAULT="/etc/ssl/certs/cops-root-ca.pem"
MIN_REMAINING_DEFAULT=$((7 * 24 * 3600 / 3))   # ~56h = one third of 7d

die()  { echo "renew-cert[${NAME}]: $*" >&2; logger -t "$TAG" "renew name=${NAME} result=error reason=$*"; exit 1; }
note() { echo "renew-cert[${NAME}]: $*"; }
meta() { logger -t "$TAG" "renew name=${NAME} $*"; }

[ -f "$ENV" ] || die "missing $ENV"
# shellcheck disable=SC1090
. "$ENV"
: "${CERT_FILE:?CERT_FILE required}" "${KEY_FILE:?KEY_FILE required}"
CA_URL="${CA_URL:-$CA_URL_DEFAULT}"
ROOT_FILE="${ROOT_FILE:-$ROOT_DEFAULT}"
MIN_REMAINING="${MIN_REMAINING:-$MIN_REMAINING_DEFAULT}"

mkdir -p /run/cops-cert-renew
exec 9>"$LOCK" || die "cannot open $LOCK"
flock -n 9 || { note "another renewal holds the lock — skipped"; exit 0; }

[ -f "$CERT_FILE" ] && [ -f "$KEY_FILE" ] || die "cert/key missing"

# Renew only inside the final third of validity.
if openssl x509 -in "$CERT_FILE" -checkend "$MIN_REMAINING" >/dev/null 2>&1; then
  note "certificate has >${MIN_REMAINING}s remaining — no renewal"
  exit 0
fi

WORK="$(mktemp -d /run/cops-cert-renew/work.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

step ca renew --ca-url "$CA_URL" --root "$ROOT_FILE" \
  "$CERT_FILE" "$KEY_FILE" --out "$WORK/leaf.crt" --key-out "$WORK/leaf.key" \
  >/dev/null 2>"$WORK/step.err" || die "step ca renew failed: $(tail -1 "$WORK/step.err")"
chmod 0600 "$WORK/leaf.key"; chmod 0644 "$WORK/leaf.crt"

# Never install an already-dead cert.
openssl x509 -in "$WORK/leaf.crt" -checkend 3600 >/dev/null \
  || die "renewed cert has <1h validity — refusing to install"

# Key↔cert match before install.
K="$(openssl pkey -in "$WORK/leaf.key" -pubout | openssl sha256 | awk '{print $2}')"
C="$(openssl x509 -in "$WORK/leaf.crt" -pubkey -noout | openssl sha256 | awk '{print $2}')"
[ "$K" = "$C" ] || die "renewed key does not match certificate"

BACK="$(dirname "$CERT_FILE")/.backup"
mkdir -p "$BACK"; chmod 0700 "$BACK"
cp -a "$CERT_FILE" "$BACK/$(basename "$CERT_FILE")"
cp -a "$KEY_FILE"  "$BACK/$(basename "$KEY_FILE")"

install -m 0644 "$WORK/leaf.crt" "$CERT_FILE.new" && mv -T "$CERT_FILE.new" "$CERT_FILE"
install -m 0600 "$WORK/leaf.key" "$KEY_FILE.new"  && mv -T "$KEY_FILE.new"  "$KEY_FILE"

if [ -n "${DEPLOY_HOOK:-}" ]; then
  if ! "$DEPLOY_HOOK" >>"$WORK/hook.log" 2>&1; then
    cp -a "$BACK/$(basename "$CERT_FILE")" "$CERT_FILE"
    cp -a "$BACK/$(basename "$KEY_FILE")"  "$KEY_FILE"
    "$DEPLOY_HOOK" >>"$WORK/hook.log" 2>&1 || true
    meta "result=rollback cn=$(openssl x509 -in "$CERT_FILE" -noout -subject -nameopt RFC2253 | sed -n 's/.*CN=//p')"
    die "deploy hook failed — rolled back previous pair"
  fi
fi

meta "result=ok cn=$(openssl x509 -in "$CERT_FILE" -noout -subject -nameopt RFC2253 | sed -n 's/.*CN=//p') serial=$(openssl x509 -in "$CERT_FILE" -noout -serial | cut -d= -f2) notAfter=$(openssl x509 -in "$CERT_FILE" -noout -enddate | cut -d= -f2)"
note "renewed $CERT_FILE"

# common.sh — shared helpers for infrastructure scripts.
# Source this; do not execute directly.

red()   { printf '\033[31m%s\033[0m\n' "$*" >&2; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
warn()  { printf '\033[33m%s\033[0m\n' "$*" >&2; }
die()   { red "$*"; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "required tool missing: $1"; }

# Defaults shared across verify scripts — override by env or inventory.
CA_ENDPOINT="${CA_ENDPOINT:-ca.cops.case.edu}"
CA_PORT="${CA_PORT:-443}"
ROOT_PEM="${ROOT_PEM:-/etc/ssl/certs/cops-root-ca.pem}"
DNS_A="${DNS_A:-192.168.223.207}"        # hpc-idm1t default (Option B)
DNS_B="${DNS_B:-192.168.216.41}"         # hpc-idm2t default
DNS_NAMES_DEFAULT="ca.cops.case.edu ca01.cops.case.edu ca02.cops.case.edu pki-db01.cops.case.edu pki-db02.cops.case.edu pki-db03.cops.case.edu pki-lb01.cops.case.edu pki-lb02.cops.case.edu"

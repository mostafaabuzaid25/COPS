#!/usr/bin/env bash
# report-certs.sh — certificate inventory from the CA database (metadata only).
# Run on a host with read access to the step-ca DB (pki-db read replica ok).
# Prints CN / serial / expiry rows — never keys.
set -uo pipefail
need() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }
need psql

DSN="${STEP_DB_DSN:?set STEP_DB_DSN=postgresql://step_ro@<db>:5432/step?sslmode=verify-full (read-only user)}"
psql "$DSN" -At -F'	' -c \
  "SELECT COALESCE(x509_subject,''), COALESCE(x509_serial::text,''), COALESCE(to_char(to_timestamp(x509_not_after),'YYYY-MM-DD\"T\"HH24:MI\"Z\"'),'')
   FROM certificates ORDER BY x509_not_after NULLS LAST;" 2>/dev/null \
  || { echo "query failed — check DSN and that the certificates table name matches your step-ca version" >&2; exit 1; }

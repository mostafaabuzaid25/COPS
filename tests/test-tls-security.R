#!/usr/bin/env Rscript
# Focused unit tests for the Shiny-side trusted-proxy and mTLS registry gate.

stopifnot(requireNamespace("DBI", quietly = TRUE), requireNamespace("RSQLite", quietly = TRUE))
source("R/tls_security.R")

tmp <- tempfile("cops-mtls-test-")
dir.create(tmp, mode = "0700")
on.exit(unlink(tmp, recursive = TRUE, force = TRUE), add = TRUE)
secret_file <- file.path(tmp, "proxy.secret")
writeLines(paste(rep("a", 48), collapse = ""), secret_file)
db <- file.path(tmp, "devices.sqlite")
Sys.setenv(COPS_PROXY_SECRET_FILE = secret_file, DEVICE_REGISTRY = db,
           COPS_TLS_HOSTNAME = "cops.case.edu", COPS_ENV = "production")

con <- DBI::dbConnect(RSQLite::SQLite(), db)
DBI::dbExecute(con, paste(
  "CREATE TABLE devices (device_id TEXT PRIMARY KEY, certificate_serial TEXT UNIQUE,",
  "certificate_fingerprint TEXT, associated_username TEXT, subject_dn TEXT,",
  "issued_at INTEGER, expires_at INTEGER, last_seen INTEGER, status TEXT,",
  "revoked_at INTEGER, revocation_reason TEXT, disabled_at INTEGER)"))
DBI::dbExecute(con, paste(
  "CREATE TABLE device_security_events (event_id INTEGER PRIMARY KEY, event_type TEXT,",
  "event_at INTEGER, enrollment_id TEXT, device_id TEXT, username TEXT,",
  "certificate_serial TEXT, source_ip TEXT, detail TEXT)"))
now <- as.integer(Sys.time())
DBI::dbExecute(con,
  "INSERT INTO devices VALUES ('11111111-1111-1111-1111-111111111111','A1B2','FP','alice','CN=device',:issued,:expires,NULL,'ACTIVE',NULL,NULL,NULL)",
  params = list(issued = now - 60L, expires = now + 3600L))
DBI::dbDisconnect(con)

proxy_secret <- readLines(secret_file, n = 1L)
request <- list(REMOTE_ADDR = "127.0.0.1", HTTP_X_COPS_PROXY_SECRET = proxy_secret,
  HTTP_X_FORWARDED_PROTO = "https", HTTP_X_FORWARDED_HOST = "cops.case.edu",
  HTTP_X_COPS_CLIENT_VERIFY = "SUCCESS", HTTP_X_COPS_CLIENT_SERIAL = "A1:B2",
  HTTP_X_COPS_CLIENT_DN = "CN=device")

# Client-supplied headers do not matter on a direct connection.
forged <- request; forged$REMOTE_ADDR <- "192.0.2.44"; forged$HTTP_X_COPS_PROXY_SECRET <- "client-supplied-fake"
stopifnot(!cops_request_is_secure(forged), !cops_mtls_context(forged)$valid)

# Correct proxy secret, HTTPS host, SUCCESS metadata, and ACTIVE registry row are all required.
Sys.setenv(MTLS_MODE = "enforced")
context <- cops_mtls_context(request)
stopifnot(context$valid, cops_mtls_access_allowed(context),
          identical(context$registry$associated_username, "alice"),
          is.null(context$authenticated_user))

missing <- request; missing$HTTP_X_COPS_CLIENT_VERIFY <- "NONE"; missing$HTTP_X_COPS_CLIENT_SERIAL <- ""
stopifnot(!cops_mtls_context(missing)$valid,
          !cops_mtls_access_allowed(cops_mtls_context(missing)))

unknown <- request; unknown$HTTP_X_COPS_CLIENT_SERIAL <- "FFFF"
stopifnot(!cops_mtls_context(unknown)$valid)

con <- DBI::dbConnect(RSQLite::SQLite(), db)
for (state in c("DISABLED", "REVOKED")) {
  DBI::dbExecute(con, "UPDATE devices SET status=:status WHERE certificate_serial='A1B2'",
                 params = list(status = state))
  stopifnot(!cops_mtls_context(request)$valid)
}
DBI::dbExecute(con, "UPDATE devices SET status='ACTIVE',expires_at=:expires WHERE certificate_serial='A1B2'",
               params = list(expires = now - 1L))
DBI::dbDisconnect(con)
stopifnot(!cops_mtls_context(request)$valid,
          identical(cops_mtls_context(request)$registry_status, "EXPIRED"))

# Audit mode observes missing mTLS without creating a device or user identity.
Sys.setenv(MTLS_MODE = "audit")
audit_context <- cops_mtls_context(missing)
stopifnot(!audit_context$valid, cops_mtls_access_allowed(audit_context))

cat("TLS/mTLS security tests: OK\n")

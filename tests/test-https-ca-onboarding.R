#!/usr/bin/env Rscript
# Public HTTPS root-CA delivery tests. This flow distributes only the public
# server trust root; it never creates a browser key or client certificate.

suppressPackageStartupMessages(library(shiny))
source("R/utils.R")
source("R/site.R")
source("R/auth_config.R")
source("R/auth_identity.R")
source("R/auth_email.R")
source("R/auth_rate_limit.R")
source("R/auth_core.R")
source("R/notification_templates.R")
source("R/zzz_brand_email.R")
source("R/auth_ui.R")

root <- tempfile("cops-ca-onboarding-")
dir.create(root, mode = "0700")
on.exit(unlink(root, recursive = TRUE, force = TRUE), add = TRUE)
key <- file.path(root, "test-root.key")
cert <- file.path(root, "cops-test-root-ca.crt")
leaf_key <- file.path(root, "test-leaf.key")
leaf_csr <- file.path(root, "test-leaf.csr")
leaf_cert <- file.path(root, "test-leaf.crt")
leaf_ext <- file.path(root, "test-leaf.ext")
openssl_bin <- Sys.which("openssl")
stopifnot(nzchar(openssl_bin))
result <- suppressWarnings(system2(openssl_bin, c(
  "req", "-x509", "-newkey", "rsa:2048", "-nodes",
  "-keyout", key, "-out", cert, "-days", "365",
  "-subj", "/O=COPS-Test/CN=COPS-Test-Root-CA",
  "-addext", "keyUsage=critical,keyCertSign,cRLSign"
), stdout = TRUE, stderr = TRUE))
stopifnot(identical(attr(result, "status") %||% 0L, 0L), file.exists(cert))
leaf_request <- suppressWarnings(system2(openssl_bin, c(
  "req", "-newkey", "rsa:2048", "-nodes", "-keyout", leaf_key,
  "-out", leaf_csr, "-subj", "/O=COPS-Test/CN=cops.example.edu"
), stdout = TRUE, stderr = TRUE))
stopifnot(identical(attr(leaf_request, "status") %||% 0L, 0L))
writeLines(c("basicConstraints=critical,CA:FALSE",
             "keyUsage=critical,digitalSignature,keyEncipherment",
             "extendedKeyUsage=serverAuth",
             "subjectAltName=DNS:cops.example.edu"), leaf_ext)
leaf_result <- suppressWarnings(system2(openssl_bin, c(
  "x509", "-req", "-in", leaf_csr, "-CA", cert, "-CAkey", key,
  "-CAcreateserial", "-out", leaf_cert, "-days", "365", "-sha256",
  "-extfile", leaf_ext
), stdout = TRUE, stderr = TRUE))
stopifnot(identical(attr(leaf_result, "status") %||% 0L, 0L), file.exists(leaf_cert))

old_ca <- Sys.getenv("SERVER_CA_CERT", unset = NA_character_)
old_leaf <- Sys.getenv("SERVER_CERT", unset = NA_character_)
old_host <- Sys.getenv("COPS_TLS_HOSTNAME", unset = NA_character_)
on.exit({
  if (is.na(old_ca)) Sys.unsetenv("SERVER_CA_CERT") else Sys.setenv(SERVER_CA_CERT = old_ca)
  if (is.na(old_leaf)) Sys.unsetenv("SERVER_CERT") else Sys.setenv(SERVER_CERT = old_leaf)
  if (is.na(old_host)) Sys.unsetenv("COPS_TLS_HOSTNAME") else Sys.setenv(COPS_TLS_HOSTNAME = old_host)
}, add = TRUE)
Sys.setenv(SERVER_CA_CERT = cert, SERVER_CERT = leaf_cert,
           COPS_TLS_HOSTNAME = "cops.example.edu")

info <- cops_https_root_ca_info()
stopifnot(
  isTRUE(info$available),
  identical(info$path, normalizePath(cert)),
  nchar(info$fingerprint) == 95L,
  grepl("^[0-9A-F]{2}(?::[0-9A-F]{2}){31}$", info$fingerprint, perl = TRUE)
)

wrong_key <- file.path(root, "wrong-root.key")
wrong_cert <- file.path(root, "wrong-root.crt")
wrong_result <- suppressWarnings(system2(openssl_bin, c(
  "req", "-x509", "-newkey", "rsa:2048", "-nodes",
  "-keyout", wrong_key, "-out", wrong_cert, "-days", "365",
  "-subj", "/O=COPS-Test/CN=Wrong-Root-CA",
  "-addext", "keyUsage=critical,keyCertSign,cRLSign"
), stdout = TRUE, stderr = TRUE))
stopifnot(identical(attr(wrong_result, "status") %||% 0L, 0L))
Sys.setenv(SERVER_CA_CERT = wrong_cert)
stopifnot(!isTRUE(cops_https_root_ca_info()$available))
Sys.setenv(SERVER_CA_CERT = cert)

# A self-signed leaf is not a CA and the root certificate itself cannot be
# substituted for the deployed leaf relationship check.
self_leaf_key <- file.path(root, "self-leaf.key")
self_leaf_csr <- file.path(root, "self-leaf.csr")
self_leaf_cert <- file.path(root, "self-leaf.crt")
self_leaf_result <- suppressWarnings(system2(openssl_bin, c(
  "req", "-newkey", "rsa:2048", "-nodes", "-keyout", self_leaf_key,
  "-out", self_leaf_csr, "-subj", "/O=COPS-Test/CN=Not-A-CA"
), stdout = TRUE, stderr = TRUE))
stopifnot(identical(attr(self_leaf_result, "status") %||% 0L, 0L))
self_leaf_result <- suppressWarnings(system2(openssl_bin, c(
  "x509", "-req", "-in", self_leaf_csr, "-signkey", self_leaf_key,
  "-out", self_leaf_cert, "-days", "365", "-sha256", "-extfile", leaf_ext
), stdout = TRUE, stderr = TRUE))
stopifnot(identical(attr(self_leaf_result, "status") %||% 0L, 0L))
Sys.setenv(SERVER_CA_CERT = self_leaf_cert, SERVER_CERT = leaf_cert)
stopifnot(!isTRUE(cops_https_root_ca_info()$available))
Sys.setenv(SERVER_CA_CERT = cert, SERVER_CERT = cert)
stopifnot(!isTRUE(cops_https_root_ca_info()$available))
Sys.setenv(SERVER_CA_CERT = cert, SERVER_CERT = leaf_cert)

mime <- cops_email_mime_message(
  "user@example.edu", "cops@example.edu", "COPS HTTPS CA", "Install CA",
  body_html = "<p>Install CA</p>", attachments = cert,
  message_id = "<ca-onboarding-test@example.edu>"
)
stopifnot(
  grepl("Content-Type: multipart/mixed", mime, fixed = TRUE),
  grepl("Content-Type: application/x-x509-ca-cert", mime, fixed = TRUE),
  grepl(basename(cert), mime, fixed = TRUE),
  !grepl(basename(key), mime, fixed = TRUE)
)

rendered <- cops_notification_render(
  "https_ca_onboarding", cops_https_ca_template_data("testuser", info), html = TRUE)
stopifnot(
  grepl(info$fingerprint, rendered$text, fixed = TRUE),
  grepl(info$fingerprint, rendered$html, fixed = TRUE),
  !grepl("{{", rendered$text, fixed = TRUE),
  !grepl("{{", rendered$html, fixed = TRUE)
)

captured_mail <- NULL
cops_send_email <- function(to, subject, body, from = NULL, body_html = NULL,
                            attachments = NULL) {
  captured_mail <<- list(to = to, subject = subject, body = body,
                         body_html = body_html, attachments = attachments)
  TRUE
}
cops_auth_audit_log <- function(...) invisible(TRUE)
old_test_email <- Sys.getenv("COPS_TEST_EMAIL", unset = NA_character_)
on.exit(if (is.na(old_test_email)) Sys.unsetenv("COPS_TEST_EMAIL") else
  Sys.setenv(COPS_TEST_EMAIL = old_test_email), add = TRUE)
Sys.setenv(COPS_TEST_EMAIL = "allowed-user@example.edu")
stopifnot(
  cops_send_access_approved_email("testuser"),
  identical(captured_mail$to, "allowed-user@example.edu"),
  identical(captured_mail$attachments, normalizePath(cert)),
  grepl(info$fingerprint, captured_mail$body, fixed = TRUE)
)

# Root CA availability must never control the login form. This regression
# protects the server-authenticated TLS boundary from becoming an application
# certificate/public-key gate again.
Sys.setenv(SERVER_CA_CERT = file.path(root, "missing-root-ca.crt"))
login_markup <- htmltools::renderTags(cops_login_ui())$html
Sys.setenv(SERVER_CA_CERT = cert)
ca_markup <- htmltools::renderTags(cops_https_ca_ui())$html
stopifnot(
  grepl("cops_login_username", login_markup, fixed = TRUE),
  grepl("cops_login_password", login_markup, fixed = TRUE),
  !grepl("authenticator", login_markup, ignore.case = TRUE),
  grepl("Sign In", login_markup, fixed = TRUE),
  grepl("Get HTTPS root CA", login_markup, fixed = TRUE),
  !grepl("Access Required", login_markup, fixed = TRUE),
  !grepl("Certificate Public Key", login_markup, fixed = TRUE),
  grepl("Email Root CA", ca_markup, fixed = TRUE),
  !grepl("public key", ca_markup, ignore.case = TRUE)
)

# Allowed and denied requests must return the same public response.
cops_validate_username <- function(username) {
  value <- tolower(trimws(as.character(username)[1L]))
  if (grepl("^[a-z][a-z0-9]{0,15}$", value)) value else NULL
}
cops_rate_limit_https_ca <- function(username, ip) list(allowed = TRUE, remaining = 2L)
cops_server_user_exists <- function(username) TRUE
cops_user_access_state <- function(username, ensure = FALSE) "ALLOWED"
cops_send_https_ca_email <- function(username, reason = "", source_ip = "") TRUE
cops_https_ca_audit <- function(...) invisible(TRUE)
allowed_message <- cops_auth_request_https_ca("testuser", "192.0.2.10")
cops_user_access_state <- function(username, ensure = FALSE) "PENDING"
denied_message <- cops_auth_request_https_ca("testuser", "192.0.2.10")
stopifnot(identical(allowed_message, denied_message))

cat("HTTPS CA onboarding tests: OK\n")

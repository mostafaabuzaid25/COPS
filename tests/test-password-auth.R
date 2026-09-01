# tests/test-password-auth.R — temporary-password and forced-change lifecycle

suppressPackageStartupMessages({
  library(DBI)
  library(RSQLite)
})

source("R/site.R")
source("R/api_client.R")
source("R/auth.R")
source("R/auth_storage.R")
source("R/auth_identity.R")
source("R/auth_config.R")
source("R/auth_sessions.R")
source("R/auth_audit.R")
source("R/utils.R")
source("R/auth_access.R")
source("R/auth_password.R")
source("R/auth_permissions.R")
source("R/auth_rate_limit.R")
source("R/auth_mode.R")
source("R/auth_core.R")

root <- tempfile("cops-password-auth-")
dir.create(root, recursive = TRUE)
on.exit(unlink(root, recursive = TRUE, force = TRUE), add = TRUE)
db_path <- file.path(root, "auth.sqlite")
mode_path <- file.path(root, "auth-mode.json")
writeLines('{"version":1,"mode":"NORMAL"}', mode_path)
Sys.setenv(COPS_AUTH_DB = db_path, COPS_AUTH_MODE_FILE = mode_path,
           COPS_TEST_MODE = "1")

# Prove schema v2 securely removes obsolete TOTP state.
legacy <- DBI::dbConnect(RSQLite::SQLite(), db_path)
DBI::dbExecute(legacy, "CREATE TABLE totp_users (username TEXT PRIMARY KEY, encrypted_secret BLOB)")
DBI::dbExecute(legacy, "INSERT INTO totp_users VALUES ('root', X'01020304')")
DBI::dbExecute(legacy, "CREATE TABLE enrollment_tokens (id TEXT PRIMARY KEY)")
DBI::dbExecute(legacy, "INSERT INTO enrollment_tokens VALUES ('legacy')")
DBI::dbDisconnect(legacy)
cops_auth_init_db()
con <- cops_auth_db()
stopifnot(
  !DBI::dbExistsTable(con, "totp_users"),
  !DBI::dbExistsTable(con, "enrollment_tokens"),
  DBI::dbExistsTable(con, "password_credentials"),
  DBI::dbExistsTable(con, "temporary_password_credentials"),
  DBI::dbExistsTable(con, "password_change_tokens")
)
DBI::dbDisconnect(con)

cops_auth_reset_db()
cops_user_allow("root", actor = "test", reason = "password lifecycle")

delivered_password <- NULL
cops_mail_available <- function() TRUE
cops_send_temporary_password <- function(username, temporary_password,
                                         expiry_min = 30, purpose = "initial") {
  delivered_password <<- temporary_password
  TRUE
}
cops_send_password_changed_email <- function(username, timestamp) TRUE

stopifnot(cops_password_issue_temporary("root", purpose = "initial", actor = "test"))
stopifnot(
  grepl("^[0-9A-F]{8}(?:-[0-9A-F]{8}){3}$", delivered_password, perl = TRUE),
  identical(cops_password_state("root"), "TEMPORARY"),
  cops_session_count("root") == 0L
)
credential <- cops_password_temporary_credential("root")
stopifnot(
  !identical(as.character(credential$password_hash[1L]), delivered_password),
  cops_password_hash_verify(as.character(credential$password_hash[1L]), delivered_password)
)

temporary_login <- cops_auth_login("root", delivered_password,
                                   source_ip = "192.0.2.10", user_agent = "test")
stopifnot(
  is.list(temporary_login),
  identical(temporary_login$status, "password_change_required"),
  cops_session_count("root") == 0L,
  identical(cops_password_policy_error("short", "root"), "Use at least 15 characters"),
  identical(cops_password_policy_error("passwordpassword", "root"), "Choose a less common password")
)

new_password <- "correct horse battery staple"
session_token <- cops_auth_complete_password_change(
  temporary_login$change_token, new_password, new_password,
  source_ip = "192.0.2.10", user_agent = "test"
)
stopifnot(
  is.character(session_token), nchar(session_token) == 64L,
  identical(cops_password_state("root"), "ACTIVE"),
  cops_session_count("root") == 1L,
  identical(cops_password_complete_change(
    temporary_login$change_token, new_password, new_password,
    source_ip = "192.0.2.10"), "Password setup expired; sign in again")
)

normal_login <- cops_auth_login("root", new_password,
                                source_ip = "192.0.2.11", user_agent = "test")
stopifnot(is.character(normal_login), nchar(normal_login) == 64L)
stopifnot(identical(cops_auth_login("root", delivered_password,
                                    source_ip = "192.0.2.12"), "Authentication failed"))

# A mail failure must not overwrite the active verifier or revoke sessions.
active_before_failure <- cops_password_credential("root")
sessions_before_failure <- cops_session_count("root")
cops_send_temporary_password <- function(...) FALSE
stopifnot(inherits(try(cops_password_issue_temporary(
  "root", purpose = "reset", actor = "test"), silent = TRUE), "try-error"))
active_after_failure <- cops_password_credential("root")
stopifnot(
  identical(cops_password_state("root"), "ACTIVE"),
  identical(as.character(active_after_failure$password_hash[1L]),
            as.character(active_before_failure$password_hash[1L])),
  cops_session_count("root") == sessions_before_failure
)
cops_send_temporary_password <- function(username, temporary_password,
                                         expiry_min = 30, purpose = "initial") {
  delivered_password <<- temporary_password
  TRUE
}

# First-time requests never overwrite an established password. A reset request
# keeps the active password and sessions valid until the temporary credential
# is proven and the mandatory password change succeeds.
stopifnot(!cops_password_issue_temporary("root", purpose = "initial", actor = "test"))
sessions_before_reset <- cops_session_count("root")
stopifnot(cops_password_issue_temporary("root", purpose = "reset", actor = "test"))
stopifnot(
  identical(cops_password_state("root"), "ACTIVE"),
  identical(cops_password_temporary_state("root"), "TEMPORARY"),
  cops_session_count("root") == sessions_before_reset,
  is.character(cops_auth_login("root", new_password,
                               source_ip = "192.0.2.13", user_agent = "test"))
)
reset_login <- cops_auth_login("root", delivered_password,
                               source_ip = "192.0.2.14", user_agent = "test")
stopifnot(is.list(reset_login), identical(reset_login$status, "password_change_required"))
replacement_password <- "a different correct horse battery staple"
replacement_session <- cops_auth_complete_password_change(
  reset_login$change_token, replacement_password, replacement_password,
  source_ip = "192.0.2.14", user_agent = "test"
)
stopifnot(
  is.character(replacement_session), nchar(replacement_session) == 64L,
  cops_session_count("root") == 1L,
  identical(cops_auth_login("root", new_password, source_ip = "192.0.2.15"),
            "Authentication failed")
)

cat("password authentication tests: OK\n")

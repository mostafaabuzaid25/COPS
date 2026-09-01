#!/usr/bin/env Rscript

# Offline authentication regression tests. All state and audit output is temp.

expect <- function(value, message) if (!isTRUE(value)) stop(message, call. = FALSE)
expect_equal <- function(actual, expected, message) {
  if (!identical(actual, expected)) {
    stop(message, ": got ", deparse(actual), ", expected ", deparse(expected),
         call. = FALSE)
  }
}
expect_error <- function(expr, pattern, message) {
  error <- tryCatch({ force(expr); NULL }, error = identity)
  expect(inherits(error, "error") && grepl(pattern, conditionMessage(error)), message)
}

test_root <- tempfile("cops-auth-hardening-")
dir.create(test_root, recursive = TRUE, mode = "0700")
Sys.setenv(
  COPS_TEST_MODE = "1",
  COPS_AUTH_DB = file.path(test_root, "auth.sqlite"),
  COPS_AUDIT_LOG = file.path(test_root, "audit.log"),
  COPS_AUTH_MODE_FILE = file.path(test_root, "missing-mode.json"),
  COPS_MASTER_KEY = paste(rep("ab", 32), collapse = "")
)

for (file in c("auth.R", "auth_storage.R", "auth_identity.R", "auth_config.R",
               "auth_master_key.R", "auth_totp.R", "auth_totp_db.R",
               "auth_sessions.R", "auth_audit.R", "auth_access.R",
               "auth_permissions.R", "auth_rate_limit.R", "auth_mode.R",
               "auth_enrollment.R", "mail_discovery.R", "auth_email.R",
               "auth_core.R")) source(file.path("R", file))

cops_auth_reset_db()
cops_user_allow("root", actor = "test")

# Every auth connection waits through short cross-process writer overlap and
# enforces foreign keys. WAL keeps login/session reads available during audit
# and enrollment writes.
pragma_con <- cops_auth_db()
expect_equal(DBI::dbGetQuery(pragma_con, "PRAGMA busy_timeout")[[1]][1], 15000L,
             "auth connections use a bounded SQLite busy timeout")
expect_equal(DBI::dbGetQuery(pragma_con, "PRAGMA foreign_keys")[[1]][1], 1L,
             "auth connections enforce foreign keys")
expect_equal(tolower(DBI::dbGetQuery(pragma_con, "PRAGMA journal_mode")[[1]][1]), "wal",
             "auth database uses WAL mode")
DBI::dbExecute(pragma_con, "BEGIN IMMEDIATE")
child_expr <- paste0(
  'args <- commandArgs(TRUE); setwd(args[1]); source("R/auth_storage.R"); ',
  'con <- cops_auth_db(); on.exit(cops_auth_db_close(con)); ',
  'DBI::dbExecute(con, "UPDATE user_access SET notes = ? WHERE username = ?", ',
  'params = list("child writer completed", "root"))'
)
writer <- processx::process$new(
  "Rscript", c("--vanilla", "-e", child_expr, normalizePath(".")),
  env = c(COPS_AUTH_DB = Sys.getenv("COPS_AUTH_DB")),
  stdout = "|", stderr = "|"
)
Sys.sleep(0.3)
DBI::dbCommit(pragma_con)
DBI::dbDisconnect(pragma_con)
writer$wait(5000)
expect_equal(writer$get_exit_status(), 0L,
             "auth writer waits for a short competing transaction instead of failing locked")

expect(!"*" %in% cops_all_capabilities(), "wildcard is never delegable")
expect_error(cops_user_capabilities_set("root", "*", actor = ""),
             "not delegable", "backend rejects wildcard privilege escalation")
expect_error(cops_user_capabilities_set("root", "made:up", actor = ""),
             "not delegable", "backend rejects arbitrary capability strings")

original_caps <- cops_user_capabilities
cops_user_capabilities <- function(username) {
  if (identical(username, "delegator")) "auth:users:manage" else original_caps(username)
}
expect_error(cops_user_capabilities_set("root", "bmc:power", actor = "delegator"),
             "does not possess", "actor cannot delegate a capability it lacks")
cops_user_capabilities <- original_caps

mailed_token <- ""
cops_mail_available <- function() TRUE
cops_send_access_approved_email <- function(...) TRUE
cops_send_enrollment_token <- function(username, token, ...) {
  mailed_token <<- token
  TRUE
}
cops_send_reset_token <- function(...) TRUE

invite_result <- cops_invitation_create_user("root", actor = "test-admin")
expect(identical(invite_result, TRUE), "user invitation returns only generic success")
expect(nzchar(mailed_token), "enrollment proof is delivered to mocked out-of-band mail")
expect(!identical(invite_result, mailed_token), "plaintext proof is never returned to admin")

secret <- cops_totp_generate_secret()
cops_totp_store("root", secret, actor = "test")
expect_error(cops_invitation_create_user("root", actor = "test-admin"),
             "already enrolled", "invitation cannot rebind an existing authenticator")
expect_equal(cops_auth_complete_enrollment("root", mailed_token,
                                           cops_totp_generate_secret(), "000000"),
             "Invalid or expired enrollment code",
             "enrollment completion cannot overwrite an existing authenticator")

token <- paste(rep("a", 64), collapse = "")
audit_id <- cops_session_audit_id(token)
expect(grepl("^sid_[a-f0-9]{20}$", audit_id), "audit session id is a short digest")
expect(!grepl(token, audit_id, fixed = TRUE), "raw bearer token is absent from audit id")
expect_equal(cops_sanitize_audit_session_id(token), audit_id,
             "raw-token-shaped audit value is automatically sanitized")

# Sliding idle expiry remains bounded by the absolute session lifetime.
created <- 100000
session_token_value <- cops_session_create("root", now = created)
expect(!is.null(cops_session_validate(session_token_value, now = created + 1700)),
       "active session touches before idle timeout")
expect(!is.null(cops_session_validate(session_token_value, now = created + 3400)),
       "idle deadline slides after activity")
expect(is.null(cops_session_validate(session_token_value, now = created + 8 * 3600)),
       "absolute lifetime cannot slide")

# Exact guard binds mode, token owner, and requested user.
cops_auth_mode <- function() "NORMAL"
cops_session_validate <- function(token, ...) list(username = "bob")
cops_is_authorized <- function(username, capability) TRUE
showNotification <- function(...) invisible(NULL)
expect(!cops_guard_capability(TRUE, "alice", "bmc:power", NULL, "token"),
       "token belonging to another user is rejected")
cops_session_validate <- function(token, ...) list(username = "alice")
expect(cops_guard_capability(TRUE, "alice", "bmc:power", NULL, "token"),
       "matching live token/user/capability is accepted")
cops_auth_mode <- function() "LOCKDOWN"
expect(!cops_guard_capability(TRUE, "alice", "bmc:power", NULL, "token"),
       "lockdown rejects an otherwise authorized mutation immediately")

unlink(test_root, recursive = TRUE, force = TRUE)
cat("authentication hardening tests: OK\n")

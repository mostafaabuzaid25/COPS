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
mode_file <- file.path(test_root, "auth-mode.json")
writeLines('{"version":1,"mode":"NORMAL"}', mode_file)
Sys.setenv(
  COPS_AUTH_DB = file.path(test_root, "auth.sqlite"),
  COPS_AUDIT_LOG = file.path(test_root, "audit.log"),
  COPS_AUTH_MODE_FILE = mode_file
)

for (file in c("auth.R", "auth_storage.R", "auth_identity.R", "auth_config.R",
               "auth_sessions.R", "auth_audit.R", "auth_access.R",
               "auth_password.R", "auth_permissions.R", "auth_rate_limit.R", "auth_mode.R",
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

mailed_password <- ""
cops_mail_available <- function() TRUE
cops_send_access_approved_email <- function(...) TRUE
cops_send_temporary_password <- function(username, temporary_password, ...) {
  mailed_password <<- temporary_password
  TRUE
}
cops_send_password_changed_email <- function(...) TRUE

invite_result <- cops_invitation_create_user("root", actor = "test-admin")
expect(identical(invite_result, TRUE), "user invitation returns only generic success")
expect(identical(cops_password_state("root"), "NOT_SET"),
       "invitations grant access only and never issue a credential")

# Root recovery credentials are issued through the protected issuer (the
# same call cops-authctl create-breakglass uses), never via invitations.
stopifnot(cops_password_issue_temporary("root", purpose = "initial", actor = "test-admin"))
expect(nzchar(mailed_password), "temporary password is delivered to mocked out-of-band mail")

temp_login <- cops_auth_login("root", mailed_password)
permanent <- "hardening test permanent password"
cops_auth_complete_password_change(temp_login$change_token, permanent, permanent)
expect(identical(cops_invitation_create_user("root", actor = "test-admin"), TRUE),
       "re-inviting an allowed principal is idempotent and touches no credential")
expect(!cops_password_issue_temporary("root", purpose = "initial", actor = "test-admin"),
       "first-time setup cannot overwrite an existing password")

token <- paste(rep("a", 64), collapse = "")
audit_id <- cops_session_audit_id(token)
expect(grepl("^sid_[a-f0-9]{20}$", audit_id), "audit session id is a short digest")
expect(!grepl(token, audit_id, fixed = TRUE), "raw bearer token is absent from audit id")
expect_equal(cops_sanitize_audit_session_id(token), audit_id,
             "raw-token-shaped audit value is automatically sanitized")

# Sliding idle expiry remains bounded by the absolute session lifetime.
# Generic sessions use auth.session.* (30m idle / 8h absolute); CAS-method
# sessions are the ordinary-user channel under the CAS provider.
created <- 100000
session_token_value <- cops_session_create("alice", auth_method = "cas", now = created)
expect(!is.null(cops_session_validate(session_token_value, now = created + 1700)),
       "active session touches before idle timeout")
expect(!is.null(cops_session_validate(session_token_value, now = created + 3400)),
       "idle deadline slides after activity")
expect(is.null(cops_session_validate(session_token_value, now = created + 8 * 3600)),
       "absolute lifetime cannot slide")

# Root recovery sessions use the tighter auth.root.* window (15m idle / 2h
# absolute) — a stale root session must not linger at generic timeouts.
root_token_value <- cops_session_create("root", now = created)
expect(!is.null(cops_session_validate(root_token_value, now = created + 800)),
       "root session valid inside the 15-minute idle window")
expect(is.null(cops_session_validate(root_token_value, now = created + 1700)),
       "root idle expires at 15 minutes, before the generic 30")
expect(is.null(cops_session_validate(root_token_value, now = created + 2 * 3600)),
       "root absolute lifetime is 2 hours")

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

#!/usr/bin/env Rscript

`%||%` <- function(x, y) if (is.null(x)) y else x
cops_or_dash <- function(x, dash = "") {
  v <- as.character(x)[1L]
  if (length(v) == 0L || is.na(v) || !nzchar(v)) dash else v
}
expect <- function(ok, message) if (!isTRUE(ok)) stop(message, call. = FALSE)

source("R/zz_console.R")

root <- tempfile("cops-console-")
dir.create(root, recursive = TRUE)
token_file <- file.path(root, "tokens")

cops_site <- function() list(
  console_token_file = token_file,
  console_ttl = 300,
  console_log_dir = file.path(root, "logs"),
  fnd = "cops.example.test")
cops_auth_mode <- function() "NORMAL"
cops_is_authorized <- function(actor, capability) identical(actor, "operator")
cops_session_validate <- function(token, touch = FALSE) {
  if (identical(token, "valid-session")) data.frame(username = "operator") else NULL
}
cops_cache_time_machine_active <- function() FALSE
cops_console_cleanup <- function() invisible(NULL)
cops_console_remove_by_node_and_type <- function(node, type) invisible(NULL)
cops_console_start_bmc_web <- function(node, session_id)
  list(token = paste0(session_id, ": invalid-target"), target = "invalid-target")

bad <- tryCatch({
  cops_console_start("node01", "bmc", actor = "operator", auth_session = "")
  FALSE
}, error = function(e) grepl("authenticated session", conditionMessage(e), fixed = TRUE))
expect(bad, "console grant requires an authenticated-session binding")

mismatch <- tryCatch({
  cops_console_start("node01", "bmc", actor = "another-user", auth_session = "valid-session")
  FALSE
}, error = function(e) TRUE)
expect(mismatch, "console grant actor must match authorization and session identity")

grant <- cops_console_start("node01", "bmc", actor = "operator",
                            auth_session = "valid-session")
key <- cops_console_auth_key("valid-session")
expect(grepl(paste0("_s", key, "_"), grant$session_id, fixed = TRUE),
       "websockify grant identifier is bound to the hashed auth session")
expect(file.exists(token_file) && length(readLines(token_file, warn = FALSE)) == 1L,
       "valid console grant is registered")

cops_console_kill_processes <- function(token_line) invisible(NULL)
expect(cops_console_remove_by_auth_session("valid-session"),
       "logout/revocation removes session-bound console grant")
expect(length(readLines(token_file, warn = FALSE)) == 0L,
       "revoked console URL is no longer accepted by websockify")

app <- paste(c(readLines("app.R", warn = FALSE), readLines("R/app_server.R", warn = FALSE)), collapse = "\n")
expect(grepl("cops_clear_sensitive_session_state", app, fixed = TRUE) &&
       grepl('cops_capability_allowed(authenticated, session_user, "sol:interactive"', app,
             fixed = TRUE) &&
       grepl('cops_capability_allowed(authenticated, session_user, "sensors:view"', app,
             fixed = TRUE),
       "logout and stream paths retain exact capability revalidation")
expect(!grepl("Auto-detect if a SOL session already exists", app, fixed = TRUE),
       "node selection cannot auto-attach another operator's SOL pane")

cat("console session security tests: OK\n")

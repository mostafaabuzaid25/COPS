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

# --- tmux socket pinning: a /tmp purge can never orphan console PTYs ---------
source("R/utils.R")

tmdir <- cops_tmux_dir()
expect(nzchar(tmdir) && grepl(root, tmdir, fixed = TRUE),
       "tmux socket dir lives under the configured console_log_dir")
# The contract is "follows console_log_dir", not "is outside /tmp" — in a
# fixture the log dir itself is a tempdir.  What must never happen is the
# tmux-UID default socket under /tmp/tmux-<uid>.
expect(identical(basename(tmdir), "tmux") &&
       !grepl("tmux-[0-9]+", tmdir),
       "tmux socket dir is the COPS-pinned dir, never the /tmp/tmux-<uid> default")

if (nzchar(Sys.which("tmux"))) {
  cops_tmux(c("new-session", "-d", "-s", "cops-sec-probe",
              "-x", "80", "-y", "24", "sleep 30"), wait = TRUE)
  Sys.sleep(0.5)
  rc <- cops_tmux(c("has-session", "-t", "cops-sec-probe"), wait = TRUE)
  expect(identical(as.integer(rc), 0L),
         "pinned tmux socket hosts a spawned console session")
  cops_tmux(c("kill-session", "-t", "cops-sec-probe"), wait = TRUE)
  gone <- cops_tmux(c("has-session", "-t", "cops-sec-probe"), wait = TRUE)
  expect(!identical(as.integer(gone), 0L),
         "pinned socket teardown reaches the same server")
} else {
  message("tmux absent — socket spawn assertions skipped")
}

zsrc <- paste(readLines("R/zz_console.R", warn = FALSE), collapse = "\n")
expect(grepl("TMUX_TMPDIR", zsrc, fixed = TRUE),
       "xterm attach reaches the pinned tmux socket (TMUX_TMPDIR env)")
oobsrc <- paste(readLines("R/services/oob_service.R", warn = FALSE),
                collapse = "\n")
expect(!grepl("mktemp -d /tmp/cops-sol-conf", oobsrc, fixed = TRUE),
       "SOL credential conf is never staged under /tmp")
expect(grepl("conf_parent", oobsrc, fixed = TRUE),
       "SOL launcher stages its conf under console_log_dir")
expect(grepl("session_exited", oobsrc, fixed = TRUE),
       "late ipmiconsole exits are classified instead of a silent pane")
apisrc <- paste(readLines("R/api_client.R", warn = FALSE), collapse = "\n")
expect(!grepl('system2("tmux"', apisrc, fixed = TRUE),
       "every api_client tmux call goes through cops_tmux()")

cat("console session security tests: OK\n")

# R/audit/audit_logger.R — server-side audit logging for API and console events.
#
# Never logs passwords, private keys, tokens, or sensitive command input.
# Administrative actions and console sessions are written to the configured
# COPS audit log (COPS_AUDIT_LOG from cops_site()) via cops_audit_log() if it
# exists, otherwise to the system logger/journal.

#' Log an administrative API action.
#'
#' @param actor   authenticated username
#' @param target  node/cluster/system affected
#' @param operation  short operation name, e.g. "slurm.drain", "bmc.power"
#' @param endpoint   API endpoint or action
#' @param result     "ok" or "error" or "denied"
#' @param detail     optional non-sensitive detail string
#' @param session    optional session/source identifier
cops_audit_api_action <- function(actor, target, operation, endpoint,
                                  result, detail = "", session = "") {
  actor <- as.character(actor)[1L]
  target <- as.character(target)[1L]
  operation <- as.character(operation)[1L]
  endpoint <- as.character(endpoint)[1L]
  result <- as.character(result)[1L]
  detail <- as.character(detail)[1L]
  session <- as.character(session)[1L]
  # Strip anything that might accidentally carry a secret
  detail <- gsub("(?i)(token|password|key|secret)=\\S+", "\\1=<redacted>", detail, perl = TRUE)

  entry <- list(
    timestamp = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    source = "api",
    user = actor,
    session = session,
    target = target,
    operation = operation,
    endpoint = endpoint,
    result = result,
    detail = detail
  )
  cops_write_audit_entry(entry)
}

#' Log an SSH console session lifecycle event.
#'
#' @param actor   authenticated username
#' @param target  hostname/console target
#' @param event   "start", "end", "timeout", "admin_terminate"
#' @param session console session id
#' @param duration_seconds optional session duration
cops_audit_console_event <- function(actor, target, event, session,
                                     duration_seconds = NA_real_) {
  entry <- list(
    timestamp = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    source = "console",
    user = as.character(actor)[1L],
    session = as.character(session)[1L],
    target = as.character(target)[1L],
    operation = as.character(event)[1L],
    endpoint = "console.ssh",
    result = "ok",
    detail = if (is.finite(duration_seconds)) sprintf("duration=%.1fs", duration_seconds) else ""
  )
  cops_write_audit_entry(entry)
}

cops_write_audit_entry <- function(entry) {
  line <- tryCatch(jsonlite::toJSON(entry, auto_unbox = TRUE), error = function(e) "{}")
  # Use the project's existing audit sink when available
  if (exists("cops_audit_log", mode = "function")) {
    tryCatch(cops_audit_log(line), error = function(e) NULL)
  } else {
    tryCatch(cat(line, "\n", sep = "", file = stderr()), error = function(e) NULL)
  }
  invisible(entry)
}

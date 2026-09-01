# =============================================================================
# observability.R — Structured diagnostic logging for the COPS Shiny app
# =============================================================================
#
# This is NOT an audit trail (see R/auth_audit.R for security/authorization
# events).  It is a lightweight, defensive log for startup and runtime
# diagnostics that can be surfaced in the admin console and service logs.
#
# All events are written to a single JSON line file under the COPS log
# directory.  Sensitive data must never be logged here.

site <- if (exists("cops_site")) cops_site() else list()
COPS_DIAG_LOG <- if (!is.null(site$diag_log) && nzchar(as.character(site$diag_log[1]))) {
  as.character(site$diag_log[1])
} else {
  Sys.getenv("COPS_DIAG_LOG",
             file.path(Sys.getenv("COPS_LOG_DIR", "/var/log/cops-hpc-ops"), "diagnostics.jsonl"))
}
COPS_DIAG_THROTTLE <- new.env(parent = emptyenv())

#' Ensure the diagnostic log directory exists.
cops_diag_init <- function() {
  dir <- dirname(COPS_DIAG_LOG)
  tryCatch({
    if (!dir.exists(dir)) dir.create(dir, recursive = TRUE, showWarnings = FALSE)
  }, error = function(e) NULL)
  invisible(NULL)
}

#' Write a structured diagnostic event.
#'
#' @param component   Logical area, e.g. "startup", "config", "rules", "cache".
#' @param event       Short event type, e.g. "snapshot_loaded".
#' @param message     Human-readable message.
#' @param level       "INFO", "WARN", "ERROR".
#' @param details     Named list of non-sensitive scalar context.
#' @param dedupe_key  Optional process-local key used to suppress repeated
#'                    identical operational noise.
#' @param min_interval Minimum seconds between writes for dedupe_key.
cops_diag_log <- function(component, event, message, level = "INFO", details = list(),
                          dedupe_key = NULL, min_interval = 0) {
  if (!nzchar(COPS_DIAG_LOG)) return(invisible(NULL))
  interval <- suppressWarnings(as.numeric(min_interval)[1L])
  if (is.na(interval) || interval < 0) interval <- 0
  if (!is.null(dedupe_key) && length(dedupe_key) == 1L &&
      nzchar(as.character(dedupe_key)) && interval > 0) {
    key <- as.character(dedupe_key)
    now_numeric <- as.numeric(Sys.time())
    previous <- if (exists(key, envir = COPS_DIAG_THROTTLE, inherits = FALSE)) {
      get(key, envir = COPS_DIAG_THROTTLE, inherits = FALSE)
    } else 0
    if (is.numeric(previous) && now_numeric - previous < interval) {
      return(invisible(NULL))
    }
    assign(key, now_numeric, envir = COPS_DIAG_THROTTLE)
  }
  cops_diag_init()
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  line <- jsonlite::toJSON(list(
    ts = now,
    level = toupper(level),
    component = component,
    event = event,
    message = message,
    details = details
  ), auto_unbox = TRUE, null = "null")
  tryCatch(
    cat(line, "\n", file = COPS_DIAG_LOG, append = TRUE),
    error = function(e) NULL
  )
  invisible(NULL)
}

#' Read recent diagnostic events.
#'
#' @param n  Maximum number of recent lines to return.
#' @return data.frame of parsed diagnostic events, or empty data frame.
cops_diag_read <- function(n = 50L) {
  if (!file.exists(COPS_DIAG_LOG)) {
    return(data.frame(ts = character(0), level = character(0), component = character(0),
                      event = character(0), message = character(0), stringsAsFactors = FALSE))
  }
  lines <- tryCatch(tail(readLines(COPS_DIAG_LOG, warn = FALSE), n), error = function(e) character(0))
  if (length(lines) == 0) {
    return(data.frame(ts = character(0), level = character(0), component = character(0),
                      event = character(0), message = character(0), stringsAsFactors = FALSE))
  }
  rows <- lapply(lines, function(l) {
    tryCatch(jsonlite::fromJSON(l, simplifyVector = TRUE), error = function(e) NULL)
  })
  rows <- Filter(Negate(is.null), rows)
  if (length(rows) == 0) {
    return(data.frame(ts = character(0), level = character(0), component = character(0),
                      event = character(0), message = character(0), stringsAsFactors = FALSE))
  }
  df <- do.call(rbind, lapply(rows, as.data.frame, stringsAsFactors = FALSE))
  rownames(df) <- NULL
  df[, c("ts", "level", "component", "event", "message"), drop = FALSE]
}

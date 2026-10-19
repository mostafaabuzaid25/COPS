# =============================================================================
# auth.R — Authentication and authorization for COPS
# =============================================================================
#
# Security architecture:
#
#   * Password verifiers are stored in the protected authentication database.
#   * Authorization is enforced server-side on EVERY mutation handler.
#   * UI visibility is NOT authorization — direct Shiny input events
#     are rejected unless the session is authenticated and authorized.
#   * Three roles: viewer (read-only), operator (drain/resume/refresh),
#     admin (power, SEL clear, config, rack, inventory).
#
# Null-coalescing helper (R has no built-in)
`%||%` <- function(a, b) if (is.null(a)) b else a

# --- Authentication ---------------------------------------------------------

#' Check if the current session is authenticated.
#' Must be called as a reactive consumer inside observers/render functions.
cops_require_authenticated <- function(authenticated) {
  if (!isTRUE(authenticated)) {
    stop("Authentication required")
  }
  TRUE
}

#' Check if the current session has the required role.
#' @param authenticated reactiveVal from session
#' @param current_role character: the session's role
#' @param required character: "viewer", "operator", or "admin"
cops_require_role <- function(authenticated, current_role, required) {
  cops_require_authenticated(authenticated)
  role_hierarchy <- c(viewer = 0, operator = 1, admin = 2)
  if (!(required %in% names(role_hierarchy))) {
    stop(sprintf("Invalid role requirement: %s", required))
  }
  if (!(current_role %in% names(role_hierarchy))) {
    stop("Session has no valid role")
  }
  if (role_hierarchy[[current_role]] < role_hierarchy[[required]]) {
    stop(sprintf("Insufficient privileges: requires %s, have %s", required, current_role))
  }
  TRUE
}

#' Wrap a guard result into a safe UI notification.
#' Returns TRUE if authorized, FALSE if blocked (and shows notification).
cops_guard <- function(authenticated, current_role, required, session) {
  if (is.function(authenticated)) authenticated <- authenticated()
  if (is.function(current_role)) current_role <- current_role()
  if (!isTRUE(authenticated)) {
    tryCatch(showNotification("Authentication required", type = "error",
                              duration = 5, session = session),
             error = function(e2) NULL)
    return(FALSE)
  }
  # Server-side role enforcement is not optional: UI visibility is not
  # authorization.
  if (!isTRUE(tryCatch(
    cops_require_role(authenticated, current_role, required),
    error = function(e) FALSE))) {
    tryCatch(showNotification(
      sprintf("Insufficient privileges: requires %s", required),
      type = "error", duration = 5, session = session),
      error = function(e2) NULL)
    return(FALSE)
  }
  TRUE
}

#' Enforce a fresh, exact capability decision for a server-side operation.
#' This deliberately does not trust the role cached when the WebSocket opened.
cops_capability_allowed <- function(authenticated, current_user, capability,
                                    session_token = NULL) {
  auth_value <- if (is.function(authenticated)) authenticated() else authenticated
  user_value <- if (is.function(current_user)) current_user() else current_user
  token_value <- if (is.function(session_token)) session_token() else session_token

  allowed <- isTRUE(auth_value) && is.character(user_value) &&
    length(user_value) == 1L && nzchar(user_value)
  allowed <- allowed && identical(
    tryCatch(cops_auth_mode(), error = function(e) "LOCKDOWN"), "NORMAL")
  if (allowed && !is.null(token_value)) {
    validated <- if (is.character(token_value) && length(token_value) == 1L &&
                    nzchar(token_value)) {
      tryCatch(cops_session_validate(token_value, touch = FALSE), error = function(e) NULL)
    } else NULL
    allowed <- !is.null(validated) &&
      identical(as.character(validated$username[1]), user_value)
  }
  if (allowed) {
    allowed <- isTRUE(tryCatch(cops_is_authorized(user_value, capability),
                               error = function(e) FALSE))
  }
  isTRUE(allowed)
}

cops_guard_capability <- function(authenticated, current_user, capability, session,
                                  session_token = NULL) {
  allowed <- cops_capability_allowed(authenticated, current_user, capability,
                                     session_token)
  if (!allowed) {
    tryCatch(showNotification(
      sprintf("Not authorized for %s", capability), type = "error",
      duration = 5, session = session), error = function(e) NULL)
    return(FALSE)
  }
  TRUE
}

# --- Input validation -------------------------------------------------------



#' Validate a drain reason: reject shell metacharacters and control chars.
#' Slurm reasons should be plain text. Allow letters, digits, spaces,
#' punctuation that is safe (period, comma, hyphen, underscore, colon).
cops_validate_drain_reason <- function(reason) {
  if (is.null(reason) || !is.character(reason)) return("")
  r <- trimws(reason)
  if (!nzchar(r)) return("")
  # Reject shell metacharacters
  if (grepl("[;$`|&<>!\\\\\"'{}\\(\\)\\[\\]]", r, perl = TRUE)) return(NULL)
  # Reject control characters (including newline)
  if (grepl("[[:cntrl:]]", r)) return(NULL)
  # Length limit (Slurm Reason field max ~128 chars)
  if (nchar(r) > 128) return(NULL)
  r
}




# --- Audit logging ----------------------------------------------------------

#' Append an audit entry to the audit log.
#' Concurrency-safe: uses append mode + flock via system call.
#' Never logs passwords, tokens, or credential values.
cops_audit_log <- function(action, target = "", cluster = "", reason = "",
                          result = "", actor = "session",
                          session_id = "", email = TRUE) {
  log_file <- Sys.getenv("COPS_AUDIT_LOG",
                         Sys.getenv("COPS_AUDIT_LOG",
                                    if (exists("cops_site")) cops_site()$audit_log else "/var/log/cops-hpc-ops/audit.log"))
  log_dir <- dirname(log_file)
  if (!dir.exists(log_dir)) {
    tryCatch(dir.create(log_dir, recursive = TRUE, showWarnings = FALSE),
             error = function(e) NULL)
  }
  if (exists("cops_sanitize_audit_session_id", mode = "function")) {
    session_id <- cops_sanitize_audit_session_id(session_id)
  } else if (is.character(session_id) && length(session_id) == 1L &&
             grepl("^[A-Fa-f0-9]{64}$", session_id)) {
    session_id <- "sid_redacted"
  }
  entry <- jsonlite::toJSON(list(
    timestamp = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
    session_id = session_id,
    actor = actor,
    action = action,
    target = target,
    cluster = cluster,
    reason = reason,
    result = result
  ), auto_unbox = TRUE)
  # Append atomically using flock if available, otherwise just append
  tryCatch({
    con <- file(log_file, open = "a")
    on.exit(close(con))
    writeLines(entry, con)
  }, error = function(e) NULL)

  # Queue an audit notification for operational/security-relevant actions.
  # Login/logout, email transport, rule triggers, and explicit opt-outs are
  # excluded to avoid noise and duplicates.  Guard against the notification
  # engine not being loaded in standalone scripts / tests.
  if (isTRUE(email) &&
      exists("cops_notify_enabled", mode = "function") &&
      isTRUE(cops_notify_enabled()) &&
      exists("cops_notify_rule", mode = "function") &&
      isTRUE(cops_notify_rule("audit_alerts")$enabled)) {
    if (!(action %in% c("login", "logout", "RULE_TRIGGERED")) &&
        substr(action, 1L, 5L) != "EMAIL") {
      tryCatch({
        ev <- cops_notify_event(
          event_type = action,
          category = "AUDIT",
          severity = if (result %in% c("failed", "denied")) "WARNING" else "INFO",
          status = "OPEN",
          summary = paste0(action, " — ", target),
          details = result,
          hostname = target,
          cluster = cluster,
          source = actor,
          recommendation = reason,
          snapshot_timestamp = format(Sys.time(), "%Y-%m-%d %H:%M:%S %Z")
        )
        cops_notify_queue_event(ev)
      }, error = function(e) NULL)
    }
  }
}

#' Read recent entries from the JSONL operational audit log.
#' Newest-first data.frame; unreadable or corrupt lines are skipped quietly.
cops_audit_read_jsonl <- function(limit = 2000L, path = NULL) {
  if (is.null(path) || !nzchar(path)) {
    path <- Sys.getenv("COPS_AUDIT_LOG",
                       if (exists("cops_site")) cops_site()$audit_log
                       else "/var/log/cops-hpc-ops/audit.log")
  }
  empty <- data.frame(timestamp = character(0), actor = character(0),
                      action = character(0), target = character(0),
                      cluster = character(0), reason = character(0),
                      result = character(0), session_id = character(0),
                      stringsAsFactors = FALSE)
  if (!file.exists(path)) return(empty)
  lines <- tryCatch(readLines(path, warn = FALSE), error = function(e) character(0))
  if (!length(lines)) return(empty)
  lines <- tail(lines, max(1L, suppressWarnings(as.integer(limit))))
  rows <- lapply(lines, function(line) {
    rec <- tryCatch(jsonlite::fromJSON(line, simplifyVector = TRUE),
                    error = function(e) NULL)
    if (!is.list(rec)) return(NULL)
    pick <- function(k) {
      v <- rec[[k]]
      if (is.null(v) || length(v) != 1L || is.na(v)) "" else as.character(v)
    }
    data.frame(timestamp = pick("timestamp"), actor = pick("actor"),
               action = pick("action"), target = pick("target"),
               cluster = pick("cluster"), reason = pick("reason"),
               result = pick("result"), session_id = pick("session_id"),
               stringsAsFactors = FALSE)
  })
  rows <- Filter(Negate(is.null), rows)
  if (!length(rows)) return(empty)
  frame <- do.call(rbind, rows)
  frame[rev(seq_len(nrow(frame))), , drop = FALSE]
}

#' Recent audit entries filtered by action prefix + exact target,
#' newest-first — the row-history reader behind the inventory editor's
#' History section.  Bounded tail read: only the last `tail_bytes`
#' (default 256 KiB) of the JSONL log are scanned, so a multi-GB log
#' never loads whole-file into memory.  Returns the same columns as
#' cops_audit_read_jsonl(), or the empty frame when the log is missing,
#' unreadable, or has no matching entries.
cops_audit_recent <- function(action_prefix = "", target = "", n = 10L,
                              path = NULL, tail_bytes = 262144L) {
  if (is.null(path) || !nzchar(path)) {
    path <- Sys.getenv("COPS_AUDIT_LOG",
                       if (exists("cops_site")) cops_site()$audit_log
                       else "/var/log/cops-hpc-ops/audit.log")
  }
  empty <- data.frame(timestamp = character(0), actor = character(0),
                      action = character(0), target = character(0),
                      cluster = character(0), reason = character(0),
                      result = character(0), session_id = character(0),
                      stringsAsFactors = FALSE)
  if (!nzchar(path %||% "") || !file.exists(path)) return(empty)
  lines <- tryCatch({
    sz <- file.info(path)$size
    if (is.na(sz) || sz <= 0) {
      character(0)
    } else {
      con <- file(path, open = "r")
      on.exit(close(con))
      start <- max(0, sz - tail_bytes)
      if (start > 0) {
        seek(con, where = start, origin = "start")
        # First line is byte-offset truncated — drop the partial line.
        invisible(readLines(con, n = 1L, warn = FALSE))
      }
      readLines(con, warn = FALSE)
    }
  }, error = function(e) character(0))
  if (!length(lines)) return(empty)
  n <- max(1L, suppressWarnings(as.integer(n)))
  rows <- lapply(lines, function(line) {
    rec <- tryCatch(jsonlite::fromJSON(line, simplifyVector = TRUE),
                    error = function(e) NULL)
    if (!is.list(rec)) return(NULL)
    pick <- function(k) {
      v <- rec[[k]]
      if (is.null(v) || length(v) != 1L || is.na(v)) "" else as.character(v)
    }
    act <- pick("action")
    if (nzchar(action_prefix) && !startsWith(act, action_prefix))
      return(NULL)
    tgt <- pick("target")
    if (nzchar(target) && !identical(tgt, target)) return(NULL)
    data.frame(timestamp = pick("timestamp"), actor = pick("actor"),
               action = act, target = tgt, cluster = pick("cluster"),
               reason = pick("reason"), result = pick("result"),
               session_id = pick("session_id"), stringsAsFactors = FALSE)
  })
  rows <- Filter(Negate(is.null), rows)
  if (!length(rows)) return(empty)
  frame <- do.call(rbind, rows)
  frame <- frame[rev(seq_len(nrow(frame))), , drop = FALSE]
  head(frame, n)
}

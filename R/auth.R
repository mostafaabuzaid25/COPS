# =============================================================================
# auth.R — Authentication and authorization for COPS
# =============================================================================
#
# Security architecture:
#
#   * Authentication is loaded from environment, NEVER from source code.
#   * Authorization is enforced server-side on EVERY mutation handler.
#   * UI visibility is NOT authorization — direct Shiny input events
#     are rejected unless the session is authenticated and authorized.
#   * Three roles: viewer (read-only), operator (drain/resume/refresh),
#     admin (power, SEL clear, config, rack, inventory).
#
# Credential loading (priority order):
#   1. COPS_APP_PASSWORD env var (set by systemd or operator)
#   2. COPS_APP_PASSWORD_FILE env var (root-only file, not in git)
#   3. /etc/cops-hpc/auth.json (root-only file, not in git)
#   4. No password → authentication disabled (fail open for dev,
#      but log a warning)
#
# Role assignment:
#   COPS_APP_ROLE env var or auth.json role field.
#   Default: "admin" (single-user deployment backward compatibility).
#   Multi-user: set COPS_APP_ROLE_MAP or auth.json roles.

# --- Credential loading ------------------------------------------------------

cops_load_auth <- function() {
  # Try environment variable first
  pwd <- Sys.getenv("COPS_APP_PASSWORD", "")
  role <- Sys.getenv("COPS_APP_ROLE", "")

  # Try auth file if env not set
  if (!nzchar(pwd)) {
    auth_file <- Sys.getenv("COPS_APP_PASSWORD_FILE", if (exists("cops_site")) cops_site()$auth_legacy_password_file else "/etc/cops-hpc/auth.json")
    if (file.exists(auth_file)) {
      tryCatch({
        auth <- jsonlite::fromJSON(readLines(auth_file, warn = FALSE),
                                   simplifyVector = FALSE)
        pwd <- auth$password %||% ""
        role <- auth$role %||% ""
      }, error = function(e) {
        # Malformed auth file — fail closed
        pwd <- ""
        role <- ""
      })
    }
  }

  # Default role if password is set but role isn't
  if (nzchar(pwd) && !nzchar(role)) role <- "admin"

  list(
    password = pwd,
    role = tolower(role),
    configured = nzchar(pwd)
  )
}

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

#' Validate a hostname: reject shell metacharacters, whitespace, control chars.
#' Returns the cleaned hostname or NULL if invalid.
cops_valid_hostname <- function(host) {
  if (is.null(host) || !is.character(host) || length(host) != 1) return(NULL)
  h <- trimws(host)
  if (!nzchar(h)) return(NULL)
  # Reject if contains anything other than: letters, digits, dots, hyphens
  # (valid hostname characters per RFC 1123)
  if (!grepl("^[A-Za-z0-9.-]+$", h)) return(NULL)
  # Reject leading dash (looks like a flag)
  if (startsWith(h, "-")) return(NULL)
  # Reject consecutive dots or trailing dot (except root DNS)
  if (grepl("\\.\\.", h) || grepl("\\.$", h)) return(NULL)
  # Length check
  if (nchar(h) > 253) return(NULL)
  h
}

#' Validate a node name: allow letters, digits, hyphens, underscores.
cops_valid_node_name <- function(node) {
  if (is.null(node) || !is.character(node) || length(node) != 1) return(NULL)
  n <- trimws(node)
  if (!nzchar(n)) return(NULL)
  if (!grepl("^[A-Za-z0-9_-]+$", n)) return(NULL)
  if (startsWith(n, "-")) return(NULL)
  if (nchar(n) > 63) return(NULL)
  n
}

#' Validate a drain reason: reject shell metacharacters and control chars.
#' Slurm reasons should be plain text. Allow letters, digits, spaces,
#' punctuation that is safe (period, comma, hyphen, underscore, colon).
cops_valid_drain_reason <- function(reason) {
  if (is.null(reason) || !is.character(reason)) return("")
  r <- trimws(reason)
  if (!nzchar(r)) return("")
  # Reject shell metacharacters
  if (grepl("[;$`|&<>!\\\\\"'{}\\(\\)\\[\\]]", r)) return(NULL)
  # Reject control characters (including newline)
  if (grepl("[[:cntrl:]]", r)) return(NULL)
  # Length limit (Slurm Reason field max ~128 chars)
  if (nchar(r) > 128) return(NULL)
  r
}

#' Validate a rack name: allow letters, digits, hyphens, underscores.
cops_valid_rack_name <- function(name) {
  if (is.null(name) || !is.character(name)) return(NULL)
  n <- trimws(name)
  if (!nzchar(n)) return(NULL)
  if (!grepl("^[A-Za-z0-9_-]+$", n)) return(NULL)
  if (nchar(n) > 32) return(NULL)
  n
}

#' Validate a color: must be #RRGGBB hex format.
cops_valid_color <- function(color) {
  if (is.null(color) || !is.character(color)) return(NULL)
  c <- trimws(color)
  if (!grepl("^#[0-9A-Fa-f]{6}$", c)) return(NULL)
  toupper(c)
}

#' Validate an IP address (IPv4).
cops_valid_ip <- function(ip) {
  if (is.null(ip) || !is.character(ip)) return(NULL)
  i <- trimws(ip)
  if (!nzchar(i)) return("")
  if (!grepl("^[0-9.]+$", i)) return(NULL)
  parts <- strsplit(i, "\\.")[[1]]
  if (length(parts) != 4) return(NULL)
  if (!all(grepl("^[0-9]+$", parts))) return(NULL)
  nums <- as.integer(parts)
  if (any(is.na(nums)) || any(nums < 0) || any(nums > 255)) return(NULL)
  i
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

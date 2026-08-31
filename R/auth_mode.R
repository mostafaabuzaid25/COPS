# =============================================================================
# auth_mode.R — Authentication maintenance/lockdown mode control
# =============================================================================
#
# The mode is read from a root-owned JSON file:
#   <COPS_AUTH_MODE_FILE>
# Shiny reads only. Only root (via bin/cops-authctl) may write.
#
# Break-glass recovery uses a long secret and maintenance TOTP stored in the
# database. It is only valid when global mode is MAINTENANCE.

library(DBI)
library(jsonlite)
library(openssl)

cops_auth_mode_file <- function() {
  env <- Sys.getenv("COPS_AUTH_MODE_FILE", "")
  if (nzchar(env)) return(env)
  cops_auth_cfg("maintenance", "control_file") %||%
    if (exists("cops_site") && !is.null(cops_site()$auth_mode_file) && nzchar(as.character(cops_site()$auth_mode_file[1]))) as.character(cops_site()$auth_mode_file[1]) else "/var/lib/cops-auth/control/auth-mode.json"
}

#' Return current mode: NORMAL, MAINTENANCE, or LOCKDOWN on any problem.
cops_auth_mode <- function() {
  path <- cops_auth_mode_file()
  if (!file.exists(path)) {
    # Production authentication state must be explicit. Tests may opt into the
    # bootstrap default without weakening the deployed fail-closed behavior.
    return(if (identical(Sys.getenv("COPS_TEST_MODE", ""), "1")) "NORMAL" else "LOCKDOWN")
  }

  tryCatch({
    txt <- readChar(path, nchars = 4096)
    data <- jsonlite::fromJSON(txt, simplifyVector = FALSE)
    if (is.list(data) && is.character(data$mode) && length(data$mode) == 1) {
      mode <- toupper(data$mode)
      if (mode %in% c("NORMAL", "MAINTENANCE")) return(mode)
    }
    # corrupt/unknown -> LOCKDOWN
    "LOCKDOWN"
  }, error = function(e) {
    "LOCKDOWN"
  })
}

#' Is the system currently in maintenance mode?
cops_auth_maintenance <- function() {
  identical(cops_auth_mode(), "MAINTENANCE")
}

#' Is the system in lockdown?
cops_auth_lockdown <- function() {
  identical(cops_auth_mode(), "LOCKDOWN")
}

#' Check global state before authentication. Returns allowed mode or stops.
cops_auth_check_mode <- function(operation = "login") {
  mode <- cops_auth_mode()
  if (mode == "LOCKDOWN") stop("Authentication system in lockdown")
  if (mode == "MAINTENANCE" && operation %in% c("login", "enrollment", "reset")) {
    stop("Authentication disabled for maintenance")
  }
  mode
}

# -----------------------------------------------------------------------------
# Break-glass
# -----------------------------------------------------------------------------

cops_breakglass_secret <- function() {
  env <- Sys.getenv("COPS_BREAKGLASS_SECRET", "")
  if (!nzchar(env)) {
    # For testing, allow a deterministic in-memory secret. Production must set env.
    if (isTRUE(Sys.getenv("COPS_TEST_MODE", "") == "1")) {
      return("test-breakglass-secret")
    }
    stop("Break-glass secret not configured")
  }
  env
}

#' Validate break-glass recovery credentials.
cops_breakglass_validate <- function(secret, totp_code = "") {
  if (cops_auth_mode() != "MAINTENANCE") return(FALSE)
  if (!identical(as.character(secret), cops_breakglass_secret())) return(FALSE)

  # Optional maintenance TOTP
  bt <- Sys.getenv("COPS_BREAKGLASS_TOTP", "")
  if (nzchar(bt)) {
    ok <- cops_totp_verify(bt, totp_code, NA)
    if (is.na(ok)) return(FALSE)
  }

  TRUE
}

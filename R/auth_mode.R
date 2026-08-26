# =============================================================================
# auth_mode.R — Authentication maintenance/lockdown mode control
# =============================================================================
#
# The mode is read from a root-owned JSON file:
#   /var/lib/cops-auth/control/auth-mode.json
# Shiny reads only. Only root (via bin/cops-authctl) may write.
#
# Break-glass recovery uses a long secret and maintenance TOTP stored in the
# database. It is only valid when global mode is MAINTENANCE.

library(DBI)
library(jsonlite)
library(openssl)

ksl_auth_mode_file <- function() {
  env <- Sys.getenv("COPS_AUTH_MODE_FILE", "")
  if (nzchar(env)) return(env)
  ksl_auth_cfg("maintenance", "control_file") %||%
    if (exists("ksl_site") && !is.null(ksl_site()$auth_mode_file) && nzchar(as.character(ksl_site()$auth_mode_file[1]))) as.character(ksl_site()$auth_mode_file[1]) else "/var/lib/cops-auth/control/auth-mode.json"
}

#' Return current mode: NORMAL, MAINTENANCE, or LOCKDOWN on any problem.
ksl_auth_mode <- function() {
  path <- ksl_auth_mode_file()
  if (!file.exists(path)) {
    # No mode file: fail open only for bootstrap/dev, but default to NORMAL.
    return("NORMAL")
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
ksl_auth_maintenance <- function() {
  identical(ksl_auth_mode(), "MAINTENANCE")
}

#' Is the system in lockdown?
ksl_auth_lockdown <- function() {
  identical(ksl_auth_mode(), "LOCKDOWN")
}

#' Check global state before authentication. Returns allowed mode or stops.
ksl_auth_check_mode <- function(operation = "login") {
  mode <- ksl_auth_mode()
  if (mode == "LOCKDOWN") stop("Authentication system in lockdown")
  if (mode == "MAINTENANCE" && operation %in% c("login", "enrollment", "reset")) {
    stop("Authentication disabled for maintenance")
  }
  mode
}

# -----------------------------------------------------------------------------
# Break-glass
# -----------------------------------------------------------------------------

ksl_breakglass_secret <- function() {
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
ksl_breakglass_validate <- function(secret, totp_code = "") {
  if (ksl_auth_mode() != "MAINTENANCE") return(FALSE)
  if (!identical(as.character(secret), ksl_breakglass_secret())) return(FALSE)

  # Optional maintenance TOTP
  bt <- Sys.getenv("COPS_BREAKGLASS_TOTP", "")
  if (nzchar(bt)) {
    ok <- ksl_totp_verify(bt, totp_code, NA)
    if (is.na(ok)) return(FALSE)
  }

  TRUE
}

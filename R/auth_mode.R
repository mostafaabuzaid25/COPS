# =============================================================================
# auth_mode.R — Authentication maintenance/lockdown mode control
# =============================================================================
#
# The mode is read from a root-owned JSON file:
#   <COPS_AUTH_MODE_FILE>
# Shiny reads only. Only root (via bin/cops-authctl) may write.
#
# Break-glass recovery uses a long root-managed secret. It is only valid when
# global mode is MAINTENANCE and is never part of normal user authentication.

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
    # Production authentication state must be explicit: a missing control
    # file fails closed.  Test harnesses write an explicit NORMAL file into
    # their isolated COPS_AUTH_MODE_FILE — there is no env-var bypass.
    return("LOCKDOWN")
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
    # The break-glass secret is operator-managed configuration.  Tests set
    # COPS_BREAKGLASS_SECRET explicitly; there is no implicit default.
    stop("Break-glass secret not configured")
  }
  env
}

#' Validate break-glass recovery credentials.
cops_breakglass_validate <- function(secret) {
  if (cops_auth_mode() != "MAINTENANCE") return(FALSE)
  cops_constant_time_eq(as.character(secret), cops_breakglass_secret())
}

# -----------------------------------------------------------------------------
# Authentication provider selection (cas | local)
# -----------------------------------------------------------------------------
#
# Provider state is deliberately separate from the operational mode file:
# maintenance/lockdown describe service availability, while the provider
# selects the credential channel. The provider file is root-owned and only
# writable via bin/cops-authctl; Shiny reads only.

cops_auth_provider_file <- function() {
  env <- Sys.getenv("COPS_AUTH_PROVIDER_FILE", "")
  if (nzchar(env)) return(env)
  file.path(dirname(cops_auth_mode_file()), "auth-provider.json")
}

#' Effective authentication provider: "cas" or "local".
#'
#' The root-owned control file overrides the configured default. A missing
#' file falls back to auth.mode in config/auth.yml. Unknown or corrupt
#' content fails closed to "cas" — never to password authentication.
cops_auth_provider <- function() {
  path <- cops_auth_provider_file()
  if (!file.exists(path)) return(cops_auth_provider_configured())
  provider <- tryCatch({
    data <- jsonlite::fromJSON(
      readChar(path, nchars = 4096), simplifyVector = FALSE)
    tolower(as.character(data$provider %||% "")[1L] %||% "")
  }, error = function(e) "")
  if (!provider %in% c("cas", "local")) {
    warning(sprintf("Invalid provider state '%s' in %s — failing closed to 'cas'",
                    provider, path))
    return("cas")
  }
  provider
}

#' Is a session authenticated by `auth_method` still permitted under the
#' current provider policy?
#'
#'   * "password" sessions are valid only for configured local principals
#'     (root recovery) — in any provider mode.
#'   * "cas" sessions are valid only while the provider is CAS.
#'   * Legacy/unknown methods fail closed.
#'
#' Local mode never enables ordinary password sessions — it selects root
#' recovery only.
cops_auth_method_permitted <- function(auth_method, username) {
  method <- tolower(as.character(auth_method %||% "")[1L] %||% "")
  if (identical(method, "password")) {
    return(isTRUE(cops_auth_password_permitted(username)))
  }
  if (identical(method, "cas")) {
    return(identical(cops_auth_provider(), "cas"))
  }
  FALSE
}

# =============================================================================
# auth_config.R — COPS authentication/access configuration
# =============================================================================
#
# Loads config/auth.yml (if present) with safe defaults.
# No secrets are stored here.

<<<<<<< HEAD
=======
library(config)

>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
ksl_auth_config_path <- function() {
  file.path("config", "auth.yml")
}

#' Load COPS authentication configuration with safe defaults.
ksl_auth_config <- function() {
  path <- ksl_auth_config_path()
  defaults <- list(
    auth = list(
      institutional_domain = "case.edu",
      access_policy = list(
        mode = "approval_required",
        default_state = "PENDING"
      ),
      identity = list(
        getent_path = "/usr/bin/getent",
        id_path = "/usr/bin/id"
      ),
      enrollment = list(
        default_token_minutes = 10,
        min_token_minutes = 5,
        max_token_minutes = 60,
        max_attempts = 5,
        resend_cooldown_seconds = 60,
        setup_session_minutes = 5
      ),
      totp = list(
        digits = 6,
        period_seconds = 30,
        algorithm = "sha1",
        allowed_skew_steps = 1
      ),
      session = list(
        idle_timeout_minutes = 30,
        absolute_timeout_hours = 8
      ),
      mail = list(
        discovery_enabled = TRUE,
        prefer_local_sendmail = TRUE,
        allow_configured_smtp = TRUE
      ),
      storage = list(
        sqlite_path = "/var/lib/cops-auth/auth.sqlite",
        master_key_path = "/etc/cops-auth/master.key"
      ),
      maintenance = list(
        control_file = "/var/lib/cops-auth/control/auth-mode.json"
      ),
      rate_limit = list(
        login_window_seconds = 300,
        login_max_attempts = 10,
        token_window_seconds = 600,
        token_max_attempts = 20
      )
    )
  )

  if (file.exists(path)) {
    tryCatch({
      cfg <- config::get(file = path)
      # merge defaults under 'auth'
      if (!is.null(cfg$auth)) {
        for (nm in names(defaults$auth)) {
          if (is.null(cfg$auth[[nm]])) cfg$auth[[nm]] <- defaults$auth[[nm]]
        }
      } else {
        cfg <- defaults
      }
      cfg
    }, error = function(e) {
      warning("Failed to load config/auth.yml, using defaults: ", conditionMessage(e))
      defaults
    })
  } else {
    defaults
  }
}

#' Convenience accessors.
ksl_auth_cfg <- function(...) {
  cfg <- ksl_auth_config()
  v <- cfg$auth
  for (k in c(...)) {
    if (is.null(v)) return(NULL)
    v <- v[[k]]
  }
  v
}

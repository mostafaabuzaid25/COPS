# =============================================================================
# auth_config.R — COPS authentication/access configuration
# =============================================================================
#
# Loads config/auth.yml (if present) with safe defaults.
# No secrets are stored here.

cops_auth_config_path <- function() {
  file.path("config", "auth.yml")
}

#' Load COPS authentication configuration with safe defaults.
cops_auth_config <- function() {
  path <- cops_auth_config_path()
  site <- if (exists("cops_site")) cops_site() else list()
  defaults <- list(
    auth = list(
      institutional_domain = if (!is.null(site$institutional_domain) && nzchar(as.character(site$institutional_domain[1]))) as.character(site$institutional_domain[1]) else "example.edu",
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
        sendmail_path = "/usr/sbin/sendmail"
      ),
      storage = list(
        sqlite_path = if (!is.null(site$auth_db) && nzchar(as.character(site$auth_db[1]))) as.character(site$auth_db[1]) else "/var/lib/cops-auth/auth.sqlite",
        master_key_path = if (!is.null(site$master_key) && nzchar(as.character(site$master_key[1]))) as.character(site$master_key[1]) else "/etc/cops-auth/master.key"
      ),
      maintenance = list(
        control_file = if (!is.null(site$auth_mode_file) && nzchar(as.character(site$auth_mode_file[1]))) as.character(site$auth_mode_file[1]) else "/var/lib/cops-auth/control/auth-mode.json"
      ),
      permissions = list(
        superusers = unlist(strsplit(if (!is.null(site$superusers) && nzchar(as.character(site$superusers[1]))) as.character(site$superusers[1]) else "root,admin", "[,[:space:]]+"))
      ),
      rate_limit = list(
        login_window_seconds = 300,
        login_max_attempts = 10,
        token_window_seconds = 600,
        token_max_attempts = 20,
        https_ca_window_seconds = 600,
        https_ca_max_attempts = 3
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
cops_auth_cfg <- function(...) {
  cfg <- cops_auth_config()
  v <- cfg$auth
  for (k in c(...)) {
    if (is.null(v)) return(NULL)
    v <- v[[k]]
  }
  v
}

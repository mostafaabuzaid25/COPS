# =============================================================================
# auth_config.R — COPS authentication/access configuration
# =============================================================================
#
# Loads config/auth.yml (if present) with safe defaults.
# No secrets are stored here.

cops_auth_config_path <- function() {
  file.path("config", "auth.yml")
}

# One-slot memo for the merged auth config.  cops_auth_config() is read on
# every authenticated request (provider check, session timeouts, superuser
# list, local-user list) and the uncached path rebuilds the ~40-field
# defaults list plus a YAML parse each time.  The memo keys on the config
# file's (mtime, size, existence) AND the resolved cops_site() object —
# site values are interpolated into the defaults — so an auth.yml edit or
# a rebuilt site config invalidates on the very next call.  There is no
# TTL lag: every call stats the file.
.cops_auth_config_memo <- new.env(parent = emptyenv())

#' Load COPS authentication configuration with safe defaults.
cops_auth_config <- function() {
  path <- cops_auth_config_path()
  site <- if (exists("cops_site")) cops_site() else list()
  stamp <- tryCatch({
    fi <- file.info(path)
    if (isTRUE(!is.na(fi$isdir) && fi$isdir) || is.na(fi$mtime)) "absent"
    else paste(format(fi$mtime, "%Y-%m-%dT%H:%M:%OS6Z", tz = "UTC"),
               fi$size, sep = "|")
  }, error = function(e) "stat-error")
  hit <- .cops_auth_config_memo$v
  if (!is.null(hit) && identical(hit$stamp, stamp) &&
      identical(hit$path, path) && identical(hit$site, site))
    return(hit$cfg)
  cfg <- cops_auth_config_build(path, site)
  .cops_auth_config_memo$v <- list(path = path, stamp = stamp,
                                   site = site, cfg = cfg)
  cfg
}

#' Build the merged auth config (uncached — see cops_auth_config()).
cops_auth_config_build <- function(path = cops_auth_config_path(),
                                   site = if (exists("cops_site"))
                                     cops_site() else list()) {
  domain <- if (!is.null(site$institutional_domain) && nzchar(as.character(site$institutional_domain[1]))) as.character(site$institutional_domain[1]) else "example.edu"
  defaults <- list(
    auth = list(
      institutional_domain = domain,
      mode = "cas",
      cas = list(
        enabled = TRUE,
        protocol = "3.0",
        # The CWRU CAS endpoint is a compat default for the case.edu
        # deployment profile only — any other domain must configure
        # auth.cas.base_url explicitly (validated while CAS is enabled).
        base_url = if (identical(domain, "case.edu"))
          "https://login.case.edu/cas" else "",
        login_path = "/login",
        validation_path = "/p3/serviceValidate",
        logout_path = "/logout",
        service_url = "",
        username_attribute = "user",
        username_case = "lower",
        require_linux_identity = TRUE,
        require_cops_approval = TRUE,
        auto_provision_access = FALSE,
        tls_verify = TRUE,
        connect_timeout_seconds = 5,
        request_timeout_seconds = 10,
        clock_skew_seconds = 30
      ),
      local = list(
        enabled = TRUE,
        allowed_users = "root",
        password_login_for_other_users = FALSE,
        password_enrollment_enabled = FALSE,
        password_reset_enabled = FALSE,
        root_password_hash_file = "/etc/cops/auth/root-password",
        root_requires_linux_identity = FALSE
      ),
      mode_switch = list(
        enabled = TRUE,
        allowed_actor = "root",
        require_root_reauthentication = TRUE,
        audit_changes = TRUE,
        preserve_user_permissions = TRUE,
        preserve_user_access_states = TRUE,
        revoke_sessions_on_switch = TRUE,
        fallback_on_cas_failure = FALSE
      ),
      authorization = list(
        require_approved_user = TRUE,
        default_access_state = "PENDING",
        require_linux_identity_for_cas = TRUE,
        preserve_role_assignments = TRUE,
        preserve_group_mappings = TRUE,
        preserve_individual_grants = TRUE,
        deny_banned_users = TRUE,
        deny_users_without_capabilities = TRUE,
        # The application is staff-only: capabilities that are exclusively
        # cluster-scoped (cluster:<name>:view/operate — end-user access to
        # one cluster's nodes) do not grant entry.  At least one staff
        # capability is required; the wildcard always qualifies.
        deny_cluster_scoped_only = TRUE
      ),
      root = list(
        enabled = TRUE,
        username = "root",
        login_path = "/auth/root",
        require_explicit_login = TRUE,
        max_failed_attempts = 5,
        lockout_minutes = 15,
        session_idle_timeout_minutes = 15,
        session_absolute_timeout_hours = 2,
        log_all_authentication_events = TRUE
      ),
      audit = list(
        enabled = TRUE,
        log_login_success = TRUE,
        log_login_failures = TRUE,
        log_mode_changes = TRUE,
        log_permission_denials = TRUE,
        redact_cas_tickets = TRUE,
        redact_session_tokens = TRUE,
        redact_passwords = TRUE
      ),
      access_policy = list(
        mode = "approval_required",
        default_state = "PENDING"
      ),
      identity = list(
        getent_path = "/usr/bin/getent",
        id_path = "/usr/bin/id"
      ),
      invitations = list(
        default_expiry_minutes = 10
      ),
      password = list(
        min_length = 15,
        max_length = 1024,
        temporary_minutes = 30,
        change_session_minutes = 5,
        blocklist = character(0)
      ),
      session = list(
        idle_timeout_minutes = 30,
        absolute_timeout_hours = 8,
        revalidate_every_seconds = 15,
        rotate_on_login = TRUE,
        revoke_on_user_ban = TRUE,
        revoke_on_mode_change = TRUE,
        secure_cookies = TRUE,
        http_only_cookies = TRUE,
        same_site = "Lax"
      ),
      mail = list(
        sendmail_path = "/usr/sbin/sendmail"
      ),
      storage = list(
        sqlite_path = if (!is.null(site$auth_db) && nzchar(as.character(site$auth_db[1]))) as.character(site$auth_db[1]) else "/var/lib/cops-auth/auth.sqlite"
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

# Backward-compatible shim for tests/callers that replace the loader.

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

# -----------------------------------------------------------------------------
# Schema validation and provider selection
# -----------------------------------------------------------------------------

#' Validate the merged auth configuration. Returns list(ok, errors, warnings)
#' — callers decide whether to warn (startup) or refuse (CLI/test).
cops_auth_validate_config <- function(cfg = cops_auth_config()) {
  errors <- character(0); warnings_out <- character(0)
  a <- cfg$auth %||% list()
  bad <- function(msg) errors <<- c(errors, msg)
  wrn <- function(msg) warnings_out <<- c(warnings_out, msg)

  mode <- tolower(as.character(a$mode %||% "")[1L] %||% "")
  if (!mode %in% c("cas", "local")) {
    bad(sprintf("auth.mode must be 'cas' or 'local', got '%s' — provider fails closed to 'cas'", mode))
  }

  cas <- a$cas %||% list()
  base <- as.character(cas$base_url %||% "")[1L]
  if (isTRUE(cas$enabled) && identical(mode, "cas")) {
    if (!nzchar(base) || !grepl("^https://[^/[:space:]]+", base)) {
      bad("auth.cas.base_url must be an absolute https:// URL while CAS mode is enabled")
    }
    for (p in c("login_path", "validation_path")) {
      v <- as.character(cas[[p]] %||% "")[1L]
      if (!grepl("^/", v)) bad(sprintf("auth.cas.%s must start with '/'", p))
    }
    su <- as.character(cas$service_url %||% "")[1L]
    if (nzchar(su) && !grepl("^https://", su)) {
      bad("auth.cas.service_url must be https:// when set")
    }
    for (t in c("connect_timeout_seconds", "request_timeout_seconds")) {
      v <- suppressWarnings(as.numeric(cas[[t]] %||% 0))
      if (!is.finite(v) || v <= 0 || v > 120) bad(sprintf("auth.cas.%s must be a positive number of seconds (<=120)", t))
    }
    if (!isTRUE(cas$tls_verify)) {
      wrn("auth.cas.tls_verify is FALSE — CAS ticket validation will not verify the server certificate")
    }
    if (!isTRUE(cas$require_linux_identity)) {
      wrn("auth.cas.require_linux_identity is FALSE — CAS users without Linux accounts may be considered")
    }
    if (isTRUE(cas$auto_provision_access)) {
      wrn("auth.cas.auto_provision_access is TRUE — CAS users self-provision; verify this is intended")
    }
  }

  local <- a$local %||% list()
  allowed <- unlist(local$allowed_users %||% character(0))
  if (isTRUE(local$enabled) && !length(allowed)) {
    bad("auth.local.allowed_users must not be empty while local auth is enabled")
  }
  if (isTRUE(local$password_login_for_other_users)) {
    wrn("auth.local.password_login_for_other_users is TRUE — ordinary users may use local passwords")
  }

  sess <- a$session %||% list()
  ss <- as.character(sess$same_site %||% "")[1L]
  if (nzchar(ss) && !ss %in% c("Strict", "Lax", "None")) {
    bad(sprintf("auth.session.same_site must be Strict, Lax or None, got '%s'", ss))
  }

  ms <- a$mode_switch %||% list()
  if (isTRUE(ms$fallback_on_cas_failure)) {
    bad("auth.mode_switch.fallback_on_cas_failure must be false — CAS outage must not silently enable local passwords")
  }

  root <- a$root %||% list()
  for (t in c("max_failed_attempts", "lockout_minutes")) {
    v <- suppressWarnings(as.numeric(root[[t]] %||% 0))
    if (!is.finite(v) || v <= 0) bad(sprintf("auth.root.%s must be a positive number", t))
  }

  list(ok = !length(errors), errors = errors, warnings = warnings_out)
}

#' The provider the static configuration selects. Security-critical:
#' anything unrecognized fails closed to "cas" — never to passwords.
cops_auth_provider_configured <- function() {
  mode <- tolower(as.character(cops_auth_cfg("mode") %||% "")[1L] %||% "")
  if (!mode %in% c("cas", "local")) {
    warning(sprintf("Invalid auth.mode '%s' — provider fails closed to 'cas'", mode))
    return("cas")
  }
  mode
}

#' Users allowed to authenticate with a local COPS password in ANY mode.
cops_auth_local_users <- function() {
  u <- unlist(cops_auth_cfg("local", "allowed_users") %||% character(0))
  u <- cops_or_dash(u, character(0))
  if (!length(u)) {
    # Fail closed to the root recovery principal only.
    u <- as.character(cops_auth_cfg("root", "username") %||% "root")
  }
  unique(tolower(trimws(as.character(u))))
}

cops_auth_is_local_user <- function(username) {
  tolower(as.character(username)[1L] %||% "") %in% cops_auth_local_users()
}

#' Is local password login structurally permitted at all? The
#' password_login_for_other_users flag can widen the principal set; the
#' default YAML keeps it root-only.
cops_auth_password_permitted <- function(username) {
  if (!isTRUE(cops_auth_cfg("local", "enabled"))) return(FALSE)
  if (isTRUE(cops_auth_cfg("local", "password_login_for_other_users"))) return(TRUE)
  cops_auth_is_local_user(username)
}

#' Audit toggle for auth.audit.* flags (all default TRUE — redaction is
#' never disabled by config).
cops_auth_audit_enabled <- function(key) {
  isTRUE(cops_auth_cfg("audit", key) %||% TRUE)
}

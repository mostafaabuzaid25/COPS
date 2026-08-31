# =============================================================================
# auth_core.R — High-level COPS authentication/authorization orchestration
# =============================================================================

library(DBI)

#' Constant-time string comparison to prevent timing attacks.
#' Compares two character strings in constant time regardless of content.
cops_constant_time_eq <- function(a, b) {
  if (is.null(a) || is.null(b)) return(FALSE)
  a <- as.character(a)
  b <- as.character(b)
  if (length(a) != 1 || length(b) != 1) return(FALSE)
  if (nchar(a) != nchar(b)) return(FALSE)
  # XOR each character; if all zeros, strings are equal.
  chars_a <- utf8ToInt(a)
  chars_b <- utf8ToInt(b)
  if (length(chars_a) != length(chars_b)) return(FALSE)
  result <- 0L
  for (i in seq_along(chars_a)) {
    result <- bitwOr(result, bitwXor(chars_a[i], chars_b[i]))
  }
  result == 0L
}

#' Initialise the auth database on app start.
cops_auth_bootstrap_admins <- function() {
  # Bootstrap is a first-install operation only.  Never reinterpret the
  # configured bootstrap list as a standing override: doing so would silently
  # undo an administrator's later ban or pending decision on every app start.
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  existing <- DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM user_access")
  if (nrow(existing) != 1L || as.integer(existing$n[1]) != 0L) return(invisible(FALSE))

  admins <- Sys.getenv("COPS_BOOTSTRAP_ADMINS",
                       if (exists("cops_site")) cops_site()$bootstrap_admins else "root")
  for (u in unlist(strsplit(admins, "[,[:space:]]+"))) {
    u <- cops_validate_username(u)
    if (!is.null(u) && cops_server_user_exists(u)) {
      if (cops_user_access_state(u) != "ALLOWED") {
        cops_user_allow(u, actor = "system", reason = "bootstrap administrator")
      }
    }
  }
  invisible(TRUE)
}

cops_auth_init <- function() {
  cops_auth_init_db()
  # Load the master key from the secure file. Do NOT store it in an
  # environment variable — env vars are visible via /proc/<pid>/environ.
  # The key is loaded on demand by cops_load_master_key() from
  # /etc/cops-auth/master.key (mode 0600, root only).
  cops_load_master_key(allow_test_gen = identical(Sys.getenv("COPS_TEST_MODE", ""), "1"))
  cops_auth_bootstrap_admins()
  TRUE
}

#' Full login flow: returns session token or a character error message.
cops_auth_login <- function(username, totp_code, source_ip = "", user_agent = "") {
  u <- cops_validate_username(username)

  # 1. Global mode
  mode_error <- tryCatch({
    cops_auth_check_mode("login")
    NULL
  }, error = function(e) as.character(e$message))
  if (!is.null(mode_error)) return(mode_error)

  # Apply both source-IP and username rate limits before any Linux/SSSD lookup.
  rate_user <- if (is.null(u)) "invalid" else u
  rl <- cops_rate_limit_login(rate_user, source_ip)
  if (!isTRUE(rl$allowed)) return("Too many attempts; try again later")
  if (is.null(u)) return("Authentication failed")

  # 2. Linux user exists?
  if (!cops_server_user_exists(u)) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "no_linux_user",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 3. COPS access state
  state <- cops_user_access_state(u)
  if (state == "BANNED") {
    cops_auth_audit_log("USER_ACCESS_DENIED", target_user = u, result = "banned",
                       source_ip = source_ip)
    return("Authentication failed")
  }
  if (state != "ALLOWED") {
    cops_auth_audit_log("USER_ACCESS_DENIED", target_user = u, result = state,
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 4. TOTP
  if (!cops_totp_is_enrolled(u)) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "totp_not_enrolled",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  if (!cops_totp_verify_user(u, totp_code)) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "totp_invalid",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 5. Groups / capabilities
  if (length(cops_user_capabilities(u)) == 0) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "no_capabilities",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 6. Create session
  raw <- cops_session_create(u, source_ip = source_ip, user_agent = user_agent,
                            auth_method = "totp")

  cops_auth_audit_log("LOGIN_SUCCESS", target_user = u, result = "success",
                     source_ip = source_ip,
                     session_id = cops_session_audit_id(raw))
  raw
}

#' Resolve the session role string (viewer/operator/admin) from capabilities.
cops_capabilities_to_role <- function(caps) {
  if (length(caps) == 1 && caps == "*") return("admin")
  if (any(c("node:drain", "node:resume", "collection:run") %in% caps)) return("operator")
  "viewer"
}

#' Full authorisation decision for a backend operation.
cops_is_authorized <- function(username, capability) {
  if (is.null(username) || !nzchar(username)) return(FALSE)
  state <- cops_user_access_state(username)
  if (state != "ALLOWED") return(FALSE)
  if (!cops_server_user_exists(username)) return(FALSE)
  if (!cops_totp_is_enrolled(username)) return(FALSE)  # redundant if session validated
  cops_authorize(username, capability)
}

#' Request enrollment/reset without revealing account state to the browser.
cops_auth_request_enrollment <- function(username, purpose = "enrollment", source_ip = "") {
  public_result <- "REQUEST_ACCEPTED"
  u <- cops_validate_username(username)
  rate_user <- if (is.null(u)) "invalid" else u

  mode_error <- tryCatch({
    cops_auth_check_mode(purpose)
    NULL
  }, error = function(e) as.character(e$message))
  if (!is.null(mode_error)) return(mode_error)

  rl <- cops_rate_limit_enrollment(rate_user, source_ip)
  if (!isTRUE(rl$allowed)) return(public_result)
  if (is.null(u)) return(public_result)

  if (!cops_server_user_exists(u)) {
    cops_auth_audit_log("ENROLLMENT_REQUEST", target_user = u, actor = u,
                       result = "denied", reason = "no_linux_user", source_ip = source_ip)
    return(public_result)
  }

  state <- cops_user_access_state(u, actor = u, ensure = TRUE)

  if (state == "BANNED") {
    cops_auth_audit_log("ENROLLMENT_REQUEST", target_user = u, actor = u,
                       result = "denied", reason = "banned", source_ip = source_ip)
    return(public_result)
  }

  if (purpose == "reset" && state != "ALLOWED") {
    cops_auth_audit_log("ENROLLMENT_REQUEST", target_user = u, actor = u,
                       result = "denied", reason = "not_allowed_for_reset", source_ip = source_ip)
    return(public_result)
  }

  # For enrollment requests from users who are not yet allowed, record a
  # self-service pending request and send a confirmation email.
  if (purpose == "enrollment" && state != "ALLOWED") {
    cops_user_access_set(u, "PENDING", actor = u, reason = "Self-service access request")
    cops_auth_audit_log("ACCESS_REQUESTED", target_user = u, actor = u,
                       result = "pending", source_ip = source_ip)
    tryCatch(cops_send_access_pending_email(u), error = function(e) FALSE)
    return(public_result)
  }

  # Proof of account ownership is always delivered out of band.  The plaintext
  # token must never be returned to an unauthenticated browser.
  tryCatch({
    cops_enrollment_token_create(u, purpose = purpose, actor = u, send_email = TRUE)
    public_result
  }, error = function(e) {
    cops_auth_audit_log("ENROLLMENT_REQUEST", target_user = u, actor = u,
                        result = "failure", reason = "delivery_failed",
                        source_ip = source_ip)
    public_result
  })
}

#' Request delivery of the public HTTPS root CA.
#'
#' The response is deliberately generic so this unauthenticated endpoint does
#' not reveal whether a Linux account exists or is allowed in COPS.
cops_auth_request_https_ca <- function(username, source_ip = "") {
  u <- cops_validate_username(username)
  rate_user <- if (is.null(u)) "invalid" else u
  limited <- cops_rate_limit_https_ca(rate_user, source_ip)
  message <- paste(
    "If this Linux username is allowed, the COPS HTTPS root CA was sent",
    "to its institutional email address."
  )
  if (!isTRUE(limited$allowed)) {
    cops_https_ca_audit("HTTPS_CA_DELIVERY_RATE_LIMITED", rate_user,
                        "rate_limited", source_ip = source_ip)
    return(message)
  }

  if (is.null(u) || !cops_server_user_exists(u) ||
      !identical(cops_user_access_state(u, ensure = FALSE), "ALLOWED")) {
    cops_https_ca_audit("HTTPS_CA_DELIVERY_DENIED", rate_user,
                        "not_allowed", source_ip = source_ip)
    return(message)
  }

  cops_send_https_ca_email(u, reason = "self_service", source_ip = source_ip)
  message
}

#' Complete enrollment: verify token, store TOTP.
cops_auth_complete_enrollment <- function(username, token, totp_secret, totp_code, source_ip = "") {
  mode_error <- tryCatch({
    cops_auth_check_mode("enrollment")
    NULL
  }, error = function(e) as.character(e$message))
  if (!is.null(mode_error)) return(mode_error)

  u <- cops_validate_username(username)
  if (is.null(u)) return("Invalid or expired enrollment code")

  state <- cops_user_access_state(u)
  if (state != "ALLOWED") return("Invalid or expired enrollment code")
  if (isTRUE(cops_totp_is_enrolled(u))) {
    return("Invalid or expired enrollment code")
  }

  if (!cops_enrollment_token_verify(u, token, purpose = "enrollment")) {
    return("Invalid or expired enrollment code")
  }

  # verify the first code with the supplied secret
  if (!cops_totp_verify(totp_secret, totp_code, NA_integer_)) {
    return("Invalid authenticator code")
  }

  cops_totp_store(u, totp_secret)
  cops_auth_audit_log("TOTP_SETUP_STARTED", target_user = u, result = "success",
                     source_ip = source_ip)
  "OK"
}

#' Complete reset: verify token, reset TOTP, store new.
cops_auth_complete_reset <- function(username, token, new_totp_secret, new_totp_code, source_ip = "") {
  mode_error <- tryCatch({
    cops_auth_check_mode("reset")
    NULL
  }, error = function(e) as.character(e$message))
  if (!is.null(mode_error)) return(mode_error)

  u <- cops_validate_username(username)
  if (is.null(u)) return("Invalid or expired reset code")

  state <- cops_user_access_state(u)
  if (state != "ALLOWED") return("Invalid or expired reset code")

  if (!cops_enrollment_token_verify(u, token, purpose = "reset")) {
    return("Invalid or expired reset code")
  }

  if (!cops_totp_verify(new_totp_secret, new_totp_code, NA_integer_)) {
    return("Invalid authenticator code")
  }

  cops_totp_reset(u)
  cops_totp_store(u, new_totp_secret)
  cops_auth_audit_log("TOTP_RESET_SUCCESS", target_user = u, result = "success",
                     source_ip = source_ip)
  "OK"
}

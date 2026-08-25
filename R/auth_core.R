# =============================================================================
# auth_core.R — High-level COPS authentication/authorization orchestration
# =============================================================================

library(DBI)

#' Constant-time string comparison to prevent timing attacks.
#' Compares two character strings in constant time regardless of content.
ksl_constant_time_eq <- function(a, b) {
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
ksl_auth_bootstrap_admins <- function() {
  admins <- Sys.getenv("COPS_BOOTSTRAP_ADMINS",
                       if (exists("ksl_site")) ksl_site()$bootstrap_admins else "root")
  for (u in unlist(strsplit(admins, "[,[:space:]]+"))) {
    u <- ksl_validate_username(u)
    if (!is.null(u) && ksl_server_user_exists(u)) {
      if (ksl_user_access_state(u) != "ALLOWED") {
        ksl_user_allow(u, actor = "system", reason = "bootstrap administrator")
      }
    }
  }
}

ksl_auth_init <- function() {
  ksl_auth_init_db()
  # Load the master key from the secure file. Do NOT store it in an
  # environment variable — env vars are visible via /proc/<pid>/environ.
  # The key is loaded on demand by ksl_load_master_key() from
  # /etc/cops-auth/master.key (mode 0600, root only).
  ksl_load_master_key(allow_test_gen = TRUE)
  ksl_auth_bootstrap_admins()
  TRUE
}

#' Full login flow: returns session token or a character error message.
ksl_auth_login <- function(username, totp_code, source_ip = "", user_agent = "") {
  u <- ksl_validate_username(username)
  if (is.null(u)) return("Authentication failed")

  # 1. Global mode
  tryCatch(ksl_auth_check_mode("login"), error = function(e) return(as.character(e$message)))

  # 2. Linux user exists?
  if (!ksl_server_user_exists(u)) {
    ksl_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "no_linux_user",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 3. Rate limit
  rl <- ksl_rate_limit_login(u, source_ip)
  if (!isTRUE(rl$allowed)) return("Too many attempts; try again later")

  # 4. COPS access state
  state <- ksl_user_access_state(u)
  if (state == "BANNED") {
    ksl_auth_audit_log("USER_ACCESS_DENIED", target_user = u, result = "banned",
                       source_ip = source_ip)
    return("Authentication failed")
  }
  if (state != "ALLOWED") {
    ksl_auth_audit_log("USER_ACCESS_DENIED", target_user = u, result = state,
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 5. TOTP
  if (!ksl_totp_is_enrolled(u)) {
    ksl_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "totp_not_enrolled",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  if (!ksl_totp_verify_user(u, totp_code)) {
    ksl_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "totp_invalid",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 6. Groups / capabilities
  if (length(ksl_user_capabilities(u)) == 0) {
    ksl_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "no_capabilities",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 7. Create session
  raw <- ksl_session_create(u, source_ip = source_ip, user_agent = user_agent,
                            auth_method = "totp")

  ksl_auth_audit_log("LOGIN_SUCCESS", target_user = u, result = "success",
                     source_ip = source_ip, session_id = raw)
  raw
}

#' Resolve the session role string (viewer/operator/admin) from capabilities.
ksl_capabilities_to_role <- function(caps) {
  if (length(caps) == 1 && caps == "*") return("admin")
  if (any(c("node:drain", "node:resume", "collection:run") %in% caps)) return("operator")
  "viewer"
}

#' Full authorisation decision for a backend operation.
ksl_is_authorized <- function(username, capability) {
  if (is.null(username) || !nzchar(username)) return(FALSE)
  state <- ksl_user_access_state(username)
  if (state != "ALLOWED") return(FALSE)
  if (!ksl_server_user_exists(username)) return(FALSE)
  if (!ksl_totp_is_enrolled(username)) return(FALSE)  # redundant if session validated
  ksl_authorize(username, capability)
}

#' Request enrollment/reset. Returns token, PENDING_APPROVAL, or error.
ksl_auth_request_enrollment <- function(username, purpose = "enrollment", source_ip = "") {
  u <- ksl_validate_username(username)
  if (is.null(u)) return("Invalid username")

  tryCatch(ksl_auth_check_mode(purpose), error = function(e) return(as.character(e$message)))

  if (!ksl_server_user_exists(u)) {
    ksl_auth_audit_log("ENROLLMENT_REQUEST", target_user = u, actor = u,
                       result = "denied", reason = "no_linux_user", source_ip = source_ip)
    return("Linux account not found")
  }

  rl <- ksl_rate_limit_enrollment(source_ip)
  if (!isTRUE(rl$allowed)) return("Too many enrollment requests")

  state <- ksl_user_access_state(u, actor = u, ensure = TRUE)

  if (state == "BANNED") {
    ksl_auth_audit_log("ENROLLMENT_REQUEST", target_user = u, actor = u,
                       result = "denied", reason = "banned", source_ip = source_ip)
    return("Account is banned")
  }

  if (purpose == "reset" && state != "ALLOWED") {
    ksl_auth_audit_log("ENROLLMENT_REQUEST", target_user = u, actor = u,
                       result = "denied", reason = "not_allowed_for_reset", source_ip = source_ip)
    return("COPS access not available for reset")
  }

  # For enrollment requests from users who are not yet allowed, record a
  # self-service pending request and send a confirmation email.
  if (purpose == "enrollment" && state != "ALLOWED") {
    ksl_user_access_set(u, "PENDING", actor = u, reason = "Self-service access request")
    ksl_auth_audit_log("ACCESS_REQUESTED", target_user = u, actor = u,
                       result = "pending", source_ip = source_ip)
    if (isTRUE(ksl_send_access_pending_email(u))) {
      return("PENDING_APPROVAL")
    }
    return("Request recorded; mail not sent")
  }

  # Allowed enrollment/reset: create and email a one-time token.
  tryCatch({
    token <- ksl_enrollment_token_create(u, purpose = purpose, actor = u)
    token
  }, error = function(e) {
    as.character(conditionMessage(e))
  })
}

#' Complete enrollment: verify token, store TOTP.
ksl_auth_complete_enrollment <- function(username, token, totp_secret, totp_code, source_ip = "") {
  u <- ksl_validate_username(username)
  if (is.null(u)) return("Invalid username")

  state <- ksl_user_access_state(u)
  if (state != "ALLOWED") return("COPS access not available")

  if (!ksl_enrollment_token_verify(u, token, purpose = "enrollment")) {
    return("Invalid or expired enrollment code")
  }

  # verify the first code with the supplied secret
  if (!ksl_totp_verify(totp_secret, totp_code, NA_integer_)) {
    return("Invalid authenticator code")
  }

  ksl_totp_store(u, totp_secret)
  ksl_auth_audit_log("TOTP_SETUP_STARTED", target_user = u, result = "success",
                     source_ip = source_ip)
  "OK"
}

#' Complete reset: verify token, reset TOTP, store new.
ksl_auth_complete_reset <- function(username, token, new_totp_secret, new_totp_code, source_ip = "") {
  u <- ksl_validate_username(username)
  if (is.null(u)) return("Invalid username")

  state <- ksl_user_access_state(u)
  if (state != "ALLOWED") return("COPS access not available")

  if (!ksl_enrollment_token_verify(u, token, purpose = "reset")) {
    return("Invalid or expired reset code")
  }

  if (!ksl_totp_verify(new_totp_secret, new_totp_code, NA_integer_)) {
    return("Invalid authenticator code")
  }

  ksl_totp_reset(u)
  ksl_totp_store(u, new_totp_secret)
  ksl_auth_audit_log("TOTP_RESET_SUCCESS", target_user = u, result = "success",
                     source_ip = source_ip)
  "OK"
}

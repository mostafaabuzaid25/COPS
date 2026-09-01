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
  cops_auth_bootstrap_admins()
  TRUE
}

#' Full login flow: returns session token or a character error message.
cops_auth_login <- function(username, password, source_ip = "", user_agent = "") {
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

  # 4. Password credential. Temporary passwords can only open the mandatory
  # password-change screen; they never create an application session.
  verified <- cops_password_verify_user(u, password)
  if (!isTRUE(verified$ok)) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u,
                       result = paste0("password_", cops_or_dash(verified$reason, "invalid")),
                       source_ip = source_ip)
    return("Authentication failed")
  }

  if (isTRUE(verified$must_change)) {
    change_token <- cops_password_change_token_create(u, source_ip = source_ip)
    if (is.null(change_token)) return("Authentication failed")
    cops_auth_audit_log("PASSWORD_CHANGE_REQUIRED", target_user = u, result = "success",
                        source_ip = source_ip)
    return(list(status = "password_change_required", username = u,
                change_token = change_token))
  }

  # 5. Groups / capabilities
  if (length(cops_user_capabilities(u)) == 0) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "no_capabilities",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 6. Create session
  raw <- cops_session_create(u, source_ip = source_ip, user_agent = user_agent,
                            auth_method = "password")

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
  if (!cops_password_is_active(username)) return(FALSE)  # redundant if session validated
  cops_authorize(username, capability)
}

#' Request initial/reset temporary-password delivery without account disclosure.
cops_auth_request_temporary_password <- function(username, purpose = "initial", source_ip = "") {
  public_result <- "REQUEST_ACCEPTED"
  if (!purpose %in% c("initial", "reset")) return(public_result)
  u <- cops_validate_username(username)
  rate_user <- if (is.null(u)) "invalid" else u

  mode_error <- tryCatch({
    cops_auth_check_mode(if (purpose == "initial") "enrollment" else "reset")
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
  if (purpose == "initial" && state != "ALLOWED") {
    cops_user_access_set(u, "PENDING", actor = u, reason = "Self-service access request")
    cops_auth_audit_log("ACCESS_REQUESTED", target_user = u, actor = u,
                       result = "pending", source_ip = source_ip)
    tryCatch(cops_send_access_pending_email(u), error = function(e) FALSE)
    return(public_result)
  }

  # The temporary password is always delivered out of band and never returned
  # to the unauthenticated browser.
  tryCatch({
    cops_password_issue_temporary(u, purpose = purpose, actor = u, source_ip = source_ip)
    public_result
  }, error = function(e) {
    cops_auth_audit_log("TEMPORARY_PASSWORD_REQUEST", target_user = u, actor = u,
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

#' Complete a forced password change and create the first normal session.
cops_auth_complete_password_change <- function(change_token, new_password, confirmation,
                                               source_ip = "", user_agent = "") {
  mode_error <- tryCatch({
    cops_auth_check_mode("login")
    NULL
  }, error = function(e) as.character(e$message))
  if (!is.null(mode_error)) return(mode_error)
  u <- cops_password_complete_change(change_token, new_password, confirmation,
                                     source_ip = source_ip)
  if (!is.character(u) || length(u) != 1L || is.null(cops_validate_username(u))) return(u)
  if (!identical(cops_user_access_state(u, ensure = FALSE), "ALLOWED") ||
      length(cops_user_capabilities(u)) == 0L) return("Authentication failed")
  cops_session_create(u, source_ip = source_ip, user_agent = user_agent,
                      auth_method = "password")
}

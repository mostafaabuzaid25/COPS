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

#' Consolidated per-user auth context — request-scoped, never cached.
#'
#' One getent (exists), one `id` (groups) and ONE auth-DB open resolve
#' access state, both credential rows and the effective capability set.
#' Callers reuse the result through the whole login/restore transaction
#' instead of each helper re-forking getent and reopening SQLite.
#' Authorization changes still take effect via the 15s session
#' revalidation timer — nothing here outlives the request.
cops_auth_user_context <- function(username) {
  u <- cops_validate_username(username)
  ctx <- list(ok = FALSE, username = u, linux_exists = FALSE,
              access_state = "NO_LINUX", password_state = "NOT_SET",
              groups = character(0), capabilities = character(0),
              password_cred = NULL, temp_cred = NULL)
  if (is.null(u)) return(ctx)
  ctx$linux_exists <- isTRUE(cops_server_user_exists(u))
  if (!ctx$linux_exists) {
    # Local recovery principals may be configured to authenticate without a
    # Linux account (root_requires_linux_identity: false). Their groups are
    # empty but capability grants must still resolve.
    exempt <- cops_auth_is_local_user(u) &&
      !isTRUE(cops_auth_cfg("local", "root_requires_linux_identity"))
    if (!exempt) return(ctx)
  }
  ctx$groups <- if (ctx$linux_exists) cops_get_server_groups(u) else character(0)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  ctx$access_state <- cops_user_access_state_read(u, con, linux_exists = TRUE)
  ctx$password_cred <- cops_password_credential(u, con = con)
  ctx$temp_cred <- cops_password_temporary_credential(u, con = con)
  ctx$password_state <- cops_password_state_rows(ctx$password_cred, ctx$temp_cred)
  ctx$capabilities <- cops_user_capabilities(u, groups = ctx$groups, con = con)
  ctx$ok <- TRUE
  ctx
}

#' Validate a raw session token and resolve the user context in one pass —
#' the restored-session fast path.  Returns list(ok, reason, row, ctx).
cops_auth_session_context <- function(raw_token, source_ip = "") {
  row <- cops_session_validate(raw_token, source_ip = source_ip)
  if (is.null(row)) return(list(ok = FALSE, reason = "invalid_session"))
  u <- as.character(row$username[1])
  ctx <- cops_auth_user_context(u)
  # Provider-aware policy: a password session needs an active credential for
  # a permitted local principal; a CAS session needs the CAS provider. Other
  # methods fail closed. (cops_session_validate already revoked the token on
  # provider mismatch — this is defense in depth.)
  method <- tolower(as.character(row$auth_method[1] %||% "password"))
  method_ok <- switch(method,
    password = isTRUE(cops_auth_password_permitted(u)) &&
      identical(ctx$password_state, "ACTIVE"),
    cas = identical(cops_auth_provider(), "cas"),
    FALSE)
  if (!identical(ctx$access_state, "ALLOWED") ||
      !isTRUE(method_ok) ||
      !identical(cops_auth_mode(), "NORMAL")) {
    return(list(ok = FALSE, reason = "policy_check", row = row, ctx = ctx))
  }
  list(ok = TRUE, row = row, ctx = ctx)
}

#' May this user hold/restore a session under the active provider?
#' Provider-aware replacement for the old password-state check: CAS users
#' never need a local password, while in local mode only local principals
#' with an active credential qualify.
cops_auth_user_sessionable <- function(username) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(FALSE)
  if (identical(cops_auth_provider(), "cas")) {
    return(isTRUE(cops_server_user_exists(u)) &&
           identical(cops_user_access_state(u, ensure = FALSE), "ALLOWED"))
  }
  isTRUE(cops_auth_is_local_user(u)) &&
    isTRUE(cops_password_is_active(u)) &&
    identical(cops_user_access_state(u, ensure = FALSE), "ALLOWED")
}

#' Login fast path: one user context for the whole transaction.
#' Returns the raw session token on success, a
#' password_change_required list, or a character error message —
#' identical contract to cops_auth_login(); `$ctx` rides along on the
#' list form for callers that keep the resolved capabilities.
cops_auth_login_ctx <- function(username, password, source_ip = "", user_agent = "") {
  u <- cops_validate_username(username)

  # 1. Global mode
  mode_error <- tryCatch({
    cops_auth_check_mode("login")
    NULL
  }, error = function(e) as.character(e$message))
  if (!is.null(mode_error)) return(mode_error)

  # Apply both source-IP and username rate limits before any Linux/SSSD lookup.
  rate_user <- if (is.null(u)) "invalid" else u
  local_principal <- !is.null(u) && isTRUE(cops_auth_is_local_user(u))
  # Root lockout counts FAILED attempts only (auth.root.max_failed_attempts
  # inside lockout_minutes); failures record via the fail() closure below.
  # Ordinary usernames consume the normal login budget on every attempt.
  rl <- if (local_principal)
    cops_rate_limit_root_login(rate_user, source_ip, record = FALSE) else
    cops_rate_limit_login(rate_user, source_ip)
  if (!isTRUE(rl$allowed)) return("Too many attempts; try again later")
  if (is.null(u)) return("Authentication failed")
  fail <- function() if (local_principal) {
    tryCatch(cops_rate_limit_root_record(u, source_ip), error = function(e) NULL)
  }

  # Local password login is restricted to configured local principals
  # (root recovery). Ordinary users authenticate through CAS regardless of
  # the active provider — a CAS outage never enables passwords.
  if (!isTRUE(cops_auth_password_permitted(u))) {
    fail()
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u,
                       result = "password_login_disabled",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 2+3+5. Linux identity, access state, groups and capabilities resolve in
  # one context pass: one getent, one id, one auth-DB open.
  ctx <- cops_auth_user_context(u)
  if (!isTRUE(ctx$linux_exists) &&
      !(cops_auth_is_local_user(u) &&
        !isTRUE(cops_auth_cfg("local", "root_requires_linux_identity")))) {
    fail()
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "no_linux_user",
                       source_ip = source_ip)
    return("Authentication failed")
  }
  state <- ctx$access_state
  if (state != "ALLOWED") {
    fail()
    cops_auth_audit_log("USER_ACCESS_DENIED", target_user = u,
                       result = if (state == "BANNED") "banned" else state,
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 4. Password credential. Temporary passwords can only open the mandatory
  # password-change screen; they never create an application session.
  verified <- cops_password_verify_rows(ctx$password_cred, ctx$temp_cred, password)
  # Local principals may also authenticate against the optional root-owned
  # verifier file (auth.local.root_password_hash_file) when their database
  # credential does not match.
  if (!isTRUE(verified$ok) && cops_auth_is_local_user(u) &&
      isTRUE(cops_local_file_verify(u, password))) {
    verified <- list(ok = TRUE, must_change = FALSE)
  }
  if (!isTRUE(verified$ok)) {
    fail()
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

  if (length(ctx$capabilities) == 0) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "no_capabilities",
                       source_ip = source_ip)
    return("Authentication failed")
  }
  if (isTRUE(cops_auth_cfg("authorization", "deny_cluster_scoped_only")) &&
      !isTRUE(cops_has_staff_capability(ctx$capabilities))) {
    cops_auth_audit_log("LOGIN_FAILURE", target_user = u, result = "cluster_scoped_only",
                       source_ip = source_ip)
    return("Authentication failed")
  }

  # 6. Create session
  raw <- cops_session_create(u, source_ip = source_ip, user_agent = user_agent,
                            auth_method = "password")

  cops_auth_audit_log("LOGIN_SUCCESS", target_user = u, result = "success",
                     source_ip = source_ip,
                     session_id = cops_session_audit_id(raw))
  structure(raw, cops_auth_ctx = ctx)
}

#' Full login flow: returns session token or a character error message.
cops_auth_login <- function(username, password, source_ip = "", user_agent = "") {
  res <- cops_auth_login_ctx(username, password, source_ip = source_ip,
                             user_agent = user_agent)
  if (is.character(res)) return(unclass(res))
  res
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
  # Service principals carry a configured capability set and have no Linux
  # account/password — their credential was already proven at the API
  # boundary; inside the trusted backend the configured set is the grant.
  if (exists("cops_is_service_principal") &&
      cops_is_service_principal(username)) {
    caps <- cops_service_principal_caps(username)
    return(identical(caps, "*") || capability %in% caps)
  }
  if (!isTRUE(cops_auth_user_sessionable(username))) return(FALSE)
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

  # Password enrollment/reset is a local-principal facility only. Ordinary
  # users authenticate via CAS and never receive COPS passwords — requests
  # from them are silently accepted without issuing anything (no account
  # disclosure), except that an unapproved initial request still records a
  # PENDING access request below.
  local_user <- isTRUE(cops_auth_is_local_user(u))
  if (!local_user) {
    if (identical(purpose, "reset") ||
        !isTRUE(cops_auth_cfg("local", "password_enrollment_enabled")) &&
        identical(state, "ALLOWED")) {
      return(public_result)
    }
  }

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

  # The self-service enrollment/reset channels are configuration-gated for
  # ALL users — including local principals. With both flags off (the secure
  # default) a crafted request can never displace the root credential;
  # recovery is the out-of-band cops-authctl create-breakglass path.
  channel_enabled <- if (identical(purpose, "reset"))
    isTRUE(cops_auth_cfg("local", "password_reset_enabled")) else
    isTRUE(cops_auth_cfg("local", "password_enrollment_enabled"))
  if (!channel_enabled) return(public_result)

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
  if (!isTRUE(cops_auth_password_permitted(u))) return("Authentication failed")
  if (!identical(cops_user_access_state(u, ensure = FALSE), "ALLOWED") ||
      length(cops_user_capabilities(u)) == 0L) return("Authentication failed")
  cops_session_create(u, source_ip = source_ip, user_agent = user_agent,
                      auth_method = "password")
}

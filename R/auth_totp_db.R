# =============================================================================
# auth_totp_db.R — TOTP user storage and verification with replay protection
# =============================================================================

library(DBI)

#' Store a new TOTP secret for a user. Overwrites any existing secret.
ksl_totp_store <- function(username, secret, actor = "") {
  u <- ksl_normalise_username(username)
  if (is.null(u)) stop("Invalid username")

  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))

  enc <- ksl_encrypt_secret(charToRaw(secret))
  now <- ksl_ts()

  row <- dbGetQuery(con, "SELECT * FROM totp_users WHERE username = :u", list(u = u))
  if (nrow(row) == 0) {
    dbExecute(con,
      "INSERT INTO totp_users (username, encrypted_secret, status, enrolled_at) VALUES (:u, :s, 'ACTIVE', :t)",
      list(u = u, s = list(enc), t = now))
  } else {
    dbExecute(con,
      "UPDATE totp_users SET encrypted_secret = :s, status = 'ACTIVE', updated_at = :t, enrolled_at = :t, last_accepted_totp_step = NULL WHERE username = :u",
      list(u = u, s = list(enc), t = now))
  }

  ksl_auth_audit_log("TOTP_ENROLLMENT_SUCCESS", actor = actor, target_user = u, result = "success")
  TRUE
}

#' Verify a TOTP code for a user. Returns TRUE if valid, updates replay counter.
ksl_totp_verify_user <- function(username, code) {
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(FALSE)

  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))

  row <- dbGetQuery(con, "SELECT * FROM totp_users WHERE username = :u", list(u = u))
  if (nrow(row) == 0) return(FALSE)

  enc <- row$encrypted_secret[[1]]
  if (is.null(enc) || length(enc) == 0) return(FALSE)

  secret <- rawToChar(ksl_decrypt_secret(enc))
  last <- as.integer(row$last_accepted_totp_step[1])
  if (is.na(last)) last <- NA_integer_

  step <- ksl_totp_verify(secret, code, last)
  if (is.na(step)) {
    ksl_auth_audit_log("TOTP_VERIFY_FAILURE", target_user = u, result = "failure")
    return(FALSE)
  }

  # Check for replay of the same step
  if (!is.na(last) && identical(step, last)) {
    ksl_auth_audit_log("TOTP_REPLAY_REJECTED", target_user = u, result = "rejected")
    return(FALSE)
  }

  dbExecute(con,
    "UPDATE totp_users SET last_accepted_totp_step = :s, updated_at = :t WHERE username = :u",
    list(s = as.integer(step), t = ksl_ts(), u = u))

  ksl_auth_audit_log("TOTP_VERIFY_SUCCESS", target_user = u, result = "success")
  TRUE
}

#' Check whether a user has an active TOTP enrollment.
ksl_totp_is_enrolled <- function(username) {
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(FALSE)
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))
  row <- dbGetQuery(con, "SELECT status FROM totp_users WHERE username = :u", list(u = u))
  nrow(row) > 0 && as.character(row$status[1]) == "ACTIVE"
}

#' Reset (delete) a user's TOTP. Requires email verification flow (caller checks).
ksl_totp_reset <- function(username, actor = "") {
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(FALSE)
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))
  dbExecute(con,
    "UPDATE totp_users SET status = 'NOT_ENROLLED', encrypted_secret = NULL, updated_at = :t, last_accepted_totp_step = NULL WHERE username = :u",
    list(t = ksl_ts(), u = u))
  ksl_auth_audit_log("TOTP_RESET_SUCCESS", actor = actor, target_user = u, result = "success")
  TRUE
}

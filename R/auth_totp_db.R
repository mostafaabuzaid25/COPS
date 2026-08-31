# =============================================================================
# auth_totp_db.R — TOTP user storage and verification with replay protection
# =============================================================================

library(DBI)

#' Store a new TOTP secret for a user. Overwrites any existing secret.
cops_totp_store <- function(username, secret, actor = "") {
  u <- cops_normalise_username(username)
  if (is.null(u)) stop("Invalid username")

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  enc <- cops_encrypt_secret(charToRaw(secret))
  now <- cops_ts()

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

  cops_auth_audit_log("TOTP_ENROLLMENT_SUCCESS", actor = actor, target_user = u, result = "success")
  TRUE
}

#' Verify a TOTP code for a user. Returns TRUE if valid, updates replay counter.
cops_totp_verify_user <- function(username, code) {
  u <- cops_normalise_username(username)
  if (is.null(u)) return(FALSE)

  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  result <- DBI::dbWithTransaction(con, {
    row <- dbGetQuery(con, "SELECT * FROM totp_users WHERE username = :u AND status = 'ACTIVE'", list(u = u))
    if (nrow(row) == 0) {
      list(ok = FALSE, replay = FALSE)
    } else {
      enc <- row$encrypted_secret[[1]]
      if (is.null(enc) || length(enc) == 0) {
        list(ok = FALSE, replay = FALSE)
      } else {
        secret <- rawToChar(cops_decrypt_secret(enc))
        last <- suppressWarnings(as.integer(row$last_accepted_totp_step[1]))
        if (is.na(last)) last <- NA_integer_
        step <- cops_totp_verify(secret, code, last)
        if (is.na(step)) {
          list(ok = FALSE, replay = !is.na(last))
        } else {
          # Atomic compare-and-set makes concurrent use of one code single-winner.
          changed <- dbExecute(con,
            paste(
              "UPDATE totp_users SET last_accepted_totp_step = :s, updated_at = :t",
              "WHERE username = :u AND status = 'ACTIVE'",
              "AND (last_accepted_totp_step IS NULL OR last_accepted_totp_step < :s)"
            ),
            list(s = as.integer(step), t = cops_ts(), u = u))
          list(ok = identical(changed, 1L), replay = !identical(changed, 1L))
        }
      }
    }
  })

  if (!isTRUE(result$ok)) {
    cops_auth_audit_log(if (isTRUE(result$replay)) "TOTP_REPLAY_REJECTED" else "TOTP_VERIFY_FAILURE",
                        target_user = u,
                        result = if (isTRUE(result$replay)) "rejected" else "failure")
    return(FALSE)
  }
  cops_auth_audit_log("TOTP_VERIFY_SUCCESS", target_user = u, result = "success")
  TRUE
}

#' Check whether a user has an active TOTP enrollment.
cops_totp_is_enrolled <- function(username) {
  u <- cops_normalise_username(username)
  if (is.null(u)) return(FALSE)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  row <- dbGetQuery(con, "SELECT status FROM totp_users WHERE username = :u", list(u = u))
  nrow(row) > 0 && as.character(row$status[1]) == "ACTIVE"
}

#' Reset (delete) a user's TOTP. Requires email verification flow (caller checks).
cops_totp_reset <- function(username, actor = "") {
  u <- cops_normalise_username(username)
  if (is.null(u)) return(FALSE)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  dbExecute(con,
    "UPDATE totp_users SET status = 'NOT_ENROLLED', encrypted_secret = NULL, updated_at = :t, last_accepted_totp_step = NULL WHERE username = :u",
    list(t = cops_ts(), u = u))
  cops_session_revoke_all_user(u, reason = "totp_reset")
  cops_auth_audit_log("TOTP_RESET_SUCCESS", actor = actor, target_user = u, result = "success")
  TRUE
}

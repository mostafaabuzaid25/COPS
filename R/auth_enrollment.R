# =============================================================================
# auth_enrollment.R — Enrollment and TOTP reset tokens
# =============================================================================
#
# Tokens are 128-bit random, formatted as 4 groups of 4 chars.
# Only SHA-256 hashes are stored.

library(DBI)
library(openssl)

ksl_enrollment_token_format <- function(raw) {
<<<<<<< HEAD
  # 16 bytes -> 64 hex chars -> 4x4
  hex <- toupper(sodium::bin2hex(raw))
=======
  # 16 bytes -> 32 hex chars -> 4x4
  hex <- paste(format(as.hexmode(raw), width = 2, upper.case = TRUE), collapse = "")
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  paste(substring(hex, c(1, 9, 17, 25), c(8, 16, 24, 32)), collapse = "-")
}

ksl_enrollment_token_parse <- function(token) {
  if (!is.character(token) || !nzchar(token)) return(NA)
  gsub("[^0-9A-Fa-f]", "", toupper(token))
}

#' Create a new enrollment or reset token for a user.
ksl_enrollment_token_create <- function(username, purpose = "enrollment", actor = "") {
  u <- ksl_normalise_username(username)
  if (is.null(u)) stop("Invalid username")

  state <- ksl_user_access_state(u)
  if (state != "ALLOWED") {
    ksl_auth_audit_log("ENROLLMENT_REQUEST", actor = actor, target_user = u,
                       result = "denied", reason = "not_allowed")
    stop("User is not allowed to enroll")
  }

  if (!ksl_mail_available()) {
    ksl_auth_audit_log("ENROLLMENT_REQUEST", actor = actor, target_user = u,
                       result = "denied", reason = "mail_unavailable")
    stop("Mail transport not available")
  }

  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))

  # Revoke any previous active token for this purpose
  dbExecute(con,
    "UPDATE enrollment_tokens SET status = 'REVOKED', revoked_at = :t WHERE username = :u AND purpose = :p AND status = 'ACTIVE'",
    list(t = ksl_ts(), u = u, p = purpose))

<<<<<<< HEAD
  id <- toupper(sodium::bin2hex(openssl::rand_bytes(16)))
=======
  id <- paste(format(as.hexmode(openssl::rand_bytes(16)), width = 2, upper.case = TRUE), collapse = "")
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
  raw <- openssl::rand_bytes(16)
  token <- ksl_enrollment_token_format(raw)
  token_hash <- as.character(openssl::sha256(token))

  now <- as.numeric(Sys.time())
  cfg <- ksl_auth_cfg("enrollment")
  exp_min <- as.numeric(cfg$default_token_minutes %||% 10)
  exp_min <- min(max(exp_min, as.numeric(cfg$min_token_minutes %||% 5)),
                 as.numeric(cfg$max_token_minutes %||% 60))
  exp <- now + exp_min * 60
  max_attempts <- as.integer(cfg$max_attempts %||% 5)

  dbExecute(con,
    "INSERT INTO enrollment_tokens (id, username, purpose, token_hash, created_at, expires_at, max_attempts) VALUES (:i, :u, :p, :h, :c, :e, :m)",
    list(i = id, u = u, p = purpose, h = token_hash, c = ksl_ts(now), e = ksl_ts(exp), m = max_attempts)
  )

  ksl_auth_audit_log("ENROLLMENT_EMAIL_SENT", actor = actor, target_user = u,
                     result = "success", reason = purpose)

  # Send email
  sent <- if (purpose == "reset") {
    ksl_send_reset_token(u, token, exp_min)
  } else {
    ksl_send_enrollment_token(u, token, exp_min)
  }

  if (!sent) {
    dbExecute(con, "UPDATE enrollment_tokens SET status = 'LOCKED', locked_at = :t WHERE id = :i",
              list(t = ksl_ts(), i = id))
    ksl_auth_audit_log("ENROLLMENT_EMAIL_FAILED", actor = actor, target_user = u,
                       result = "failure", reason = purpose)
    stop("Failed to send enrollment email")
  }

  # Return plaintext token to caller exactly once
  token
}

#' Verify an enrollment or reset token for a user.
ksl_enrollment_token_verify <- function(username, token, purpose = "enrollment") {
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(FALSE)

  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))

  # Find the most recent active token for this user/purpose
  row <- dbGetQuery(con,
    "SELECT * FROM enrollment_tokens WHERE username = :u AND purpose = :p AND status = 'ACTIVE' ORDER BY created_at DESC LIMIT 1",
    list(u = u, p = purpose)
  )
  if (nrow(row) == 0) return(FALSE)

  now <- as.numeric(Sys.time())
  exp <- as.numeric(as.POSIXct(row$expires_at[1], format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
  if (is.na(exp) || now > exp) {
    dbExecute(con, "UPDATE enrollment_tokens SET status = 'EXPIRED' WHERE id = :i", list(i = row$id[1]))
    return(FALSE)
  }

  attempts <- as.integer(row$attempt_count[1]) + 1L
  max_attempts <- as.integer(row$max_attempts[1])

  if (attempts > max_attempts) {
    dbExecute(con, "UPDATE enrollment_tokens SET status = 'LOCKED', locked_at = :t, attempt_count = :a WHERE id = :i",
              list(t = ksl_ts(), a = attempts, i = row$id[1]))
    ksl_auth_audit_log("TOKEN_VERIFY_FAILURE", target_user = u, result = "locked")
    return(FALSE)
  }

  token_hash <- as.character(openssl::sha256(toupper(token)))
  ok <- identical(token_hash, row$token_hash[1])

  dbExecute(con,
    "UPDATE enrollment_tokens SET attempt_count = :a WHERE id = :i",
    list(a = attempts, i = row$id[1]))

  if (!ok) {
    ksl_auth_audit_log("TOKEN_VERIFY_FAILURE", target_user = u, result = "invalid")
    return(FALSE)
  }

  # mark as used
  dbExecute(con,
    "UPDATE enrollment_tokens SET status = 'USED', used_at = :t WHERE id = :i",
    list(t = ksl_ts(), i = row$id[1]))

  ksl_auth_audit_log("TOKEN_VERIFY_SUCCESS", target_user = u, result = "success", reason = purpose)
  TRUE
}

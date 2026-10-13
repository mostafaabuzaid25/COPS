# =============================================================================
# auth_password.R — COPS password credentials and forced-change tokens
# =============================================================================
#
# User passwords are stored only as libsodium password verifiers. Temporary
# passwords are generated from a cryptographic RNG, delivered once by email,
# expire quickly, and can only be exchanged for a short-lived password-change
# token. No application session is created until the user chooses a permanent
# password.

library(DBI)
library(openssl)
library(sodium)

cops_password_policy <- function() {
  cfg <- cops_auth_cfg("password") %||% list()
  list(
    min_length = max(15L, as.integer(cfg$min_length %||% 15L)),
    max_length = min(4096L, max(64L, as.integer(cfg$max_length %||% 1024L))),
    temporary_minutes = min(1440, max(5, as.numeric(cfg$temporary_minutes %||% 30))),
    change_session_minutes = min(30, max(2, as.numeric(cfg$change_session_minutes %||% 5)))
  )
}

cops_password_common_values <- function() {
  configured <- cops_auth_cfg("password", "blocklist") %||% character(0)
  unique(tolower(c(
    "password", "password1", "password123", "password1234", "passwordpassword", "passw0rd",
    "qwerty", "qwerty123", "letmein", "welcome", "welcome123",
    "admin", "administrator", "changeme", "temporary", "temp1234",
    "cops", "cops1234", "case", "casewestern", as.character(configured)
  )))
}

#' Validate a user-chosen password without imposing composition rules.
#' Returns NULL when valid or a safe user-facing message when rejected.
cops_password_policy_error <- function(password, username = "") {
  if (!is.character(password) || length(password) != 1L || is.na(password)) {
    return("Enter a new password")
  }
  policy <- cops_password_policy()
  count <- nchar(password, type = "chars", allowNA = FALSE, keepNA = FALSE)
  if (count < policy$min_length) {
    return(sprintf("Use at least %d characters", policy$min_length))
  }
  if (count > policy$max_length) {
    return(sprintf("Use no more than %d characters", policy$max_length))
  }
  if (grepl("[\\x00-\\x1F\\x7F]", password, perl = TRUE)) {
    return("Control characters are not allowed")
  }
  normalized <- tolower(trimws(password))
  user <- tolower(cops_or_dash(username, ""))
  if (normalized %in% cops_password_common_values() ||
      (nzchar(user) && normalized %in% c(user, paste0(user, "123"), paste0(user, "1234")))) {
    return("Choose a less common password")
  }
  NULL
}

cops_password_hash <- function(password) {
  sodium::password_store(enc2utf8(as.character(password)[1L]))
}

cops_password_hash_verify <- function(hash, password) {
  if (!is.character(hash) || length(hash) != 1L || !nzchar(hash) ||
      !is.character(password) || length(password) != 1L) return(FALSE)
  isTRUE(tryCatch(
    sodium::password_verify(hash, enc2utf8(password)),
    error = function(error) FALSE
  ))
}

#' Verify a password against the optional root-owned verifier file
#' (auth.local.root_password_hash_file). Restricted to local principals —
#' the file is an extra root recovery credential, never a general store.
cops_local_file_verify <- function(username, password) {
  if (!cops_auth_is_local_user(username)) return(FALSE)
  path <- as.character(cops_auth_cfg("local", "root_password_hash_file") %||% "")[1L] %||% ""
  if (!nzchar(path) || !file.exists(path)) return(FALSE)
  hash <- tryCatch(trimws(readLines(path, n = 1L, warn = FALSE)[1L]),
                   error = function(e) "")
  if (!nzchar(hash) || !is.character(hash) || is.na(hash)) return(FALSE)
  isTRUE(tryCatch(cops_password_hash_verify(hash, password),
                  error = function(e) FALSE))
}

cops_password_generate_temporary <- function() {
  # 128 bits of entropy, formatted for reliable copy/paste from email.
  hex <- toupper(sodium::bin2hex(sodium::random(16L)))
  paste(substring(hex, c(1L, 9L, 17L, 25L), c(8L, 16L, 24L, 32L)), collapse = "-")
}

cops_password_credential <- function(username, con = NULL) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(NULL)
  own <- is.null(con)
  if (own) con <- cops_auth_db()
  on.exit(if (own) cops_auth_db_close(con))
  row <- DBI::dbGetQuery(con,
    "SELECT * FROM password_credentials WHERE username = :u LIMIT 1",
    list(u = u))
  if (nrow(row) != 1L) NULL else row
}

cops_password_temporary_credential <- function(username, con = NULL) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(NULL)
  own <- is.null(con)
  if (own) con <- cops_auth_db()
  on.exit(if (own) cops_auth_db_close(con))
  row <- DBI::dbGetQuery(con,
    "SELECT * FROM temporary_password_credentials WHERE username = :u LIMIT 1",
    list(u = u))
  if (nrow(row) != 1L) NULL else row
}

#' Pure password-state resolver on already-fetched credential rows — used
#' by the consolidated auth context so one login opens the DB once.
cops_password_state_rows <- function(cred_row, temp_row, now = as.numeric(Sys.time())) {
  if (!is.null(cred_row) && identical(toupper(as.character(cred_row$status[1L])), "ACTIVE")) {
    return("ACTIVE")
  }
  cops_password_temporary_state_row(temp_row, now)
}

cops_password_temporary_state_row <- function(row, now = as.numeric(Sys.time())) {
  if (is.null(row)) return("NOT_SET")
  status <- toupper(as.character(row$status[1L]))
  if (identical(status, "TEMPORARY")) {
    expiry <- suppressWarnings(as.numeric(as.POSIXct(
      row$expires_at[1L], format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")))
    if (!is.finite(expiry) || now >= expiry) return("EXPIRED")
  }
  status
}

cops_password_temporary_state <- function(username, now = as.numeric(Sys.time()), con = NULL) {
  cops_password_temporary_state_row(
    cops_password_temporary_credential(username, con = con), now)
}

cops_password_state <- function(username, now = as.numeric(Sys.time()), con = NULL) {
  cops_password_state_rows(cops_password_credential(username, con = con),
                           cops_password_temporary_credential(username, con = con),
                           now)
}

cops_password_is_active <- function(username, con = NULL) {
  identical(cops_password_state(username, con = con), "ACTIVE")
}

#' Pure row-based credential verification — the consolidated auth context
#' fetches both rows in its single DB open and verifies without reopening.
cops_password_verify_rows <- function(row, temporary, password) {
  if (!is.null(row) && identical(toupper(as.character(row$status[1L])), "ACTIVE") &&
      cops_password_hash_verify(as.character(row$password_hash[1L]), password)) {
    return(list(ok = TRUE, must_change = FALSE, reason = "success"))
  }
  temporary_state <- cops_password_temporary_state_row(temporary)
  if (!is.null(temporary) && identical(temporary_state, "TEMPORARY") &&
      cops_password_hash_verify(as.character(temporary$password_hash[1L]), password)) {
    return(list(ok = TRUE, must_change = TRUE, reason = "success"))
  }
  reason <- if (is.null(row) && is.null(temporary)) "not_configured" else "invalid"
  list(ok = FALSE, must_change = FALSE, reason = reason)
}

cops_password_verify_user <- function(username, password, con = NULL) {
  cops_password_verify_rows(cops_password_credential(username, con = con),
                            cops_password_temporary_credential(username, con = con),
                            password)
}

cops_password_store_temporary <- function(username, password, purpose = "initial",
                                          actor = "", source_ip = "") {
  u <- cops_validate_username(username)
  if (is.null(u)) stop("Invalid username")
  if (!purpose %in% c("initial", "reset", "invitation")) stop("Invalid temporary-password purpose")
  policy <- cops_password_policy()
  now <- as.numeric(Sys.time())
  expiry <- now + policy$temporary_minutes * 60
  verifier <- cops_password_hash(password)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, paste(
      "UPDATE password_change_tokens SET status = 'REVOKED', revoked_at = :t",
      "WHERE username = :u AND status = 'ACTIVE'"
    ), list(u = u, t = cops_ts(now)))
    DBI::dbExecute(con, paste(
      "INSERT INTO temporary_password_credentials",
      "(username, password_hash, purpose, status, created_at, updated_at, expires_at)",
      "VALUES (:u, :h, :p, 'PENDING_DELIVERY', :t, :t, :e)",
      "ON CONFLICT(username) DO UPDATE SET password_hash = excluded.password_hash,",
      "purpose = excluded.purpose, status = 'PENDING_DELIVERY',",
      "created_at = excluded.created_at, updated_at = excluded.updated_at,",
      "expires_at = excluded.expires_at"
    ), list(u = u, h = verifier, p = purpose, t = cops_ts(now), e = cops_ts(expiry)))
  })
  cops_auth_audit_log("TEMPORARY_PASSWORD_CREATED", actor = actor, target_user = u,
                      result = "pending_delivery", reason = purpose, source_ip = source_ip)
  invisible(policy$temporary_minutes)
}

cops_password_activate_temporary <- function(username, purpose = "initial", actor = "",
                                             source_ip = "") {
  u <- cops_validate_username(username)
  if (is.null(u)) return(FALSE)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  changed <- DBI::dbExecute(con, paste(
    "UPDATE temporary_password_credentials SET status = 'TEMPORARY', updated_at = :t",
    "WHERE username = :u AND status = 'PENDING_DELIVERY'"
  ), list(t = cops_ts(), u = u))
  ok <- identical(changed, 1L)
  cops_auth_audit_log("TEMPORARY_PASSWORD_ISSUED", actor = actor, target_user = u,
                      result = if (ok) "success" else "failure", reason = purpose,
                      source_ip = source_ip)
  ok
}

cops_password_disable_pending <- function(username, actor = "", source_ip = "") {
  u <- cops_validate_username(username)
  if (is.null(u)) return(FALSE)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbExecute(con, paste(
    "UPDATE temporary_password_credentials SET status = 'DISABLED', updated_at = :t",
    "WHERE username = :u AND status = 'PENDING_DELIVERY'"
  ), list(t = cops_ts(), u = u))
  cops_auth_audit_log("TEMPORARY_PASSWORD_DELIVERY_FAILED", actor = actor,
                      target_user = u, result = "failure", source_ip = source_ip)
  TRUE
}

# Restore the exact prior credential if out-of-band delivery fails. This keeps
# an established account usable and prevents a mail outage from becoming an
# authentication lockout.
cops_password_restore_temporary <- function(username, prior) {
  u <- cops_validate_username(username)
  if (is.null(u)) return(FALSE)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, "DELETE FROM temporary_password_credentials WHERE username = :u", list(u = u))
    if (!is.null(prior) && nrow(prior) == 1L) {
      DBI::dbExecute(con, paste(
        "INSERT INTO temporary_password_credentials",
        "(username, password_hash, purpose, status, created_at, updated_at, expires_at)",
        "VALUES (:u, :h, :p, :s, :c, :v, :e)"
      ), list(
        u = u,
        h = as.character(prior$password_hash[1L]),
        p = as.character(prior$purpose[1L]),
        s = as.character(prior$status[1L]),
        c = as.character(prior$created_at[1L]),
        v = as.character(prior$updated_at[1L]),
        e = as.character(prior$expires_at[1L])
      ))
    }
  })
  TRUE
}

#' Issue and email a temporary password. Plaintext is never returned or logged.
cops_password_issue_temporary <- function(username, purpose = "initial", actor = "",
                                          source_ip = "") {
  u <- cops_validate_username(username)
  if (is.null(u) || !cops_server_user_exists(u) ||
      !identical(cops_user_access_state(u, ensure = FALSE), "ALLOWED")) return(FALSE)
  if (identical(purpose, "initial") && cops_password_state(u) == "ACTIVE") return(FALSE)
  if (!cops_mail_available()) stop("Mail transport not available")

  prior <- cops_password_temporary_credential(u)
  temporary <- cops_password_generate_temporary()
  expiry <- cops_password_store_temporary(u, temporary, purpose, actor, source_ip)
  sent <- isTRUE(tryCatch(
    cops_send_temporary_password(u, temporary, expiry, purpose),
    error = function(error) FALSE
  ))
  if (!sent) {
    cops_password_disable_pending(u, actor, source_ip)
    cops_password_restore_temporary(u, prior)
    stop("Failed to send temporary password")
  }
  activated <- isTRUE(tryCatch(
    cops_password_activate_temporary(u, purpose, actor, source_ip),
    error = function(error) FALSE
  ))
  if (!activated) {
    cops_password_restore_temporary(u, prior)
    stop("Failed to activate temporary password")
  }
  TRUE
}

cops_password_change_token_create <- function(username, source_ip = "",
                                              now = as.numeric(Sys.time())) {
  u <- cops_validate_username(username)
  if (is.null(u) || !identical(cops_password_temporary_state(u, now), "TEMPORARY")) return(NULL)
  raw <- sodium::bin2hex(sodium::random(32L))
  hash <- as.character(openssl::sha256(raw))
  expires <- now + cops_password_policy()$change_session_minutes * 60
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, paste(
      "UPDATE password_change_tokens SET status = 'REVOKED', revoked_at = :t",
      "WHERE username = :u AND status = 'ACTIVE'"
    ), list(t = cops_ts(now), u = u))
    DBI::dbExecute(con, paste(
      "INSERT INTO password_change_tokens",
      "(token_hash, username, created_at, expires_at, source_ip, status)",
      "VALUES (:h, :u, :c, :e, :i, 'ACTIVE')"
    ), list(h = hash, u = u, c = cops_ts(now), e = cops_ts(expires), i = source_ip))
  })
  raw
}

#' Exchange a forced-change token for an active password credential.
#' Returns the username on success or a user-facing error message.
cops_password_complete_change <- function(token, new_password, confirmation,
                                          source_ip = "", now = as.numeric(Sys.time())) {
  if (!is.character(token) || length(token) != 1L ||
      !grepl("^[a-f0-9]{64}$", token)) return("Password setup expired; sign in again")
  token_hash <- as.character(openssl::sha256(token))
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  row <- DBI::dbGetQuery(con, paste(
    "SELECT * FROM password_change_tokens",
    "WHERE token_hash = :h AND status = 'ACTIVE' LIMIT 1"
  ), list(h = token_hash))
  if (nrow(row) != 1L) return("Password setup expired; sign in again")
  expiry <- suppressWarnings(as.numeric(as.POSIXct(
    row$expires_at[1L], format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")))
  if (!is.finite(expiry) || now >= expiry ||
      !identical(cops_or_dash(row$source_ip[1L], ""), cops_or_dash(source_ip, ""))) {
    DBI::dbExecute(con,
      "UPDATE password_change_tokens SET status = 'EXPIRED' WHERE token_hash = :h AND status = 'ACTIVE'",
      list(h = token_hash))
    return("Password setup expired; sign in again")
  }
  u <- as.character(row$username[1L])
  if (!identical(new_password, confirmation)) return("New passwords do not match")
  policy_error <- cops_password_policy_error(new_password, u)
  if (!is.null(policy_error)) return(policy_error)
  credential <- DBI::dbGetQuery(con,
    "SELECT password_hash, status FROM temporary_password_credentials WHERE username = :u",
    list(u = u))
  if (nrow(credential) != 1L || as.character(credential$status[1L]) != "TEMPORARY") {
    return("Password setup expired; sign in again")
  }
  if (cops_password_hash_verify(as.character(credential$password_hash[1L]), new_password)) {
    return("Choose a password different from the temporary password")
  }
  verifier <- cops_password_hash(new_password)
  outcome <- tryCatch(DBI::dbWithTransaction(con, {
    changed_token <- DBI::dbExecute(con, paste(
      "UPDATE password_change_tokens SET status = 'USED', used_at = :t",
      "WHERE token_hash = :h AND status = 'ACTIVE'"
    ), list(t = cops_ts(now), h = token_hash))
    changed_password <- DBI::dbExecute(con, paste(
      "INSERT INTO password_credentials",
      "(username, password_hash, status, created_at, updated_at, password_changed_at)",
      "VALUES (:u, :p, 'ACTIVE', :t, :t, :t)",
      "ON CONFLICT(username) DO UPDATE SET password_hash = excluded.password_hash,",
      "status = 'ACTIVE', updated_at = excluded.updated_at,",
      "password_changed_at = excluded.password_changed_at"
    ), list(p = verifier, t = cops_ts(now), u = u))
    if (!identical(changed_token, 1L) || !identical(changed_password, 1L)) {
      stop("concurrent password change")
    }
    DBI::dbExecute(con,
      "DELETE FROM temporary_password_credentials WHERE username = :u AND status = 'TEMPORARY'",
      list(u = u))
    TRUE
  }), error = function(error) FALSE)
  if (!isTRUE(outcome)) return("Password setup expired; sign in again")
  cops_auth_audit_log("PASSWORD_CHANGED", actor = u, target_user = u,
                      result = "success", source_ip = source_ip)
  cops_session_revoke_all_user(u, reason = "password_changed")
  tryCatch(cops_send_password_changed_email(u, cops_ts(now)), error = function(error) FALSE)
  u
}

cops_password_remove <- function(username, actor = "", reason = "removed") {
  u <- cops_validate_username(username)
  if (is.null(u)) return(FALSE)
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, "DELETE FROM password_change_tokens WHERE username = :u", list(u = u))
    DBI::dbExecute(con, "DELETE FROM temporary_password_credentials WHERE username = :u", list(u = u))
    DBI::dbExecute(con, "DELETE FROM password_credentials WHERE username = :u", list(u = u))
  })
  cops_auth_audit_log("PASSWORD_CREDENTIAL_REMOVED", actor = actor, target_user = u,
                      result = "success", reason = reason)
  TRUE
}

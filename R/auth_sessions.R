# =============================================================================
# auth_sessions.R — COPS authentication sessions
# =============================================================================
#
# Server-side sessions stored in SQLite. Tokens are SHA-256 hashes of
# random session tokens (the raw token is never stored).

library(DBI)
library(openssl)

ksl_session_token <- function() {
<<<<<<< HEAD
  sodium::bin2hex(sodium::random(32))
=======
  paste0("cops_", paste(format(as.hexmode(openssl::rand_bytes(32)), width = 2, upper.case = TRUE), collapse = ""))
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c
}

#' Create a session for an authenticated user.
ksl_session_create <- function(username, source_ip = "", user_agent = "", auth_method = "totp") {
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))

  username <- ksl_normalise_username(username)
  if (is.null(username)) return(NULL)
<<<<<<< HEAD
  source_ip <- if (is.character(source_ip) && length(source_ip) == 1) source_ip else ""
  user_agent <- if (is.character(user_agent) && length(user_agent) == 1) user_agent else ""
=======
>>>>>>> cc452f91ba600298d7dc68608dde9ad09980ac5c

  raw <- ksl_session_token()
  hash <- openssl::sha256(raw)

  idle <- as.numeric(ksl_auth_cfg("session", "idle_timeout_minutes") %||% 30) * 60
  abs  <- as.numeric(ksl_auth_cfg("session", "absolute_timeout_hours") %||% 8) * 3600
  now  <- as.numeric(Sys.time())
  exp  <- now + pmin(idle, abs)

  dbExecute(con,
    "INSERT INTO auth_sessions (session_id_hash, username, auth_method, created_at, last_activity_at, expires_at, source_ip, user_agent, status) VALUES (:h, :u, :m, :c, :l, :e, :i, :a, 'ACTIVE')",
    list(h = as.character(hash), u = username, m = auth_method,
         c = ksl_ts(now), l = ksl_ts(now), e = ksl_ts(exp), i = source_ip, a = user_agent)
  )

  # Return the RAW token to the caller (the only time it is ever in the clear)
  raw
}

#' Validate a session token. Returns session row or NULL.
ksl_session_validate <- function(raw_token, source_ip = "") {
  if (!is.character(raw_token) || !nzchar(raw_token)) return(NULL)
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))

  hash <- as.character(openssl::sha256(raw_token))
  now <- as.numeric(Sys.time())

  row <- dbGetQuery(con,
    "SELECT * FROM auth_sessions WHERE session_id_hash = :h AND status = 'ACTIVE'",
    list(h = hash)
  )
  if (nrow(row) == 0) return(NULL)

  expires <- as.numeric(as.POSIXct(row$expires_at, format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
  if (is.na(expires) || now > expires) {
    dbExecute(con, "UPDATE auth_sessions SET status = 'EXPIRED' WHERE session_id_hash = :h",
              list(h = hash))
    return(NULL)
  }

  # Touch last activity
  dbExecute(con,
    "UPDATE auth_sessions SET last_activity_at = :n WHERE session_id_hash = :h",
    list(n = ksl_ts(now), h = hash))

  row
}

#' Revoke a single session.
ksl_session_revoke <- function(raw_token, reason = "manual") {
  if (!is.character(raw_token) || !nzchar(raw_token)) return(FALSE)
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))
  hash <- as.character(openssl::sha256(raw_token))
  dbExecute(con,
    "UPDATE auth_sessions SET status = 'REVOKED', revoked_at = :t, revoked_reason = :r WHERE session_id_hash = :h AND status = 'ACTIVE'",
    list(t = ksl_ts(), r = reason, h = hash))
  TRUE
}

#' Revoke all active sessions for a user (used on ban/logout-all).
ksl_session_revoke_all_user <- function(username, reason = "revoke") {
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(0L)
  dbExecute(con,
    "UPDATE auth_sessions SET status = 'REVOKED', revoked_at = :t, revoked_reason = :r WHERE username = :u AND status = 'ACTIVE'",
    list(t = ksl_ts(), r = reason, u = u))
  ksl_auth_audit_log("SESSION_REVOKED_BY_BAN", target_user = u, result = "success",
                     reason = reason)
  TRUE
}

#' Return active sessions for a user.
ksl_sessions_for_user <- function(username) {
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(data.frame())
  dbGetQuery(con,
    "SELECT session_id_hash, auth_method, created_at, last_activity_at, expires_at, source_ip, status FROM auth_sessions WHERE username = :u ORDER BY created_at DESC",
    list(u = u))
}

#' Return count of active sessions for a user.
ksl_session_count <- function(username) {
  con <- ksl_auth_db()
  on.exit(ksl_auth_db_close(con))
  u <- ksl_normalise_username(username)
  if (is.null(u)) return(0L)
  as.integer(dbGetQuery(con,
    "SELECT COUNT(*) AS n FROM auth_sessions WHERE username = :u AND status = 'ACTIVE'",
    list(u = u))$n)
}

#' ISO-like timestamp helper.
ksl_ts <- function(x = as.numeric(Sys.time())) {
  format(as.POSIXct(x, origin = "1970-01-01", tz = "UTC"), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
}

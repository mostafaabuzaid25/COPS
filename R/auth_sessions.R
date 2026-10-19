# =============================================================================
# auth_sessions.R — COPS authentication sessions
# =============================================================================
#
# Server-side sessions stored in SQLite. Tokens are SHA-256 hashes of
# random session tokens (the raw token is never stored).

library(DBI)
library(openssl)

#' Minimum gap between last_activity_at writes on a session.  Reads inside
#' the window validate without a write; a stale stamp older than this is
#' refreshed on the next request so expiry stays honest.
COPS_SESSION_TOUCH_MIN_SEC <- 60

cops_session_token <- function() {
  sodium::bin2hex(sodium::random(32))
}

#' Session expiry policy for a user+method. Root recovery principals get
#' the tighter auth.root.* limits; everyone else uses auth.session.*.
cops_session_timeouts <- function(username, auth_method = "password") {
  if (identical(auth_method, "password") && cops_auth_is_local_user(username)) {
    idle <- max(60, as.numeric(cops_auth_cfg("root", "session_idle_timeout_minutes") %||% 15) * 60)
    abs  <- max(idle, as.numeric(cops_auth_cfg("root", "session_absolute_timeout_hours") %||% 2) * 3600)
    return(list(idle = idle, absolute = abs))
  }
  idle <- max(60, as.numeric(cops_auth_cfg("session", "idle_timeout_minutes") %||% 30) * 60)
  abs  <- max(idle, as.numeric(cops_auth_cfg("session", "absolute_timeout_hours") %||% 8) * 3600)
  list(idle = idle, absolute = abs)
}

#' Create a session for an authenticated user.
cops_session_create <- function(username, source_ip = "", user_agent = "", auth_method = "password",
                                now = as.numeric(Sys.time())) {
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))

  username <- cops_validate_username(username)
  if (is.null(username)) return(NULL)
  # Sessions outside the active provider policy must never be created —
  # e.g. a password session for a non-local user, or a CAS session while
  # the provider is local.
  if (!isTRUE(cops_auth_method_permitted(auth_method, username))) return(NULL)
  source_ip <- if (is.character(source_ip) && length(source_ip) == 1) source_ip else ""
  user_agent <- if (is.character(user_agent) && length(user_agent) == 1) user_agent else ""

  raw <- cops_session_token()
  hash <- openssl::sha256(raw)

  to <- cops_session_timeouts(username, auth_method)
  idle <- to$idle; abs <- to$absolute
  now  <- as.numeric(now)
  exp  <- now + pmin(idle, abs)

  dbExecute(con,
    "INSERT INTO auth_sessions (session_id_hash, username, auth_method, created_at, last_activity_at, expires_at, source_ip, user_agent, status) VALUES (:h, :u, :m, :c, :l, :e, :i, :a, 'ACTIVE')",
    list(h = as.character(hash), u = username, m = auth_method,
         c = cops_ts(now), l = cops_ts(now), e = cops_ts(exp), i = source_ip, a = user_agent)
  )

  # Return the RAW token to the caller (the only time it is ever in the clear)
  raw
}

#' Validate a session token. Returns session row or NULL.
cops_session_validate <- function(raw_token, source_ip = "",
                                  now = as.numeric(Sys.time()), touch = TRUE) {
  if (!is.character(raw_token) || !nzchar(raw_token)) return(NULL)
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))

  hash <- as.character(openssl::sha256(raw_token))
  now <- as.numeric(now)

  row <- dbGetQuery(con,
    "SELECT * FROM auth_sessions WHERE session_id_hash = :h AND status = 'ACTIVE'",
    list(h = hash)
  )
  if (nrow(row) == 0) return(NULL)

  # Provider revalidation: a session created under a different provider
  # policy no longer satisfies it and is revoked, not merely ignored.
  if (!isTRUE(cops_auth_method_permitted(row$auth_method[1], row$username[1]))) {
    dbExecute(con,
      "UPDATE auth_sessions SET status = 'REVOKED', revoked_at = :t, revoked_reason = 'provider_switch' WHERE session_id_hash = :h AND status = 'ACTIVE'",
      list(t = cops_ts(now), h = hash))
    return(NULL)
  }

  parse_ts <- function(x) as.numeric(as.POSIXct(
    x, format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"))
  created <- parse_ts(row$created_at[1])
  last <- parse_ts(row$last_activity_at[1])
  to <- cops_session_timeouts(row$username[1], row$auth_method[1])
  idle <- to$idle
  absolute <- to$absolute
  idle_deadline <- last + idle
  absolute_deadline <- created + absolute
  next_deadline <- min(idle_deadline, absolute_deadline)

  if (any(!is.finite(c(created, last, next_deadline))) || now >= next_deadline) {
    dbExecute(con, "UPDATE auth_sessions SET status = 'EXPIRED' WHERE session_id_hash = :h AND status = 'ACTIVE'",
              list(h = hash))
    return(NULL)
  }

  if (isTRUE(touch)) {
    refreshed_deadline <- min(now + idle, absolute_deadline)
    # Coalesce the activity write: every authenticated API call used to run
    # this UPDATE, so a read-heavy session did a write txn per request.
    # last_activity_at/expires_at only matter at idle-timeout granularity
    # (minutes), so a write is skipped while the stored stamp is fresher
    # than the threshold.  Expiry still fails closed: the idle deadline is
    # computed from the last WRITTEN stamp, so a skipped touch can expire
    # a session at most `threshold` seconds early — never late.
    if (!is.finite(last) ||
        (now - last) >= COPS_SESSION_TOUCH_MIN_SEC) {
      changed <- dbExecute(con,
        "UPDATE auth_sessions SET last_activity_at = :n, expires_at = :e WHERE session_id_hash = :h AND status = 'ACTIVE'",
        list(n = cops_ts(now), e = cops_ts(refreshed_deadline), h = hash))
      if (changed != 1L) return(NULL)
      row$last_activity_at[1] <- cops_ts(now)
      row$expires_at[1] <- cops_ts(refreshed_deadline)
    }
  }

  row
}

#' Revoke a single session.
cops_session_revoke <- function(raw_token, reason = "manual") {
  if (!is.character(raw_token) || !nzchar(raw_token)) return(FALSE)
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))
  hash <- as.character(openssl::sha256(raw_token))
  dbExecute(con,
    "UPDATE auth_sessions SET status = 'REVOKED', revoked_at = :t, revoked_reason = :r WHERE session_id_hash = :h AND status = 'ACTIVE'",
    list(t = cops_ts(), r = reason, h = hash))
  TRUE
}

#' Revoke all active sessions for a user (used on ban/logout-all).
cops_session_revoke_all_user <- function(username, reason = "revoke") {
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))
  u <- cops_validate_username(username)
  if (is.null(u)) return(0L)
  dbExecute(con,
    "UPDATE auth_sessions SET status = 'REVOKED', revoked_at = :t, revoked_reason = :r WHERE username = :u AND status = 'ACTIVE'",
    list(t = cops_ts(), r = reason, u = u))
  cops_auth_audit_log("SESSION_REVOKED_BY_BAN", target_user = u, result = "success",
                     reason = reason)
  TRUE
}

#' Return active sessions for a user.
cops_sessions_for_user <- function(username) {
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))
  u <- cops_validate_username(username)
  if (is.null(u)) return(data.frame())
  dbGetQuery(con,
    "SELECT session_id_hash, auth_method, created_at, last_activity_at, expires_at, source_ip, status FROM auth_sessions WHERE username = :u ORDER BY created_at DESC",
    list(u = u))
}

#' Return count of active sessions for a user.
cops_session_count <- function(username) {
  con <- cops_auth_runtime_db()
  on.exit(cops_auth_db_close(con))
  u <- cops_validate_username(username)
  if (is.null(u)) return(0L)
  as.integer(dbGetQuery(con,
    "SELECT COUNT(*) AS n FROM auth_sessions WHERE username = :u AND status = 'ACTIVE'",
    list(u = u))$n)
}

#' ISO-like timestamp helper.
cops_ts <- function(x = as.numeric(Sys.time())) {
  format(as.POSIXct(x, origin = "1970-01-01", tz = "UTC"), "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC")
}

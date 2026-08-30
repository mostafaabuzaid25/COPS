# =============================================================================
# auth_rate_limit.R — Rate limiting for authentication endpoints
# =============================================================================
#
# In-memory sliding window stored in the auth SQLite DB for persistence.
# Tracks attempts by username and source IP.

library(DBI)

cops_rate_limit_check <- function(key, max_attempts, window_seconds) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  now <- as.numeric(Sys.time())
  window_start <- now - window_seconds

  # Use a small table created on demand
  dbExecute(con, "CREATE TABLE IF NOT EXISTS rate_limit_events (
    key TEXT NOT NULL,
    ts REAL NOT NULL
  )")
  dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_rate_key_ts ON rate_limit_events(key, ts)")

  # Clean old entries for this key
  dbExecute(con, "DELETE FROM rate_limit_events WHERE key = :k AND ts < :w",
            list(k = key, w = window_start))

  count <- as.integer(dbGetQuery(con,
    "SELECT COUNT(*) AS n FROM rate_limit_events WHERE key = :k AND ts >= :w",
    list(k = key, w = window_start))$n)

  if (count >= max_attempts) {
    return(list(allowed = FALSE, remaining = 0L))
  }

  dbExecute(con, "INSERT INTO rate_limit_events (key, ts) VALUES (:k, :t)",
            list(k = key, t = now))

  list(allowed = TRUE, remaining = as.integer(max_attempts - count - 1))
}

cops_rate_limit_login <- function(username, ip = "") {
  cfg <- cops_auth_cfg("rate_limit")
  win <- as.numeric(cfg$login_window_seconds %||% 300)
  max <- as.numeric(cfg$login_max_attempts %||% 10)
  cops_rate_limit_check(paste0("login:", tolower(username), ":", ip), max, win)
}

cops_rate_limit_enrollment <- function(ip = "") {
  cfg <- cops_auth_cfg("rate_limit")
  win <- as.numeric(cfg$token_window_seconds %||% 600)
  max <- as.numeric(cfg$token_max_attempts %||% 20)
  cops_rate_limit_check(paste0("enroll:", ip), max, win)
}

cops_rate_limit_https_ca <- function(username = "", ip = "") {
  cfg <- cops_auth_cfg("rate_limit")
  win <- as.numeric(cfg$https_ca_window_seconds %||% 600)
  max <- as.numeric(cfg$https_ca_max_attempts %||% 3)
  key_user <- tolower(substr(cops_or_dash(username, "unknown"), 1L, 64L))
  key_ip <- substr(cops_or_dash(ip, "unknown"), 1L, 64L)
  cops_rate_limit_check(paste0("https-ca:", key_user, ":", key_ip), max, win)
}

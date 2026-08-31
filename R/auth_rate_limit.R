# =============================================================================
# auth_rate_limit.R — Rate limiting for authentication endpoints
# =============================================================================
#
# In-memory sliding window stored in the auth SQLite DB for persistence.
# Tracks attempts by username and source IP.

library(DBI)

cops_rate_limit_check <- function(key, max_attempts, window_seconds,
                                  now = as.numeric(Sys.time())) {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))

  keys <- unique(as.character(key))
  keys <- keys[nzchar(keys)]
  if (length(keys) == 0L) return(list(allowed = FALSE, remaining = 0L))
  max_attempts <- max(1L, as.integer(max_attempts))
  window_seconds <- max(1, as.numeric(window_seconds))
  now <- as.numeric(now)
  window_start <- now - window_seconds

  # Use a small table created on demand
  dbExecute(con, "CREATE TABLE IF NOT EXISTS rate_limit_events (
    key TEXT NOT NULL,
    ts REAL NOT NULL
  )")
  dbExecute(con, "CREATE INDEX IF NOT EXISTS idx_rate_key_ts ON rate_limit_events(key, ts)")

  # Count and insert all dimensions in one transaction.  A username+IP pair
  # must satisfy both independent limits, preventing username or address
  # rotation from bypassing the shared endpoint budget.
  DBI::dbWithTransaction(con, {
    dbExecute(con, "DELETE FROM rate_limit_events WHERE ts < :w",
              list(w = now - 86400))
    counts <- vapply(keys, function(k) {
      as.integer(dbGetQuery(con,
        "SELECT COUNT(*) AS n FROM rate_limit_events WHERE key = :k AND ts >= :w",
        list(k = k, w = window_start))$n[1])
    }, integer(1))
    if (any(counts >= max_attempts)) {
      list(allowed = FALSE, remaining = 0L)
    } else {
      for (k in keys) {
        dbExecute(con, "INSERT INTO rate_limit_events (key, ts) VALUES (:k, :t)",
                  list(k = k, t = now))
      }
      list(allowed = TRUE,
           remaining = as.integer(max_attempts - max(counts) - 1L))
    }
  })
}

cops_rate_limit_login <- function(username, ip = "") {
  cfg <- cops_auth_cfg("rate_limit")
  win <- as.numeric(cfg$login_window_seconds %||% 300)
  max <- as.numeric(cfg$login_max_attempts %||% 10)
  user_key <- tolower(substr(cops_or_dash(username, "unknown"), 1L, 64L))
  ip_key <- substr(cops_or_dash(ip, "unknown"), 1L, 64L)
  cops_rate_limit_check(c(paste0("login:user:", user_key),
                          paste0("login:ip:", ip_key)), max, win)
}

cops_rate_limit_enrollment <- function(username = "", ip = "") {
  cfg <- cops_auth_cfg("rate_limit")
  win <- as.numeric(cfg$token_window_seconds %||% 600)
  max <- as.numeric(cfg$token_max_attempts %||% 20)
  user_key <- tolower(substr(cops_or_dash(username, "unknown"), 1L, 64L))
  ip_key <- substr(cops_or_dash(ip, "unknown"), 1L, 64L)
  cops_rate_limit_check(c(paste0("enroll:user:", user_key),
                          paste0("enroll:ip:", ip_key)), max, win)
}

cops_rate_limit_https_ca <- function(username = "", ip = "") {
  cfg <- cops_auth_cfg("rate_limit")
  win <- as.numeric(cfg$https_ca_window_seconds %||% 600)
  max <- as.numeric(cfg$https_ca_max_attempts %||% 3)
  key_user <- tolower(substr(cops_or_dash(username, "unknown"), 1L, 64L))
  key_ip <- substr(cops_or_dash(ip, "unknown"), 1L, 64L)
  cops_rate_limit_check(c(paste0("https-ca:user:", key_user),
                          paste0("https-ca:ip:", key_ip)), max, win)
}

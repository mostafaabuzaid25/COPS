# =============================================================================
# auth_storage.R — COPS authentication/access database
# =============================================================================
#
# Persistent SQLite store for:
#   * user_access
#   * password_credentials
#   * password_change_tokens
#   * auth_sessions
#   * audit_log
#
# Location: <COPS_AUTH_DB> (production)
# or a test path set by COPS_AUTH_DB env var.
#
# No plaintext passwords or tokens are stored.

library(DBI)
library(RSQLite)

# -----------------------------------------------------------------------------
# Paths and key helper
# -----------------------------------------------------------------------------

cops_auth_db_path <- function() {
  # Environment override (used by tests) takes precedence.
  env <- Sys.getenv("COPS_AUTH_DB", "")
  if (nzchar(env)) return(env)
  if (exists("cops_site")) {
    site <- cops_site()
    if (!is.null(site$auth_db) && nzchar(as.character(site$auth_db[1]))) return(as.character(site$auth_db[1]))
  }
  "/var/lib/cops-auth/auth.sqlite"
}

cops_auth_db_dir <- function() {
  dirname(cops_auth_db_path())
}

# -----------------------------------------------------------------------------
# Runtime auth store (sessions + rate-limit events)
#
# Privilege separation: auth.sqlite holds AUTHORIZATION state (accounts,
# credentials, capabilities, invitations) and must never be writable by the
# unprivileged UI process.  Sessions and login rate-limit counters are
# ephemeral runtime state — they live in a second database the UI may own,
# so cops-ui needs only read access on auth.sqlite.  cops-api reads this
# file to validate X-COPS-Session headers.
# -----------------------------------------------------------------------------

cops_auth_runtime_db_path <- function() {
  env <- Sys.getenv("COPS_AUTH_RUNTIME_DB", "")
  if (nzchar(env)) return(env)
  # A process env-pinned auth DB is the standard fixture/test scoping
  # mechanism; the runtime store (ephemeral sessions + rate-limit events)
  # must follow it or fixture logins silently write to the production
  # path.  An explicit site.yml auth_runtime_db still wins for real
  # deployments that pin the two stores to different volumes.
  auth_env <- Sys.getenv("COPS_AUTH_DB", "")
  if (nzchar(auth_env)) return(file.path(dirname(auth_env), "runtime.sqlite"))
  if (exists("cops_site")) {
    site <- cops_site()
    if (!is.null(site$auth_runtime_db) &&
        nzchar(as.character(site$auth_runtime_db[1])))
      return(as.character(site$auth_runtime_db[1]))
  }
  file.path(cops_auth_db_dir(), "runtime.sqlite")
}

#' Schema for the runtime store — created on demand, idempotent.
cops_auth_runtime_schema <- function() {
  c(
    "CREATE TABLE IF NOT EXISTS auth_sessions (
      session_id_hash TEXT PRIMARY KEY,
      username TEXT NOT NULL,
      auth_method TEXT,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      last_activity_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      expires_at TEXT NOT NULL,
      source_ip TEXT,
      user_agent TEXT,
      status TEXT NOT NULL DEFAULT 'ACTIVE',
      revoked_reason TEXT,
      revoked_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_auth_sessions_user ON auth_sessions(username, status)",
    "CREATE TABLE IF NOT EXISTS rate_limit_events (
      key TEXT NOT NULL,
      ts REAL NOT NULL
    )",
    "CREATE INDEX IF NOT EXISTS idx_rate_key_ts ON rate_limit_events(key, ts)",
    "CREATE TABLE IF NOT EXISTS cas_transfers (
      code_hash TEXT PRIMARY KEY,
      username TEXT NOT NULL,
      source_ip TEXT,
      created_at REAL NOT NULL,
      expires_at REAL NOT NULL,
      used_at REAL
    )",
    "CREATE TABLE IF NOT EXISTS cas_tickets (
      ticket_hash TEXT PRIMARY KEY,
      username TEXT,
      validated_at REAL
    )"
  )
}

.cops_auth_runtime_ready <- new.env(parent = emptyenv())

#' Open the runtime auth database, ensuring its small schema exists.
cops_auth_runtime_db <- function() {
  path <- cops_auth_runtime_db_path()
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE,
             mode = "0750")
  con <- dbConnect(RSQLite::SQLite(), path)
  ready <- FALSE
  on.exit({
    if (!ready) tryCatch(DBI::dbDisconnect(con), error = function(e) NULL)
  }, add = TRUE)
  DBI::dbExecute(con, "PRAGMA busy_timeout = 15000")
  DBI::dbExecute(con, "PRAGMA foreign_keys = ON")
  if (!isTRUE(.cops_auth_runtime_ready[[path]])) {
    jm <- tolower(Sys.getenv("COPS_SQLITE_JOURNAL", "wal"))
    if (!jm %in% c("wal","delete","truncate","persist")) jm <- "wal"
    tryCatch(DBI::dbExecute(con, sprintf("PRAGMA journal_mode = %s", jm)),
             error = function(e) NULL)
    for (stmt in cops_auth_runtime_schema()) dbExecute(con, stmt)
    # One-time migration: sessions created before the split still live in
    # auth.sqlite — copy ACTIVE rows over so nobody is logged out by the
    # deployment.  Best-effort; a missing/empty legacy table is fine.
    tryCatch({
      n <- DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM auth_sessions")$n
      auth_path <- cops_auth_db_path()
      if (n == 0 && file.exists(auth_path) &&
          !identical(normalizePath(path), normalizePath(auth_path))) {
        DBI::dbExecute(con, "ATTACH DATABASE :p AS oldauth",
                       list(p = auth_path))
        on.exit(tryCatch(
          DBI::dbExecute(con, "DETACH DATABASE oldauth"),
          error = function(e) NULL), add = TRUE)
        if (DBI::dbExistsTable(con, "oldauth.auth_sessions")) {
          DBI::dbExecute(con, paste(
            "INSERT OR IGNORE INTO auth_sessions",
            " (session_id_hash, username, auth_method, created_at,",
            " last_activity_at, expires_at, source_ip, user_agent, status)",
            " SELECT session_id_hash, username, auth_method, created_at,",
            " last_activity_at, expires_at, source_ip, user_agent, status",
            " FROM oldauth.auth_sessions WHERE status = 'ACTIVE'"))
        }
        DBI::dbExecute(con, "DETACH DATABASE oldauth")
      }
    }, error = function(e) NULL)
    .cops_auth_runtime_ready[[path]] <- TRUE
  }
  ready <- TRUE
  con
}

#' Ensure the database directory exists. Returns the path.
cops_ensure_auth_db_dir <- function() {
  d <- cops_auth_db_dir()
  if (!dir.exists(d)) {
    dir.create(d, recursive = TRUE, showWarnings = FALSE, mode = "0750")
  }
  d
}

#' Open the SQLite database. Creates the file on first use.
cops_auth_db <- function() {
  cops_ensure_auth_db_dir()
  con <- dbConnect(RSQLite::SQLite(), cops_auth_db_path())
  ready <- FALSE
  on.exit({
    if (!ready) tryCatch(DBI::dbDisconnect(con), error = function(e) NULL)
  }, add = TRUE)
  # Authentication is read and written by the Shiny process, timer workers,
  # and administrative CLIs.  A zero SQLite busy timeout turns a harmless
  # short writer overlap into a login/enrollment failure.  Keep every
  # connection bounded, foreign-key aware, and willing to wait for the active
  # writer instead of failing immediately.
  DBI::dbExecute(con, "PRAGMA busy_timeout = 15000")
  DBI::dbExecute(con, "PRAGMA foreign_keys = ON")
  ready <- TRUE
  con
}

#' Close a database connection safely.
cops_auth_db_close <- function(con) {
  tryCatch(dbDisconnect(con), error = function(e) NULL)
}

# -----------------------------------------------------------------------------
# Schema creation / migration
# -----------------------------------------------------------------------------

cops_auth_schema <- function() {
  c(
    "CREATE TABLE IF NOT EXISTS user_access (
      username TEXT PRIMARY KEY,
      state TEXT NOT NULL DEFAULT 'PENDING',
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      created_by TEXT,
      updated_by TEXT,
      reason TEXT,
      notes TEXT,
      allowed_at TEXT,
      allowed_by TEXT,
      banned_at TEXT,
      banned_by TEXT,
      previous_state TEXT
    )",
    "CREATE TABLE IF NOT EXISTS password_credentials (
      username TEXT PRIMARY KEY,
      password_hash TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'DISABLED',
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      password_changed_at TEXT
    )",
    "CREATE TABLE IF NOT EXISTS temporary_password_credentials (
      username TEXT PRIMARY KEY,
      password_hash TEXT NOT NULL,
      purpose TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'PENDING_DELIVERY',
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      expires_at TEXT NOT NULL
    )",
    "CREATE TABLE IF NOT EXISTS password_change_tokens (
      token_hash TEXT PRIMARY KEY,
      username TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      expires_at TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'ACTIVE',
      source_ip TEXT,
      used_at TEXT,
      revoked_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_password_change_tokens_user ON password_change_tokens(username, status)",
    "CREATE TABLE IF NOT EXISTS auth_sessions (
      session_id_hash TEXT PRIMARY KEY,
      username TEXT NOT NULL,
      auth_method TEXT,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      last_activity_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      expires_at TEXT NOT NULL,
      source_ip TEXT,
      user_agent TEXT,
      status TEXT NOT NULL DEFAULT 'ACTIVE',
      revoked_reason TEXT,
      revoked_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_auth_sessions_user ON auth_sessions(username, status)",

    "CREATE TABLE IF NOT EXISTS user_capabilities (
      username TEXT NOT NULL,
      capability TEXT NOT NULL,
      granted_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      granted_by TEXT,
      reason TEXT,
      PRIMARY KEY (username, capability)
    )",
    "CREATE INDEX IF NOT EXISTS idx_user_capabilities_user ON user_capabilities(username)",
    "CREATE INDEX IF NOT EXISTS idx_user_capabilities_cap ON user_capabilities(capability)",

    "CREATE TABLE IF NOT EXISTS invitations (
      invitation_id TEXT PRIMARY KEY,
      code_hash TEXT NOT NULL,
      type TEXT NOT NULL,
      target TEXT NOT NULL,
      role TEXT,
      created_by TEXT,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      expires_at TEXT,
      max_uses INTEGER DEFAULT 1,
      use_count INTEGER DEFAULT 0,
      status TEXT DEFAULT 'ACTIVE',
      revoked_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_invitations_hash ON invitations(code_hash)",
    "CREATE INDEX IF NOT EXISTS idx_invitations_target ON invitations(target, status)",
    "CREATE TABLE IF NOT EXISTS audit_log (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      timestamp TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      actor TEXT,
      event TEXT NOT NULL,
      target_user TEXT,
      result TEXT,
      source_ip TEXT,
      session_id TEXT,
      reason TEXT,
      metadata TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_audit_log_user ON audit_log(target_user)",
    "CREATE INDEX IF NOT EXISTS idx_audit_log_event ON audit_log(event, timestamp)"
  )
}

#' Create tables if missing. Safe to call on every app startup.
cops_auth_init_db <- function() {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  # WAL lets authentication readers continue while an audit/session write is
  # committed.  The pragma is initialization work, not something every
  # request should repeat.
  jm <- tolower(Sys.getenv("COPS_SQLITE_JOURNAL", "wal"))
  if (!jm %in% c("wal","delete","truncate","persist")) jm <- "wal"
  tryCatch(DBI::dbExecute(con, sprintf("PRAGMA journal_mode = %s", jm)),
           error = function(e) NULL)
  DBI::dbExecute(con, "PRAGMA synchronous = NORMAL")
  DBI::dbExecute(con, "PRAGMA secure_delete = ON")
  for (stmt in cops_auth_schema()) {
    dbExecute(con, stmt)
  }
  # TOTP was removed in schema v2. Secure-delete the legacy encrypted secrets
  # and their now-obsolete email proof tokens during the first v2 startup.
  legacy_auth_present <- any(vapply(c("totp_users", "enrollment_tokens"),
    function(table) DBI::dbExistsTable(con, table), logical(1)))
  for (legacy_table in c("totp_users", "enrollment_tokens")) {
    if (DBI::dbExistsTable(con, legacy_table)) {
      DBI::dbExecute(con, paste("DROP TABLE", legacy_table))
    }
  }
  # Sessions moved to the runtime DB.  Opening it here (before any revoke)
  # triggers its one-time migration that copies still-ACTIVE rows out of
  # this database's legacy auth_sessions table.
  tryCatch({
    rcon <- cops_auth_runtime_db()
    cops_auth_db_close(rcon)
  }, error = function(e) NULL)
  if (isTRUE(legacy_auth_present) &&
      DBI::dbExistsTable(con, "auth_sessions")) {
    DBI::dbExecute(con, paste(
      "UPDATE auth_sessions SET status = 'REVOKED', revoked_at = strftime('%Y-%m-%dT%H:%M:%fZ','now'),",
      "revoked_reason = 'auth_scheme_migration' WHERE status = 'ACTIVE'"
    ))
  }
  # Revoke leftover ACTIVE rows so the stale table in this database can
  # never be mistaken for live session state.
  if (DBI::dbExistsTable(con, "auth_sessions")) {
    DBI::dbExecute(con, paste(
      "UPDATE auth_sessions SET status = 'REVOKED',",
      " revoked_at = strftime('%Y-%m-%dT%H:%M:%fZ','now'),",
      " revoked_reason = 'session_store_migration'",
      " WHERE status = 'ACTIVE'"))
  }
  # Schema version marker (kept in a simple singleton table)
  dbExecute(con, "CREATE TABLE IF NOT EXISTS _schema_version (version INTEGER PRIMARY KEY)")
  if (dbGetQuery(con, "SELECT COUNT(*) AS n FROM _schema_version")$n == 0) {
    dbExecute(con, "INSERT INTO _schema_version(version) VALUES (2)")
  } else {
    dbExecute(con, "UPDATE _schema_version SET version = 2")
  }
  TRUE
}

#' Reset the database (used in tests only).
cops_auth_reset_db <- function() {
  con <- cops_auth_db()
  on.exit(cops_auth_db_close(con))
  for (t in c("_schema_version", "audit_log", "auth_sessions", "password_change_tokens", "temporary_password_credentials", "password_credentials", "enrollment_tokens", "totp_users", "user_access", "user_capabilities", "invitations")) {
    tryCatch(dbExecute(con, sprintf("DROP TABLE IF EXISTS %s", t)), error = function(e) NULL)
  }
  rcon <- cops_auth_runtime_db()
  tryCatch({
    for (t in c("auth_sessions", "rate_limit_events")) {
      dbExecute(rcon, sprintf("DROP TABLE IF EXISTS %s", t))
    }
  }, error = function(e) NULL)
  cops_auth_db_close(rcon)
  rm(list = ls(.cops_auth_runtime_ready), envir = .cops_auth_runtime_ready)
  cops_auth_init_db()
}

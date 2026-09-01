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
  tryCatch(DBI::dbExecute(con, "PRAGMA journal_mode = WAL"),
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
  if (isTRUE(legacy_auth_present)) {
    DBI::dbExecute(con, paste(
      "UPDATE auth_sessions SET status = 'REVOKED', revoked_at = strftime('%Y-%m-%dT%H:%M:%fZ','now'),",
      "revoked_reason = 'auth_scheme_migration' WHERE status = 'ACTIVE'"
    ))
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
  cops_auth_init_db()
}

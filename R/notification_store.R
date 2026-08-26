# R/notification_store.R — persistent notification SQLite store
#
# Stores events, outbox, delivery attempts, suppression and report runs.
# Production and development databases are isolated by KSL_ENV.

ksl_notification_db_dir <- function() {
  site <- if (exists("ksl_site")) ksl_site() else list()
  if (!is.null(site$lib_dir) && nzchar(as.character(site$lib_dir[1]))) as.character(site$lib_dir[1]) else "/var/lib/cops"
}

ksl_notification_db_path <- function() {
  base <- ksl_notification_db_dir()
  if (!dir.exists(base)) dir.create(base, recursive = TRUE, mode = "0700")
  if (identical(Sys.getenv("KSL_ENV"), "development")) {
    file.path(base, "notifications-dev.sqlite")
  } else {
    file.path(base, "notifications.sqlite")
  }
}

ksl_notify_db <- function() {
  path <- ksl_notification_db_path()
  if (!requireNamespace("RSQLite", quietly = TRUE)) {
    stop("RSQLite is required for the notification database")
  }
  con <- DBI::dbConnect(RSQLite::SQLite(), path)
  if (Sys.info()["sysname"] == "Linux") {
    Sys.chmod(path, mode = "0600")
  }
  con
}

ksl_notify_init_db <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  schema <- c(
    "CREATE TABLE IF NOT EXISTS events (
      event_id      TEXT PRIMARY KEY,
      event_type    TEXT NOT NULL,
      category      TEXT NOT NULL,
      severity      TEXT NOT NULL,
      status        TEXT NOT NULL,
      hostname      TEXT,
      cluster       TEXT,
      rack          TEXT,
      component     TEXT,
      source        TEXT,
      summary       TEXT,
      details       TEXT,
      first_seen    TEXT NOT NULL,
      last_seen     TEXT NOT NULL,
      resolved_at   TEXT,
      previous_value TEXT,
      current_value  TEXT,
      recommendation TEXT,
      fingerprint   TEXT NOT NULL,
      occurrence_count INTEGER DEFAULT 1,
      snapshot_timestamp TEXT,
      metadata      TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_events_status ON events(status)",
    "CREATE INDEX IF NOT EXISTS idx_events_fingerprint ON events(fingerprint)",
    "CREATE INDEX IF NOT EXISTS idx_events_severity ON events(severity)",
    "CREATE INDEX IF NOT EXISTS idx_events_first_seen ON events(first_seen)",

    "CREATE TABLE IF NOT EXISTS outbox (
      message_id    TEXT PRIMARY KEY,
      event_id      TEXT,
      template      TEXT NOT NULL,
      test_mode     INTEGER DEFAULT 0,
      recipient     TEXT NOT NULL,
      subject       TEXT NOT NULL,
      body_text     TEXT,
      body_html     TEXT,
      created_at    TEXT NOT NULL,
      attempt_count INTEGER DEFAULT 0,
      last_attempt_at TEXT,
      sent_at       TEXT,
      status        TEXT DEFAULT 'PENDING',
      error_summary TEXT,
      transport     TEXT,
      transport_id  TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_outbox_status ON outbox(status)",

    "CREATE TABLE IF NOT EXISTS delivery_attempts (
      attempt_id    TEXT PRIMARY KEY,
      message_id    TEXT NOT NULL,
      attempted_at  TEXT NOT NULL,
      status        TEXT NOT NULL,
      error_summary TEXT,
      transport     TEXT
    )",

    "CREATE TABLE IF NOT EXISTS suppression (
      fingerprint   TEXT PRIMARY KEY,
      until         TEXT,
      reason        TEXT
    )",

    "CREATE TABLE IF NOT EXISTS report_runs (
      run_id        TEXT PRIMARY KEY,
      report_type   TEXT NOT NULL,
      generated_at  TEXT NOT NULL,
      sent_at       TEXT,
      sent_to       TEXT,
      status        TEXT,
      error_summary TEXT
    )",

    "CREATE TABLE IF NOT EXISTS notification_rules (
      rule_id        TEXT PRIMARY KEY,
      name           TEXT NOT NULL,
      description    TEXT,
      enabled        INTEGER DEFAULT 1,
      is_builtin     INTEGER DEFAULT 0,
      metric         TEXT NOT NULL,
      metric_source  TEXT,
      operator       TEXT NOT NULL,
      threshold      TEXT,
      threshold2     TEXT,
      duration       INTEGER DEFAULT 0,
      scope_type     TEXT,
      scope_value    TEXT,
      severity       TEXT NOT NULL,
      notification_type TEXT,
      recipient_group TEXT,
      subject_template TEXT NOT NULL,
      body_template    TEXT NOT NULL,
      recovery_enabled INTEGER DEFAULT 0,
      recovery_operator TEXT,
      recovery_threshold TEXT,
      recovery_subject_template TEXT,
      recovery_body_template    TEXT,
      cooldown_seconds INTEGER DEFAULT 0,
      repeat_interval  INTEGER DEFAULT 0,
      schedule         TEXT,
      logical_type     TEXT DEFAULT 'basic',
      conditions       TEXT,
      created_at       TEXT NOT NULL,
      created_by       TEXT,
      updated_at       TEXT,
      updated_by       TEXT,
      last_triggered   TEXT,
      trigger_count    INTEGER DEFAULT 0,
      deleted_at       TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_rules_enabled ON notification_rules(enabled, deleted_at)",

    "CREATE TABLE IF NOT EXISTS notification_rule_state (
      rule_id        TEXT NOT NULL,
      hostname       TEXT,
      triggered_at   TEXT,
      recovered_at   TEXT,
      last_value     TEXT,
      last_evaluated TEXT,
      fingerprint    TEXT,
      severity       TEXT,
      PRIMARY KEY (rule_id, hostname)
    )",
    "CREATE INDEX IF NOT EXISTS idx_rule_state_rule ON notification_rule_state(rule_id)",

    "CREATE TABLE IF NOT EXISTS notification_rule_events (
      event_id       TEXT PRIMARY KEY,
      rule_id        TEXT NOT NULL,
      hostname       TEXT,
      event_type     TEXT NOT NULL,
      severity       TEXT NOT NULL,
      status         TEXT NOT NULL,
      summary        TEXT,
      details        TEXT,
      current_value  TEXT,
      previous_value TEXT,
      threshold      TEXT,
      triggered_at   TEXT NOT NULL,
      last_seen      TEXT,
      resolved_at    TEXT,
      occurrence_count INTEGER DEFAULT 1,
      test_mode      INTEGER DEFAULT 0,
      metadata       TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_rule_events_rule ON notification_rule_events(rule_id)"
  )

  for (sql in schema) {
    DBI::dbExecute(con, sql)
  }

  # --- Migrations: add columns that were missing in older databases ---
  migrate <- c(
    "ALTER TABLE outbox ADD COLUMN test_mode INTEGER DEFAULT 0",
    "ALTER TABLE notification_rule_events ADD COLUMN last_seen TEXT",
    "ALTER TABLE notification_rule_events ADD COLUMN occurrence_count INTEGER DEFAULT 1",
    "ALTER TABLE notification_rule_events ADD COLUMN test_mode INTEGER DEFAULT 0"
  )
  for (sql in migrate) {
    tryCatch(DBI::dbExecute(con, sql), error = function(e) NULL)
  }

  invisible(con)
}

ksl_notify_event_exists <- function(fingerprint, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  rows <- DBI::dbGetQuery(con,
    "SELECT event_id, status, occurrence_count, last_seen, current_value FROM events WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(fingerprint))
  if (nrow(rows) == 0) return(NULL)
  as.list(rows[1, , drop = FALSE])
}

ksl_na_text <- function(x) if (is.null(x) || length(x) == 0) NA_character_ else as.character(x)[1]

ksl_notify_store_event <- function(ev, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  existing <- ksl_notify_event_exists(ev$fingerprint, con)

  if (is.null(existing)) {
    ev$event_id <- ev$event_id %||% paste0("EV", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
    ev$first_seen <- ev$first_seen %||% now
    ev$last_seen <- now
    ev$occurrence_count <- 1L
    ev$resolved_at <- ev$resolved_at %||% NA_character_
    ev$metadata <- as.character(jsonlite::toJSON(ev$metadata %||% list(), auto_unbox = TRUE))
    DBI::dbExecute(con,
      "INSERT INTO events (event_id, event_type, category, severity, status, hostname, cluster, rack, component,
        source, summary, details, first_seen, last_seen, resolved_at, previous_value, current_value,
        recommendation, fingerprint, occurrence_count, snapshot_timestamp, metadata)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
      params = list(
        ksl_na_text(ev$event_id), ksl_na_text(ev$event_type), ksl_na_text(ev$category),
        ksl_na_text(ev$severity), ksl_na_text(ev$status), ksl_na_text(ev$hostname),
        ksl_na_text(ev$cluster), ksl_na_text(ev$rack), ksl_na_text(ev$component),
        ksl_na_text(ev$source), ksl_na_text(ev$summary), ksl_na_text(ev$details),
        ksl_na_text(ev$first_seen), ksl_na_text(ev$last_seen), ksl_na_text(ev$resolved_at),
        ksl_na_text(ev$previous_value), ksl_na_text(ev$current_value), ksl_na_text(ev$recommendation),
        ksl_na_text(ev$fingerprint), ksl_na_text(ev$occurrence_count), ksl_na_text(ev$snapshot_timestamp),
        ksl_na_text(ev$metadata)))
    return(ev)
  }

  # Update existing open event.
  DBI::dbExecute(con,
    "UPDATE events SET last_seen = ?, current_value = ?, occurrence_count = occurrence_count + 1, snapshot_timestamp = ?
     WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now, ksl_na_text(ev$current_value %||% ev$details), ksl_na_text(ev$snapshot_timestamp), ksl_na_text(ev$fingerprint)))
  c(existing, list(updated = TRUE))
}

ksl_notify_resolve_event <- function(fingerprint, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "UPDATE events SET status = 'RECOVERED', resolved_at = ?
     WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now, fingerprint))
}

ksl_notify_queue <- function(recipient, template, subject, body_text, body_html = NULL,
                             event_id = NULL, test_mode = FALSE, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  msg_id <- paste0("MSG", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "INSERT INTO outbox (message_id, event_id, template, test_mode, recipient, subject, body_text, body_html,
        created_at, status) VALUES (?,?,?,?,?,?,?,?,?,?)",
    params = list(
      msg_id, ksl_na_text(event_id), ksl_na_text(template), as.integer(isTRUE(test_mode)),
      ksl_na_text(recipient), ksl_na_text(subject), ksl_na_text(body_text),
      ksl_na_text(body_html %||% NA_character_), now, "PENDING"))
  msg_id
}

ksl_notify_outbox_pending <- function(limit = 50, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  DBI::dbGetQuery(con,
    "SELECT * FROM outbox WHERE status IN ('PENDING','RETRY') AND (attempt_count < ?)
     ORDER BY created_at ASC LIMIT ?",
    params = list(KSL_NOTIFICATION_CFG$delivery$max_retries, limit))
}

ksl_notify_update_message <- function(msg_id, status, error = NULL, transport = NULL, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  if (status %in% c("SENT")) {
    DBI::dbExecute(con,
      "UPDATE outbox SET status = ?, sent_at = ?, transport = ?, error_summary = ?
       WHERE message_id = ?",
      params = list(ksl_na_text(status), now, ksl_na_text(transport), ksl_na_text(error), ksl_na_text(msg_id)))
  } else {
    DBI::dbExecute(con,
      "UPDATE outbox SET status = ?, last_attempt_at = ?, attempt_count = attempt_count + 1,
        error_summary = ?, transport = ? WHERE message_id = ?",
      params = list(ksl_na_text(status), now, ksl_na_text(error), ksl_na_text(transport), ksl_na_text(msg_id)))
  }
}

ksl_notify_record_attempt <- function(msg_id, status, error = NULL, transport = NULL, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  attempt_id <- paste0("ATT", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
  DBI::dbExecute(con,
    "INSERT INTO delivery_attempts (attempt_id, message_id, attempted_at, status, error_summary, transport)
     VALUES (?,?,?,?,?,?)",
    params = list(
      attempt_id, ksl_na_text(msg_id), format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
      ksl_na_text(status), ksl_na_text(error), ksl_na_text(transport)))
}

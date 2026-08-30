# R/notification_store.R — persistent notification SQLite store
#
# Stores events, outbox, delivery attempts, suppression and report runs.
# Production and development databases are isolated by COPS_ENV.

cops_notification_db_dir <- function() {
  site <- if (exists("cops_site")) cops_site() else list()
  if (!is.null(site$lib_dir) && nzchar(as.character(site$lib_dir[1]))) as.character(site$lib_dir[1]) else "/var/lib/cops"
}

cops_notification_db_path <- function() {
  base <- cops_notification_db_dir()
  if (!dir.exists(base)) dir.create(base, recursive = TRUE, mode = "0700")
  if (identical(Sys.getenv("COPS_ENV"), "development")) {
    file.path(base, "notifications-dev.sqlite")
  } else {
    file.path(base, "notifications.sqlite")
  }
}

cops_notify_db <- function() {
  path <- cops_notification_db_path()
  if (!requireNamespace("RSQLite", quietly = TRUE)) {
    stop("RSQLite is required for the notification database")
  }
  con <- DBI::dbConnect(RSQLite::SQLite(), path)
  # Multiple Shiny sessions and the background worker may read the same store.
  # WAL keeps readers from blocking the writer; busy_timeout converts brief
  # contention into a wait instead of dropping a rule evaluation.
  DBI::dbExecute(con, "PRAGMA busy_timeout = 15000")
  tryCatch(DBI::dbExecute(con, "PRAGMA journal_mode = WAL"), error = function(e) NULL)
  DBI::dbExecute(con, "PRAGMA synchronous = NORMAL")
  if (Sys.info()["sysname"] == "Linux") {
    Sys.chmod(path, mode = "0600")
  }
  con
}

cops_notify_init_db <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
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
      transport_id  TEXT,
      dedupe_key    TEXT,
      next_attempt_at TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_outbox_status ON outbox(status)",
    "CREATE INDEX IF NOT EXISTS idx_outbox_event_id ON outbox(event_id)",

    "CREATE TABLE IF NOT EXISTS delivery_attempts (
      attempt_id    TEXT PRIMARY KEY,
      message_id    TEXT NOT NULL,
      attempted_at  TEXT NOT NULL,
      status        TEXT NOT NULL,
      error_summary TEXT,
      transport     TEXT,
      exit_code     INTEGER,
      transport_response TEXT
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
      batch_window_seconds INTEGER DEFAULT 300,
      schedule         TEXT,
      logical_type     TEXT DEFAULT 'basic',
      conditions       TEXT,
      created_at       TEXT NOT NULL,
      created_by       TEXT,
      updated_at       TEXT,
      updated_by       TEXT,
      last_triggered   TEXT,
      trigger_count    INTEGER DEFAULT 0,
      last_evaluated   TEXT,
      evaluation_status TEXT DEFAULT 'NEVER',
      evaluation_detail TEXT,
      scope_count      INTEGER DEFAULT 0,
      metric_count     INTEGER DEFAULT 0,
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
      active         INTEGER DEFAULT 0,
      active_incident_id TEXT,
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
    ,
    "CREATE TABLE IF NOT EXISTS notification_rule_transitions (
      transition_id TEXT PRIMARY KEY,
      incident_id   TEXT NOT NULL,
      rule_id       TEXT NOT NULL,
      hostname      TEXT NOT NULL,
      transition    TEXT NOT NULL,
      observed_at   TEXT NOT NULL,
      observed_epoch INTEGER NOT NULL,
      current_value TEXT,
      unit          TEXT,
      cluster       TEXT,
      rack          TEXT,
      test_mode     INTEGER DEFAULT 0,
      status        TEXT DEFAULT 'PENDING',
      batch_id      TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_rule_transitions_pending
       ON notification_rule_transitions(status, rule_id, observed_epoch)"
    ,
    "CREATE TABLE IF NOT EXISTS custom_rules (
      rule_id        TEXT PRIMARY KEY,
      name           TEXT NOT NULL,
      description    TEXT,
      enabled        INTEGER DEFAULT 1,
      script_type    TEXT NOT NULL,
      script_text    TEXT NOT NULL,
      output_type    TEXT NOT NULL,
      interval_months  INTEGER DEFAULT 0,
      interval_days    INTEGER DEFAULT 0,
      interval_hours   INTEGER DEFAULT 0,
      interval_minutes INTEGER DEFAULT 0,
      interval_seconds INTEGER DEFAULT 0,
      dry_run        INTEGER DEFAULT 0,
      scope_type     TEXT,
      scope_value    TEXT,
      recipient_group TEXT,
      last_run       TEXT,
      last_status    TEXT,
      last_output    TEXT,
      next_run       TEXT,
      created_at     TEXT NOT NULL,
      created_by     TEXT,
      updated_at     TEXT,
      updated_by     TEXT,
      deleted_at     TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_custom_rules_enabled
       ON custom_rules(enabled, deleted_at, next_run)"
  )

  for (sql in schema) {
    DBI::dbExecute(con, sql)
  }

  # --- Migrations: add columns that were missing in older databases ---
  migrate <- c(
    "ALTER TABLE outbox ADD COLUMN test_mode INTEGER DEFAULT 0",
    "ALTER TABLE notification_rule_events ADD COLUMN last_seen TEXT",
    "ALTER TABLE notification_rule_events ADD COLUMN occurrence_count INTEGER DEFAULT 1",
    "ALTER TABLE notification_rule_events ADD COLUMN test_mode INTEGER DEFAULT 0",
    "ALTER TABLE notification_rules ADD COLUMN batch_window_seconds INTEGER DEFAULT 300",
    "ALTER TABLE notification_rule_state ADD COLUMN active INTEGER DEFAULT 0",
    "ALTER TABLE notification_rule_state ADD COLUMN active_incident_id TEXT",
    "ALTER TABLE outbox ADD COLUMN dedupe_key TEXT",
    "ALTER TABLE outbox ADD COLUMN next_attempt_at TEXT",
    "ALTER TABLE delivery_attempts ADD COLUMN exit_code INTEGER",
    "ALTER TABLE delivery_attempts ADD COLUMN transport_response TEXT",
    "ALTER TABLE notification_rules ADD COLUMN last_evaluated TEXT",
    "ALTER TABLE notification_rules ADD COLUMN evaluation_status TEXT DEFAULT 'NEVER'",
    "ALTER TABLE notification_rules ADD COLUMN evaluation_detail TEXT",
    "ALTER TABLE notification_rules ADD COLUMN scope_count INTEGER DEFAULT 0",
    "ALTER TABLE notification_rules ADD COLUMN metric_count INTEGER DEFAULT 0",
    "ALTER TABLE custom_rules ADD COLUMN scope_type TEXT",
    "ALTER TABLE custom_rules ADD COLUMN scope_value TEXT",
    "ALTER TABLE custom_rules ADD COLUMN recipient_group TEXT"
  )
  for (sql in migrate) {
    tryCatch(DBI::dbExecute(con, sql), error = function(e) NULL)
  }
  # Custom rules are remote fan-out table reports. Older text-mode rows are
  # migrated to the normalized per-node CSV table contract.
  tryCatch(DBI::dbExecute(con,
    "UPDATE custom_rules SET output_type='csv' WHERE output_type IS NULL OR output_type!='csv'"),
    error = function(e) NULL)
  # A batch/recipient pair is allowed to enter the outbox exactly once. The
  # partial index keeps legacy messages without a key valid.
  tryCatch(DBI::dbExecute(con,
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_outbox_dedupe
       ON outbox(dedupe_key) WHERE dedupe_key IS NOT NULL"), error = function(e) NULL)
  tryCatch(DBI::dbExecute(con,
    "CREATE INDEX IF NOT EXISTS idx_outbox_due
       ON outbox(status, next_attempt_at, created_at)"), error = function(e) NULL)

  invisible(con)
}

cops_notify_event_exists <- function(fingerprint, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  rows <- DBI::dbGetQuery(con,
    "SELECT event_id, status, occurrence_count, last_seen, current_value FROM events WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(fingerprint))
  if (nrow(rows) == 0) return(NULL)
  as.list(rows[1, , drop = FALSE])
}

cops_na_text <- function(x) if (is.null(x) || length(x) == 0) NA_character_ else as.character(x)[1]

cops_notify_store_event <- function(ev, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  existing <- cops_notify_event_exists(ev$fingerprint, con)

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
        cops_na_text(ev$event_id), cops_na_text(ev$event_type), cops_na_text(ev$category),
        cops_na_text(ev$severity), cops_na_text(ev$status), cops_na_text(ev$hostname),
        cops_na_text(ev$cluster), cops_na_text(ev$rack), cops_na_text(ev$component),
        cops_na_text(ev$source), cops_na_text(ev$summary), cops_na_text(ev$details),
        cops_na_text(ev$first_seen), cops_na_text(ev$last_seen), cops_na_text(ev$resolved_at),
        cops_na_text(ev$previous_value), cops_na_text(ev$current_value), cops_na_text(ev$recommendation),
        cops_na_text(ev$fingerprint), cops_na_text(ev$occurrence_count), cops_na_text(ev$snapshot_timestamp),
        cops_na_text(ev$metadata)))
    return(ev)
  }

  # Update existing open event.
  DBI::dbExecute(con,
    "UPDATE events SET last_seen = ?, current_value = ?, occurrence_count = occurrence_count + 1, snapshot_timestamp = ?
     WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now, cops_na_text(ev$current_value %||% ev$details), cops_na_text(ev$snapshot_timestamp), cops_na_text(ev$fingerprint)))
  c(existing, list(updated = TRUE))
}

cops_notify_resolve_event <- function(fingerprint, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "UPDATE events SET status = 'RECOVERED', resolved_at = ?
     WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now, fingerprint))
}

cops_notify_queue <- function(recipient, template, subject, body_text, body_html = NULL,
                             event_id = NULL, test_mode = FALSE,
                             dedupe_key = NULL, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  recipient <- cops_sanitize_recipient(recipient)
  if (!cops_email_valid(recipient)) stop("Invalid notification recipient: ", recipient)
  dedupe_key <- cops_or_dash(dedupe_key, "")
  if (nzchar(dedupe_key)) {
    existing <- DBI::dbGetQuery(con,
      "SELECT message_id FROM outbox WHERE dedupe_key = ? LIMIT 1",
      params = list(dedupe_key))
    if (nrow(existing) > 0) return(existing$message_id[1])
  }

  msg_id <- paste0("MSG", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  status <- "PENDING"
  error_summary <- NA_character_

  # Avoid a mail storm if several rules flap together. Tests are explicitly
  # requested by an administrator and remain exempt from this production cap.
  if (!isTRUE(test_mode) && !identical(template, "test_email")) {
    max_hour <- suppressWarnings(as.integer(COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour %||% 12L))
    max_pending <- suppressWarnings(as.integer(COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient %||% 5L))
    since <- format(Sys.time() - 3600, "%Y-%m-%dT%H:%M:%S%z")
    sent_recent <- DBI::dbGetQuery(con,
      "SELECT count(*) AS n FROM outbox WHERE recipient = ? AND test_mode = 0
       AND created_at >= ? AND status IN ('PENDING','RETRY','SENT')",
      params = list(recipient, since))$n[1]
    pending <- DBI::dbGetQuery(con,
      "SELECT count(*) AS n FROM outbox WHERE recipient = ? AND test_mode = 0
       AND status IN ('PENDING','RETRY')", params = list(recipient))$n[1]
    if ((!is.na(max_hour) && max_hour > 0 && sent_recent >= max_hour) ||
        (!is.na(max_pending) && max_pending > 0 && pending >= max_pending)) {
      status <- "SUPPRESSED"
      error_summary <- if (pending >= max_pending) "recipient pending-message safety cap" else "recipient hourly safety cap"
    }
  }
  DBI::dbExecute(con,
    "INSERT INTO outbox (message_id, event_id, template, test_mode, recipient, subject, body_text, body_html,
        created_at, status, error_summary, dedupe_key, next_attempt_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
    params = list(
      msg_id, cops_na_text(event_id), cops_na_text(template), as.integer(isTRUE(test_mode)),
      cops_na_text(recipient), cops_na_text(subject), cops_na_text(body_text),
      cops_na_text(body_html %||% NA_character_), now, status, cops_na_text(error_summary),
      cops_na_text(if (nzchar(dedupe_key)) dedupe_key else NULL), now))
  msg_id
}

cops_notify_outbox_pending <- function(limit = 50, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  rows <- DBI::dbGetQuery(con,
    "SELECT * FROM outbox WHERE status IN ('PENDING','RETRY') AND (attempt_count < ?)
       AND (next_attempt_at IS NULL OR next_attempt_at <= ?)
     ORDER BY created_at ASC LIMIT ?",
    params = list(COPS_NOTIFICATION_CFG$delivery$max_retries,
                  format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
                  max(as.integer(limit) * 4L, as.integer(limit))))
  if (nrow(rows) == 0) return(rows)
  retry_minutes <- as.numeric(unlist(COPS_NOTIFICATION_CFG$delivery$retry_minutes %||% c(5, 15, 30)))
  due <- vapply(seq_len(nrow(rows)), function(i) {
    if (identical(rows$status[i], "PENDING") || rows$attempt_count[i] <= 0) return(TRUE)
    attempted <- cops_notify_parse_time(rows$last_attempt_at[i])
    if (is.na(attempted)) return(TRUE)
    delay <- retry_minutes[pmin(rows$attempt_count[i], length(retry_minutes))]
    is.na(delay) || as.numeric(difftime(Sys.time(), attempted, units = "mins")) >= delay
  }, logical(1))
  head(rows[due, , drop = FALSE], as.integer(limit))
}

cops_notify_update_message <- function(msg_id, status, error = NULL, transport = NULL,
                                       transport_id = NULL, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  if (status %in% c("SENT")) {
    DBI::dbExecute(con,
      "UPDATE outbox SET status = ?, sent_at = ?, last_attempt_at = ?,
         attempt_count = attempt_count + 1, transport = ?, transport_id = ?,
         error_summary = ?, next_attempt_at = NULL
       WHERE message_id = ?",
      params = list(cops_na_text(status), now, now, cops_na_text(transport),
                    cops_na_text(transport_id), cops_na_text(error), cops_na_text(msg_id)))
  } else {
    current <- DBI::dbGetQuery(con,
      "SELECT attempt_count FROM outbox WHERE message_id = ?", params = list(msg_id))
    next_attempt <- if (nrow(current) == 0) 1L else as.integer(current$attempt_count[1]) + 1L
    retry_minutes <- as.numeric(unlist(COPS_NOTIFICATION_CFG$delivery$retry_minutes %||% c(5, 15, 30)))
    delay <- retry_minutes[pmin(max(1L, next_attempt), length(retry_minutes))]
    due <- if (identical(status, "RETRY") && is.finite(delay)) {
      format(Sys.time() + delay * 60, "%Y-%m-%dT%H:%M:%S%z")
    } else NA_character_
    DBI::dbExecute(con,
      "UPDATE outbox SET status = ?, last_attempt_at = ?, attempt_count = attempt_count + 1,
        error_summary = ?, transport = ?, transport_id = ?, next_attempt_at = ?
       WHERE message_id = ?",
      params = list(cops_na_text(status), now, cops_na_text(error), cops_na_text(transport),
                    cops_na_text(transport_id), cops_na_text(due), cops_na_text(msg_id)))
  }
}

cops_notify_record_attempt <- function(msg_id, status, error = NULL, transport = NULL,
                                       exit_code = NULL, response = NULL, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  attempt_id <- paste0("ATT", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
  DBI::dbExecute(con,
    "INSERT INTO delivery_attempts (attempt_id, message_id, attempted_at, status, error_summary, transport,
       exit_code, transport_response) VALUES (?,?,?,?,?,?,?,?)",
    params = list(
      attempt_id, cops_na_text(msg_id), format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
      cops_na_text(status), cops_na_text(error), cops_na_text(transport),
      if (is.null(exit_code)) NA_integer_ else as.integer(exit_code), cops_na_text(response)))
}

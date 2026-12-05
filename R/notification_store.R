# R/notification_store.R — persistent notification SQLite store
#
# Stores events, outbox, delivery attempts, suppression and report runs.
# Production and development databases are isolated by COPS_ENV.

COPS_NOTIFY_STATUS_ORDER <- c("PENDING", "RETRY", "SENDING",
                              "SENT", "FAILED", "SUPPRESSED")

cops_notification_db_dir <- function() {
  site <- if (exists("cops_site")) cops_site() else list()
  if (!is.null(site$lib_dir) && nzchar(as.character(site$lib_dir[1]))) as.character(site$lib_dir[1]) else "/var/lib/cops"
}

cops_notification_db_path <- function() {
  base <- cops_notification_db_dir()
  if (identical(Sys.getenv("COPS_ENV"), "development")) {
    file.path(base, "notifications-dev.sqlite")
  } else {
    file.path(base, "notifications.sqlite")
  }
}

cops_notify_db <- function(read_only = FALSE) {
  path <- cops_notification_db_path()
  if (!requireNamespace("RSQLite", quietly = TRUE)) {
    stop("RSQLite is required for the notification database")
  }
  if (isTRUE(read_only)) {
    if (!file.exists(path)) stop("Notification database has not been initialized")
    con <- DBI::dbConnect(RSQLite::SQLite(), path, flags = RSQLite::SQLITE_RO)
    DBI::dbExecute(con, "PRAGMA busy_timeout = 2000")
    return(con)
  }
  if (!dir.exists(dirname(path))) dir.create(dirname(path), recursive = TRUE, mode = "0700")
  # Multiple Shiny sessions and the background worker may read the same store.
  # WAL keeps readers from blocking the writer; busy_timeout converts brief
  # contention into a wait instead of dropping a rule evaluation.
  con <- cops_sqlite_open(path)
  if (Sys.info()["sysname"] == "Linux") {
    Sys.chmod(path, mode = "0600")
  }
  con
}

cops_notify_init_db <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  # Fast path: the newest migrated column marks a fully-initialized store.
  # Without it, every request re-ran ~80 CREATE/ALTER write attempts and
  # produced "database is locked" warnings under concurrent sessions.
  # Keep this sentinel pointing at the NEWEST migration column — a stale
  # sentinel silently skips all later migrations on existing databases.
  outbox_cols <- tryCatch(DBI::dbGetQuery(
    con, "PRAGMA table_info(outbox)")$name,
    error = function(e) character(0))
  if ("cc" %in% outbox_cols) return(invisible(con))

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
      next_attempt_at TEXT,
      claim_token TEXT,
      claim_expires_at REAL,
      cc            TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_outbox_status ON outbox(status)",
    "CREATE INDEX IF NOT EXISTS idx_outbox_event_id ON outbox(event_id)",
    "CREATE INDEX IF NOT EXISTS idx_outbox_created ON outbox(created_at)",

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
      condition_type   TEXT DEFAULT 'metric_threshold',
      service_name     TEXT,
      service_expected_state TEXT DEFAULT 'RUNNING',
      service_expectation TEXT DEFAULT 'selected_scope',
      recovery_duration INTEGER DEFAULT 0,
      notify_on_trigger INTEGER DEFAULT 1,
      notify_on_recovery INTEGER DEFAULT 1,
      notification_mode TEXT DEFAULT 'legacy_digest',
      aggregation_mode TEXT DEFAULT 'window',
      group_by         TEXT DEFAULT 'rule',
      missing_data_policy TEXT DEFAULT 'ignore',
      escalation_after_seconds INTEGER DEFAULT 0,
      escalation_recipient_group TEXT,
      schema_version   INTEGER DEFAULT 1,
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
      lifecycle_state TEXT DEFAULT 'NORMAL',
      pending_since  TEXT,
      recovering_since TEXT,
      last_notification_at TEXT,
      repeat_count   INTEGER DEFAULT 0,
      escalated_at   TEXT,
      suppressed_reason TEXT,
      missing_since  TEXT,
      last_observed_state TEXT,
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
      batch_id      TEXT,
      notify        INTEGER DEFAULT 1,
      notification_kind TEXT DEFAULT 'TRIGGER',
      recipient_group TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_rule_transitions_pending
       ON notification_rule_transitions(status, rule_id, observed_epoch)"
    ,
    "CREATE TABLE IF NOT EXISTS notification_incidents (
      incident_id    TEXT PRIMARY KEY,
      rule_id        TEXT NOT NULL,
      hostname       TEXT NOT NULL,
      condition_type TEXT NOT NULL,
      state          TEXT NOT NULL,
      opened_at      TEXT NOT NULL,
      last_seen      TEXT NOT NULL,
      resolved_at    TEXT,
      notification_count INTEGER DEFAULT 0,
      recovery_count INTEGER DEFAULT 0,
      escalation_count INTEGER DEFAULT 0,
      metadata       TEXT
    )",
    "CREATE INDEX IF NOT EXISTS idx_incidents_rule_state
       ON notification_incidents(rule_id, state, hostname)",
    "CREATE TABLE IF NOT EXISTS service_catalog (
      hostname       TEXT NOT NULL,
      service_name   TEXT NOT NULL,
      load_state     TEXT,
      active_state   TEXT,
      sub_state      TEXT,
      unit_file_state TEXT,
      result         TEXT,
      normalized_state TEXT,
      first_seen     TEXT NOT NULL,
      last_seen      TEXT NOT NULL,
      last_active    TEXT,
      currently_observed INTEGER DEFAULT 1,
      collection_status TEXT DEFAULT 'COLLECTED',
      PRIMARY KEY (hostname, service_name)
    )",
    "CREATE INDEX IF NOT EXISTS idx_service_catalog_service
       ON service_catalog(service_name, currently_observed, hostname)",
    "CREATE TABLE IF NOT EXISTS service_catalog_runs (
      source_identity TEXT PRIMARY KEY,
      discovered_at   TEXT NOT NULL,
      node_count      INTEGER DEFAULT 0,
      service_count   INTEGER DEFAULT 0,
      duration_seconds REAL DEFAULT 0
    )",
    "CREATE INDEX IF NOT EXISTS idx_service_catalog_runs_time
       ON service_catalog_runs(discovered_at)",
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
    "ALTER TABLE outbox ADD COLUMN claim_token TEXT",
    "ALTER TABLE outbox ADD COLUMN claim_expires_at REAL",
    "ALTER TABLE outbox ADD COLUMN cc TEXT",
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
    ,"ALTER TABLE notification_rules ADD COLUMN condition_type TEXT DEFAULT 'metric_threshold'"
    ,"ALTER TABLE notification_rules ADD COLUMN service_name TEXT"
    ,"ALTER TABLE notification_rules ADD COLUMN service_expected_state TEXT DEFAULT 'RUNNING'"
    ,"ALTER TABLE notification_rules ADD COLUMN service_expectation TEXT DEFAULT 'selected_scope'"
    ,"ALTER TABLE notification_rules ADD COLUMN recovery_duration INTEGER DEFAULT 0"
    ,"ALTER TABLE notification_rules ADD COLUMN notify_on_trigger INTEGER DEFAULT 1"
    ,"ALTER TABLE notification_rules ADD COLUMN notify_on_recovery INTEGER DEFAULT 1"
    ,"ALTER TABLE notification_rules ADD COLUMN notification_mode TEXT DEFAULT 'legacy_digest'"
    ,"ALTER TABLE notification_rules ADD COLUMN aggregation_mode TEXT DEFAULT 'window'"
    ,"ALTER TABLE notification_rules ADD COLUMN group_by TEXT DEFAULT 'rule'"
    ,"ALTER TABLE notification_rules ADD COLUMN missing_data_policy TEXT DEFAULT 'ignore'"
    ,"ALTER TABLE notification_rules ADD COLUMN escalation_after_seconds INTEGER DEFAULT 0"
    ,"ALTER TABLE notification_rules ADD COLUMN escalation_recipient_group TEXT"
    ,"ALTER TABLE notification_rules ADD COLUMN schema_version INTEGER DEFAULT 1"
    ,"ALTER TABLE notification_rule_state ADD COLUMN lifecycle_state TEXT DEFAULT 'NORMAL'"
    ,"ALTER TABLE notification_rule_state ADD COLUMN pending_since TEXT"
    ,"ALTER TABLE notification_rule_state ADD COLUMN recovering_since TEXT"
    ,"ALTER TABLE notification_rule_state ADD COLUMN last_notification_at TEXT"
    ,"ALTER TABLE notification_rule_state ADD COLUMN repeat_count INTEGER DEFAULT 0"
    ,"ALTER TABLE notification_rule_state ADD COLUMN escalated_at TEXT"
    ,"ALTER TABLE notification_rule_state ADD COLUMN suppressed_reason TEXT"
    ,"ALTER TABLE notification_rule_state ADD COLUMN missing_since TEXT"
    ,"ALTER TABLE notification_rule_state ADD COLUMN last_observed_state TEXT"
    ,"ALTER TABLE notification_rule_transitions ADD COLUMN notify INTEGER DEFAULT 1"
    ,"ALTER TABLE notification_rule_transitions ADD COLUMN notification_kind TEXT DEFAULT 'TRIGGER'"
    ,"ALTER TABLE notification_rule_transitions ADD COLUMN recipient_group TEXT"
    ,"ALTER TABLE suppression ADD COLUMN sent_count INTEGER DEFAULT 0"
    ,"ALTER TABLE suppression ADD COLUMN window_started TEXT"
  )
  for (sql in migrate) {
    tryCatch(DBI::dbExecute(con, sql), error = function(e) NULL)
  }
  # Some pre-incident rule databases used SQL NULL to mean "disabled" for
  # optional timing controls. Normalize those rows once so every runtime path
  # sees an explicit numeric policy value after migration.
  policy_defaults <- c(
    duration = 0L,
    cooldown_seconds = 0L,
    repeat_interval = 0L,
    batch_window_seconds = 300L,
    recovery_duration = 0L,
    escalation_after_seconds = 0L)
  for (column in names(policy_defaults)) {
    tryCatch(DBI::dbExecute(con, sprintf(
      "UPDATE notification_rules SET %s=%d WHERE %s IS NULL",
      column, policy_defaults[[column]], column)), error = function(e) NULL)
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

# Savepoints compose with snapshot/rule transactions and keep each standalone
# mutation atomic. Acquire the writer before reading dedupe/cap state so two
# producers cannot both make decisions from the same stale snapshot.
cops_notify_with_savepoint <- function(con, fn) {
  savepoint <- paste0("notify_", paste0(sample(c(letters, 0:9), 16, TRUE), collapse = ""))
  DBI::dbExecute(con, paste("SAVEPOINT", savepoint))
  released <- FALSE
  on.exit(if (!released) {
    try(DBI::dbExecute(con, paste("ROLLBACK TO SAVEPOINT", savepoint)), silent = TRUE)
    try(DBI::dbExecute(con, paste("RELEASE SAVEPOINT", savepoint)), silent = TRUE)
  }, add = TRUE)
  DBI::dbExecute(con, "UPDATE outbox SET status=status WHERE 0")
  value <- fn()
  DBI::dbExecute(con, paste("RELEASE SAVEPOINT", savepoint))
  released <- TRUE
  value
}

# cops_notify_timestamp() lives in R/notification_time.R (sourced alongside
# the rest of the notification stack) — UTC ISO "Z" form is canonical.

cops_notify_max_attempts <- function() {
  value <- suppressWarnings(as.integer(COPS_NOTIFICATION_CFG$delivery$max_retries)[1])
  if (length(value) != 1L || is.na(value) || value < 1L) 3L else value
}

cops_notify_retry_delay <- function(attempt) {
  delays <- suppressWarnings(as.numeric(unlist(COPS_NOTIFICATION_CFG$delivery$retry_minutes)))
  if (!length(delays) || any(!is.finite(delays)) || any(delays < 0)) delays <- c(5, 15, 30)
  delays[pmin(max(1L, as.integer(attempt)), length(delays))] * 60
}

cops_notify_store_event <- function(ev, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  cops_notify_with_savepoint(con, function() {
    now <- cops_notify_timestamp()
    existing <- if (nzchar(cops_or_dash(ev$event_id, ""))) {
      DBI::dbGetQuery(con, "SELECT * FROM events WHERE event_id = ?", params = list(ev$event_id))
    } else data.frame()
    if (nrow(existing) == 0L) existing <- DBI::dbGetQuery(con,
      "SELECT * FROM events WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')
       ORDER BY first_seen, event_id LIMIT 1", params = list(ev$fingerprint))

    if (nrow(existing)) {
      old <- as.list(existing[1, , drop = FALSE])
      recovery <- identical(ev$status, "RECOVERED")
      # A repeat recovery is idempotent; it must not reopen the incident.
      if (identical(old$status, "RECOVERED")) {
        ev$event_id <- old$event_id
        ev$updated <- TRUE
        return(ev)
      }
      ev$event_id <- old$event_id
      ev$first_seen <- old$first_seen
      ev$last_seen <- now
      ev$occurrence_count <- as.integer(old$occurrence_count) + if (recovery) 0L else 1L
      if (recovery) ev$resolved_at <- cops_or_dash(ev$resolved_at, now)
      DBI::dbExecute(con,
        "UPDATE events SET last_seen=?, current_value=?, occurrence_count=?, snapshot_timestamp=?,
          status=?, resolved_at=?, summary=?, details=?, severity=? WHERE event_id=?",
        params = list(now, cops_na_text(ev$current_value), ev$occurrence_count,
          cops_na_text(ev$snapshot_timestamp), if (recovery) "RECOVERED" else old$status,
          cops_na_text(if (recovery) ev$resolved_at else old$resolved_at),
          cops_na_text(if (recovery) old$summary else ev$summary),
          cops_na_text(if (recovery) old$details else ev$details),
          cops_na_text(if (recovery) old$severity else ev$severity), ev$event_id))
      ev$status <- if (recovery) "RECOVERED" else old$status
      # Severity escalation on an open incident must produce a fresh mail —
      # the dedupe path would otherwise record it silently.
      rank <- c(INFO = 1L, WARNING = 2L, HIGH = 3L, CRITICAL = 4L)
      new_rank <- suppressWarnings(rank[toupper(cops_or_dash(ev$severity, ""))][1])
      old_rank <- suppressWarnings(rank[toupper(cops_or_dash(old$severity, ""))][1])
      escalated <- !recovery && !is.na(new_rank) && !is.na(old_rank) && new_rank > old_rank
      if (escalated) {
        ev$escalated <- TRUE
        ev$previous_severity <- old$severity
        ev$updated <- FALSE
      } else {
        ev$updated <- !recovery
      }
      return(ev)
    }

    ev$event_id <- ev$event_id %||% paste0("EV", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
    ev$first_seen <- ev$first_seen %||% now
    ev$last_seen <- now
    ev$occurrence_count <- 1L
    ev$resolved_at <- if (identical(ev$status, "RECOVERED")) cops_or_dash(ev$resolved_at, now) else NA_character_
    metadata <- if (is.character(ev$metadata) && length(ev$metadata) == 1L) ev$metadata else
      as.character(jsonlite::toJSON(ev$metadata %||% list(), auto_unbox = TRUE))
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
        cops_na_text(ev$fingerprint), ev$occurrence_count, cops_na_text(ev$snapshot_timestamp),
        cops_na_text(metadata)))
    ev$updated <- FALSE
    ev
  })
}

cops_notify_resolve_event <- function(fingerprint, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- cops_notify_timestamp()
  DBI::dbExecute(con,
    "UPDATE events SET status = 'RECOVERED', resolved_at = ?
     WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now, fingerprint))
}

cops_notify_queue <- function(recipient, template, subject, body_text, body_html = NULL,
                             event_id = NULL, test_mode = FALSE,
                             dedupe_key = NULL, priority = FALSE, con = NULL,
                             cc = NULL) {
  # Validate before opening SQLite. Never convert malformed multi-address input
  # or control characters into a different recipient by sanitizing first.
  if (length(recipient) != 1L || is.na(recipient) ||
      grepl("[[:cntrl:]]", recipient) || !cops_email_valid(recipient)) {
    stop("Invalid notification recipient")
  }
  recipient <- trimws(recipient)
  cc <- unique(trimws(unlist(strsplit(as.character(unlist(cc, use.names = FALSE)),
                                      ",", fixed = TRUE))))
  cc <- cc[nzchar(cc) & tolower(cc) != tolower(recipient)]
  if (length(cc) && !all(vapply(cc, cops_email_valid, logical(1))))
    stop("Invalid notification cc recipient")
  cc_value <- if (length(cc)) paste(cc, collapse = ", ") else NA_character_
  is_test <- cops_notify_is_test(template, test_mode)
  if (is_test && !identical(tolower(recipient), tolower(cops_notify_test_recipient()))) {
    stop("Test notifications may only be sent to ", cops_notify_test_recipient())
  }
  if (length(template) != 1L || is.na(template) || !nzchar(template)) stop("Notification template is required")
  subject <- cops_escape_subject(cops_or_dash(subject, ""))
  dedupe_key <- cops_or_dash(dedupe_key, "")

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  # Savepoint-atomic and dedupe-guarded — a retry while a heavy writer
  # holds the DB re-runs the same guarded insert safely.
  cops_db_lock_tolerant(function() cops_notify_with_savepoint(con, function() {
    if (nzchar(dedupe_key)) {
      existing <- DBI::dbGetQuery(con,
        "SELECT message_id FROM outbox WHERE dedupe_key = ? LIMIT 1", params = list(dedupe_key))
      if (nrow(existing)) return(existing$message_id[1])
    }
    msg_id <- paste0("MSG", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
    now <- cops_notify_timestamp()
    status <- "PENDING"
    error_summary <- NA_character_
    if (!is_test) {
      max_hour <- suppressWarnings(as.integer(COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour)[1])
      max_pending <- suppressWarnings(as.integer(COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient)[1])
      # Both caps are per (recipient, template): a flood in one feed (e.g.
      # audit spam) must not starve maintenance/security/power notifications
      # of their delivery budget.
      same_lane <- DBI::dbGetQuery(con,
        "SELECT status, created_at, sent_at FROM outbox WHERE recipient = ? COLLATE NOCASE
         AND template = ? AND test_mode = 0 AND status IN ('PENDING','RETRY','SENDING','SENT')",
        params = list(recipient, template))
      pending <- sum(same_lane$status %in% c("PENDING", "RETRY", "SENDING"))
      recent_count <- if (nrow(same_lane)) sum(vapply(seq_len(nrow(same_lane)), function(i) {
        at <- cops_notify_parse_time(if (same_lane$status[i] == "SENT") same_lane$sent_at[i] else same_lane$created_at[i])
        !is.na(at) && as.numeric(difftime(Sys.time(), at, units = "secs")) <= 3600
      }, logical(1))) else 0L
      # Priority messages (CRITICAL/recovery) bypass the hourly cap; the
      # pending cap still applies but at twice the normal allowance.
      pending_limit <- if (isTRUE(priority) && length(max_pending) == 1L &&
        !is.na(max_pending)) 2 * max_pending else max_pending
      pending_cap <- length(pending_limit) == 1L && !is.na(pending_limit) &&
        pending_limit > 0 && pending >= pending_limit
      hour_cap <- !isTRUE(priority) && length(max_hour) == 1L &&
        !is.na(max_hour) && max_hour > 0 && recent_count >= max_hour
      if (pending_cap || hour_cap) {
        status <- "SUPPRESSED"
        error_summary <- if (pending_cap && isTRUE(priority)) {
          "recipient hourly safety cap (priority bypass unavailable)"
        } else if (pending_cap) {
          "recipient pending-message safety cap"
        } else "recipient hourly safety cap"
      }
    }
    DBI::dbExecute(con,
      "INSERT INTO outbox (message_id, event_id, template, test_mode, recipient, subject, body_text, body_html,
          created_at, status, error_summary, dedupe_key, next_attempt_at, cc) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
      params = list(msg_id, cops_na_text(event_id), template, as.integer(is_test), recipient, subject,
        cops_na_text(body_text), cops_na_text(body_html), now, status, cops_sanitize_error(error_summary),
        cops_na_text(if (nzchar(dedupe_key)) dedupe_key else NULL), if (status == "PENDING") now else NA_character_,
        cops_na_text(cc_value)))
    msg_id
  }), timeout_ms = 90000L)
}

cops_notify_outbox_pending <- function(limit = 50, con = NULL, message_ids = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  limit <- suppressWarnings(as.integer(limit)[1])
  if (is.na(limit) || limit < 0L) stop("Outbox limit must be a nonnegative integer")
  # Apply due-time filtering before the limit. Limiting candidates first can
  # starve a new message behind retries whose backoff has not elapsed.
  rows <- DBI::dbGetQuery(con,
    "SELECT * FROM outbox WHERE status IN ('PENDING','RETRY') AND attempt_count < ?
     ORDER BY created_at, message_id", params = list(cops_notify_max_attempts()))
  if (!is.null(message_ids)) rows <- rows[rows$message_id %in% message_ids, , drop = FALSE]
  if (!nrow(rows) || limit == 0L) return(head(rows, 0L))
  now <- as.numeric(Sys.time())
  due <- vapply(seq_len(nrow(rows)), function(i) {
    next_at <- cops_notify_parse_time(rows$next_attempt_at[i])
    if (!is.na(next_at)) return(as.numeric(next_at) <= now)
    if (identical(rows$status[i], "PENDING") || rows$attempt_count[i] <= 0) return(TRUE)
    attempted <- cops_notify_parse_time(rows$last_attempt_at[i])
    is.na(attempted) || as.numeric(attempted) + cops_notify_retry_delay(rows$attempt_count[i]) <= now
  }, logical(1))
  head(rows[due, , drop = FALSE], limit)
}

#' Paginated, filtered outbox audit read for the Deliveries panel.
#' Exactly one COUNT query + one bounded page query.
#' filters: list(status, template, search, range) — range is "24h"/"7d"/"30d"/"all".
cops_notify_outbox_page <- function(filters = list(), limit = 25L, offset = 0L, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db(read_only = TRUE) else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  limit <- suppressWarnings(as.integer(limit)[1])
  offset <- suppressWarnings(as.integer(offset)[1])
  if (is.na(limit) || limit < 1L || is.na(offset) || offset < 0L) {
    stop("Outbox paging requires positive limit and nonnegative offset")
  }

  where <- character(0)
  params <- list()
  status <- cops_or_dash(filters$status, "ALL")
  if (nzchar(status) && status != "ALL") {
    if (!status %in% COPS_NOTIFY_STATUS_ORDER) stop("Unsupported delivery status")
    where <- c(where, "status = ?")
    params <- c(params, list(status))
  }
  template <- cops_or_dash(filters$template, "ALL")
  if (nzchar(template) && template != "ALL") {
    where <- c(where, "template = ?")
    params <- c(params, list(template))
  }
  search <- cops_or_dash(filters$search, "")
  if (nzchar(search)) {
    esc <- gsub("([%_\\\\])", "\\\\\\1", search)
    where <- c(where,
      "(recipient LIKE ? ESCAPE '\\' OR subject LIKE ? ESCAPE '\\')")
    params <- c(params, list(paste0("%", esc, "%"), paste0("%", esc, "%")))
  }
  range_seconds <- switch(cops_or_dash(filters$range, "all"),
    `24h` = 86400, `7d` = 604800, `30d` = 2592000, all = NA_real_,
    stop("Unsupported date range preset"))
  if (!is.na(range_seconds)) {
    where <- c(where, "created_at >= ?")
    params <- c(params, list(cops_notify_timestamp(Sys.time() - range_seconds)))
  }
  where_sql <- if (length(where)) paste0(" WHERE ", paste(where, collapse = " AND ")) else ""

  total <- as.integer((if (length(params))
    DBI::dbGetQuery(con, paste0("SELECT COUNT(*) AS n FROM outbox", where_sql),
                    params = unname(params))
    else DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM outbox"))$n)
  page <- DBI::dbGetQuery(con,
    paste0("SELECT message_id, created_at, recipient, subject, template, status,
      attempt_count, last_attempt_at, sent_at, error_summary, transport,
      transport_id, dedupe_key, next_attempt_at, event_id
      FROM outbox", where_sql,
      " ORDER BY created_at DESC, message_id LIMIT ? OFFSET ?"),
    params = c(unname(params), limit, offset))
  list(rows = page, total = total)
}

#' Rows of one outbox message + its delivery attempts for the detail modal.
cops_notify_outbox_message <- function(message_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db(read_only = TRUE) else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  row <- DBI::dbGetQuery(con, "SELECT * FROM outbox WHERE message_id = ?",
    params = list(message_id))
  attempts <- DBI::dbGetQuery(con,
    "SELECT attempted_at, status, error_summary, transport, exit_code
     FROM delivery_attempts WHERE message_id = ? ORDER BY attempted_at",
    params = list(message_id))
  event <- NULL
  if (nrow(row) > 0 && nzchar(cops_or_dash(row$event_id[1], ""))) {
    event <- cops_notify_event_lookup(row$event_id[1], con)
  }
  list(row = if (nrow(row)) row else NULL, attempts = attempts, event = event)
}

#' Incident summary for an event id — events first, then rule events.
cops_notify_event_lookup <- function(event_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db(read_only = TRUE) else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  ev <- DBI::dbGetQuery(con,
    "SELECT event_id, event_type, severity, status, hostname, summary,
       first_seen, last_seen, resolved_at, occurrence_count
     FROM events WHERE event_id = ?", params = list(event_id))
  source <- "events"
  if (nrow(ev) == 0) {
    ev <- DBI::dbGetQuery(con,
      "SELECT event_id, event_type, severity, status, hostname, summary,
         triggered_at AS first_seen, last_seen, resolved_at, occurrence_count
       FROM notification_rule_events WHERE event_id = ?", params = list(event_id))
    source <- "notification_rule_events"
  }
  if (nrow(ev) == 0) return(NULL)
  out <- as.list(ev[1, , drop = FALSE])
  out$source <- source
  out
}

#' Retry one FAILED outbox message (same semantics as `bin/cops-notify retry`).
cops_notify_outbox_retry <- function(message_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  DBI::dbExecute(con,
    "UPDATE outbox SET status = 'RETRY', attempt_count = 0, next_attempt_at = ?,
      last_attempt_at = NULL, error_summary = NULL
      WHERE message_id = ? AND status = 'FAILED'",
    params = list(cops_notify_timestamp(Sys.time()), message_id)) == 1L
}

#' Distinct template values seen in the outbox (filter select).
cops_notify_outbox_templates <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db(read_only = TRUE) else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  DBI::dbGetQuery(con,
    "SELECT DISTINCT template FROM outbox WHERE template IS NOT NULL
       AND template != '' ORDER BY template")$template
}

cops_notify_claim_message <- function(row, con) {
  timeout <- suppressWarnings(as.numeric(COPS_NOTIFICATION_CFG$delivery$timeout_s)[1])
  if (length(timeout) != 1L || !is.finite(timeout) || timeout <= 0) timeout <- 30
  token <- paste0(sample(c(letters, 0:9), 32, TRUE), collapse = "")
  # The claim is a guarded idempotent UPDATE — retrying while a heavy
  # writer holds the DB only re-asks the same question.
  claimed <- cops_db_lock_tolerant(function() DBI::dbExecute(con,
    "UPDATE outbox SET status='SENDING', last_attempt_at=?, attempt_count=attempt_count+1,
      claim_token=?, claim_expires_at=?
     WHERE message_id=? AND status=? AND attempt_count=? AND next_attempt_at IS ?
       AND last_attempt_at IS ?",
    params = list(cops_notify_timestamp(), token, as.numeric(Sys.time()) + max(600, timeout + 60),
      row$message_id, row$status, as.integer(row$attempt_count),
      cops_na_text(row$next_attempt_at), cops_na_text(row$last_attempt_at))),
    timeout_ms = 90000L)
  if (claimed == 1L) token else NULL
}

#' Strip credential-shaped material from strings persisted to outbox /
#' delivery_attempts.  Sendmail stderr and transport exceptions are operator
#' diagnostics — never a place for SMTP, BMC, or enrollment secrets.  Applied
#' at every point an error_summary / transport_response value is written, so
#' audit surfaces (Deliveries panel, CLI status, report exports) can render
#' the stored text verbatim.
cops_sanitize_error <- function(x, max_len = 2000L) {
  if (is.null(x) || length(x) == 0L) return(NA_character_)
  v <- as.character(x)[1L]
  if (is.na(v)) return(NA_character_)
  v <- gsub("[[:cntrl:]]+", " ", v)
  # Bearer credentials and raw JWTs first — the key=value rule below would
  # otherwise consume the word "Bearer" and leave the credential behind.
  v <- gsub("(?i)bearer[ \t]+[^ \t,;\"']+", "Bearer [REDACTED]", v, perl = TRUE)
  v <- gsub("(?i)basic[ \t]+[^ \t,;\"']+", "Basic [REDACTED]", v, perl = TRUE)
  v <- gsub("\\beyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\b",
            "[REDACTED-JWT]", v, perl = TRUE)
  # ipmitool-style `-P <password>` command-line flags (historical records).
  v <- gsub("(^| )-P[ \t]+[^ \t]+", "\\1-P [REDACTED]", v, perl = TRUE)
  # key=value / key: value secret shapes (passwords, tokens, communities,
  # private keys, BMC and enrollment material).  Case-insensitive; the key
  # tolerates prefixes like smtp_/mail_/bmc_ (word chars bind them together).
  v <- gsub("(?i)\\b[A-Za-z0-9_]*(pass(word|wd)?|pwd|secret|token|api[-_ ]?key|apikey|authorization|credential|community|private[-_ ]?key|access[-_ ]?key|enroll(ment)?[-_ ]?key)[A-Za-z0-9_]*[ \t]*[:=][ \t]*[^ \t,;\"']+",
            "[REDACTED]", v, perl = TRUE)
  # Enrollment/repo token shapes.
  v <- gsub("\\b(enr|repo)-[0-9A-Za-z]{16,}\\b", "\\1-[REDACTED]", v, perl = TRUE)
  # user:password@ inside URLs, and the same userinfo:secret@ shape bare.
  v <- gsub("://[^/ \t:@]+:[^/ \t@]+@", "://[REDACTED]@", v, perl = TRUE)
  v <- gsub("\\b[^/ \t:@]+:[^/ \t@]+@", "[REDACTED]@", v, perl = TRUE)
  if (nchar(v) > max_len) v <- paste0(substr(v, 1L, max_len - 1L), "…")
  trimws(v)
}

cops_notify_update_message <- function(msg_id, status, error = NULL, transport = NULL,
                                       transport_id = NULL, con = NULL,
                                       increment_attempt = TRUE, claim_token = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  current <- DBI::dbGetQuery(con, "SELECT attempt_count FROM outbox WHERE message_id=?", params = list(msg_id))
  if (!nrow(current)) return(0L)
  count <- as.integer(current$attempt_count[1]) + as.integer(isTRUE(increment_attempt))
  if (identical(status, "RETRY") && count >= cops_notify_max_attempts()) status <- "FAILED"
  now <- cops_notify_timestamp()
  due <- if (identical(status, "RETRY")) cops_notify_timestamp(Sys.time() + cops_notify_retry_delay(count)) else NA_character_
  sql <- "UPDATE outbox SET status=?, sent_at=?, attempt_count=?, error_summary=?, transport=?,
    transport_id=?, next_attempt_at=?, claim_token=NULL, claim_expires_at=NULL WHERE message_id=?"
  params <- list(status, if (status == "SENT") now else NA_character_, count,
    cops_sanitize_error(error),
    cops_na_text(transport), cops_na_text(transport_id), due, msg_id)
  if (!is.null(claim_token)) {
    sql <- paste0(sql, " AND status='SENDING' AND claim_token=?")
    params <- c(params, list(claim_token))
  }
  DBI::dbExecute(con, sql, params = params)
}

cops_notify_record_attempt <- function(msg_id, status, error = NULL, transport = NULL,
                                       exit_code = NULL, response = NULL, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  attempt_id <- paste0("ATT", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-", paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
  DBI::dbExecute(con,
    "INSERT INTO delivery_attempts (attempt_id, message_id, attempted_at, status, error_summary, transport,
       exit_code, transport_response) VALUES (?,?,?,?,?,?,?,?)",
    params = list(attempt_id, cops_na_text(msg_id), cops_notify_timestamp(), status,
      cops_sanitize_error(error), cops_na_text(transport),
      if (is.null(exit_code)) NA_integer_ else as.integer(exit_code),
      cops_sanitize_error(response)))
}

# Persist acceptance/failure together with its audit record, only for the
# worker that still owns the claim. No database transaction spans sendmail.
# The send already happened when this runs — a brief foreign writer must
# not strand the outcome (the claim would expire and tombstone a delivered
# mail as FAILED).  The savepoint makes both writes atomic and the claim
# token keeps the retry idempotent.
cops_notify_finish_attempt <- function(msg_id, token, status, error = NULL, transport = NULL,
                                        transport_id = NULL, exit_code = NULL, response = NULL, con) {
  cops_db_lock_tolerant(function()
    cops_notify_with_savepoint(con, function() {
      changed <- cops_notify_update_message(msg_id, status, error, transport, transport_id, con,
        increment_attempt = FALSE, claim_token = token)
      if (changed == 1L) cops_notify_record_attempt(msg_id,
        if (status == "SENT") "ACCEPTED" else if (status == "SUPPRESSED") "SUPPRESSED" else "FAILED",
        error, transport, exit_code, response, con)
      changed == 1L
    }), timeout_ms = 90000L)
}

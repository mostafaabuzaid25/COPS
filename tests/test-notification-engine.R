# End-to-end notification regressions using isolated state and a fake transport.
suppressPackageStartupMessages({
  source("R/utils.R")
  source("R/profile_registry.R")
  source("R/site.R")
  source("R/notification_config.R")
  source("R/notification_time.R")
  source("R/notification_store.R")
  source("R/notification_events.R")
  source("R/notification_rules.R")
  source("R/notification_slurm.R")
  source("R/notification_templates.R")
  source("R/zzz_brand_email.R")
source("R/notification_email.R")
  source("R/auth_email.R")
  source("R/notification_delivery.R")
  # Agent-registry liveness helpers — the heartbeat pass reuses the shared
  # status-label/threshold contract instead of re-implementing timeout math.
  source("R/identity/identity_registry.R")
  source("R/agent_store.R")
  source("R/notification_engine.R")
  source("R/notification_digest.R")
  source("R/metric_registry.R")
  source("R/rule_engine.R")
  source("R/incident_engine.R")
})
main <- function() {
  root <- tempfile("cops-engine-")
  dir.create(root)
  on.exit(unlink(root, recursive = TRUE), add = TRUE)
  Sys.setenv(COPS_ENV = "development", COPS_NOTIFY_TEST_RECIPIENT = "mxa1026@case.edu",
    COPS_NOTIFICATIONS_CONFIG = file.path(root, "routing.yml"))
  COPS_SITE$notify_snapshot <<- file.path(root, "previous.rds")
  COPS_SITE$lib_dir <<- root
  COPS_NOTIFICATION_CFG <<- COPS_NOTIFICATION_DEFAULTS
  COPS_NOTIFICATION_CFG$groups$hardware <<- list(enabled = TRUE, recipients = list("hardware@example.edu"))
  COPS_NOTIFICATION_CFG$groups$operators <<- list(enabled = TRUE, recipients = list("ops@example.edu"))
  COPS_NOTIFICATION_CFG$groups$weekly_reports <<- list(enabled = TRUE, recipients = list("reports@example.edu"))
  COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = TRUE)
  cfg <- COPS_NOTIFICATION_CFG
  fails <- function(expr) inherits(tryCatch(force(expr), error = identity), "error")
  cops_notify_audit_log <<- function(...) invisible(NULL)
  cops_auth_audit_log <<- function(...) invisible(NULL)
  cops_notify_from <<- function() "COPS <cops@example.edu>"
  cops_discover_mail <<- function() list(ready = TRUE, send_capable = TRUE,
    sendmail_path = "/mock/sendmail", reason = "test transport")
  mails <- character()
  cops_safe_process_run <<- function(command, args, stdin, ...) {
    stopifnot(command == "/mock/sendmail", grepl("To: mxa1026@case.edu\r\n", stdin, fixed = TRUE))
    mails <<- c(mails, stdin)
    list(status = 0L, stdout = "accepted by fixture", stderr = "")
  }
  cat("configuration validation, empty routing, and atomic saves: ")
  # No rules exist yet; saves must not open a real database through validation.
  saved_rules <- cops_rules_list
  cops_rules_list <<- function(...) data.frame(enabled = integer())
  stopifnot(cops_save_notification_config(cfg))
  original <- readLines(Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))
  bad <- cfg; bad$delivery$max_retries <- NA_real_
  stopifnot(!suppressWarnings(cops_save_notification_config(bad)),
    identical(original, readLines(Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))))
  bad <- cfg; bad$groups$hardware$recipients <- list("invalid")
  stopifnot(!suppressWarnings(cops_save_notification_config(bad)))
  empty <- cfg; empty$groups$operators$recipients <- list()
  stopifnot(cops_save_notification_config(empty))
  invisible(cops_load_notification_config())
  stopifnot(length(COPS_NOTIFICATION_CFG$groups$operators$recipients) == 0L)
  writeLines("enabled: [broken", Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))
  invisible(suppressMessages(cops_load_notification_config()))
  stopifnot(!cops_notify_enabled(), !COPS_NOTIFICATION_CONFIG_STATUS$ok)
  unlink(Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))
  invisible(suppressMessages(cops_load_notification_config()))
  stopifnot(!cops_notify_enabled(), !COPS_NOTIFICATION_CONFIG_STATUS$ok)
  stopifnot(cops_save_notification_config(cfg))

  cat("OK\nlegacy SEL policy migration on load and save: ")
  stopifnot(!"sel_alerts" %in% names(COPS_NOTIFICATION_DEFAULTS$rules))
  legacy_policy <- list(enabled = FALSE, immediate = FALSE,
    repeat_days = 1L, repeat_hours = 2L, repeat_minutes = 3L)
  migration_cases <- list(
    list(legacy = legacy_policy, hardware = NULL),
    list(legacy = legacy_policy,
      hardware = list(enabled = TRUE, immediate = TRUE, repeat_minutes = 5L)),
    list(legacy = list(enabled = TRUE, immediate = TRUE, repeat_minutes = 10L),
      hardware = list(enabled = FALSE, immediate = FALSE, repeat_minutes = 0L)))
  for (case in migration_cases) {
    legacy_cfg <- cfg
    legacy_cfg$rules$hardware_alerts <- case$hardware
    legacy_cfg$rules$sel_alerts <- case$legacy
    expected <- case$hardware %||% case$legacy
    # Read an old file directly: defaults must not mask a SEL-only override.
    yaml::write_yaml(legacy_cfg, Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))
    invisible(cops_load_notification_config())
    stopifnot(COPS_NOTIFICATION_CONFIG_STATUS$ok,
      !"sel_alerts" %in% names(COPS_NOTIFICATION_CFG$rules),
      identical(COPS_NOTIFICATION_CFG$rules$hardware_alerts, expected),
      !cops_notify_rule("sel_alerts")$enabled)
    # Saving legacy input also persists only the canonical hardware policy.
    stopifnot(cops_save_notification_config(legacy_cfg))
    saved <- yaml::read_yaml(Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))
    stopifnot(!"sel_alerts" %in% names(saved$rules),
      identical(saved$rules$hardware_alerts, expected),
      identical(COPS_NOTIFICATION_CFG$rules$hardware_alerts, expected))
    invisible(cops_load_notification_config())
    stopifnot(identical(COPS_NOTIFICATION_CFG$rules$hardware_alerts, expected))
  }
  # A migrated policy still receives interval validation, without replacing
  # the last good configuration when the legacy value is invalid.
  original <- readLines(Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))
  invalid_legacy <- cfg
  invalid_legacy$rules$hardware_alerts <- NULL
  invalid_legacy$rules$sel_alerts <- list(enabled = TRUE, immediate = TRUE, repeat_hours = 24L)
  stopifnot(!suppressWarnings(cops_save_notification_config(invalid_legacy)),
    identical(original, readLines(Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))))
  stopifnot(cops_save_notification_config(cfg))
  cops_rules_list <<- saved_rules
  cat("OK\n")

  cops_notify_init_db()
  con <- cops_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  current_time <- function() format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  node <- function(ssh = "reachable", bmc = "ok") list(node = "node01", hostname = "node01",
    ssh = list(status = ssh), bmc = list(status = bmc), slurm = list(state = "idle"))
  snap <- function(n) list(generated_at = current_time(), nodes = list(node01 = n))
  cat("snapshot alert, dedupe, recovery, and transaction rollback: ")
  good <- snap(node()); down <- snap(node("unreachable", "timeout"))
  # One transient bad sample is not an incident — the reachability gate
  # requires reachability_min_samples consecutive observed-bad sweeps.
  evs <- cops_notify_process_snapshot(down, good, con, dispatch = FALSE)
  stopifnot(length(evs) == 0L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE status='OPEN'")$n == 0L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 0L)
  # Subsequent calls use the persisted checkpoint (NULL) — that is where
  # the consecutive-bad streaks live.
  evs <- cops_notify_process_snapshot(down, NULL, con, dispatch = FALSE)
  stopifnot(length(evs) == 2L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE status='OPEN'")$n == 2L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 4L)
  cops_notify_process_snapshot(down, NULL, con, dispatch = FALSE)
  stopifnot(DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 4L)
  cops_notify_process_snapshot(good, NULL, con, dispatch = FALSE)
  recovered <- DBI::dbGetQuery(con, "SELECT status, severity FROM events")
  stopifnot(all(recovered$status == "RECOVERED"), all(recovered$severity == "HIGH"),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox WHERE template='recovery'")$n == 4L)
  # Prime the streak to one bad sample so the rollback path below still
  # generates events for the failing queue insert to abort.
  cops_notify_process_snapshot(down, good, con, dispatch = FALSE)
  before <- DBI::dbGetQuery(con, "SELECT count(*) n FROM events")$n
  checkpoint <- readRDS(COPS_SITE$notify_snapshot)
  # The anti-flood throttle would legitimately suppress this flap; expire the
  # windows so the fixture exercises the transactional rollback path instead.
  DBI::dbExecute(con, "DELETE FROM suppression")
  DBI::dbExecute(con, "CREATE TEMP TRIGGER fail_queue BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT,'fixture failure'); END")
  stopifnot(fails(cops_notify_process_snapshot(down, NULL, con, dispatch = FALSE)),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events")$n == before,
    identical(checkpoint, readRDS(COPS_SITE$notify_snapshot)))
  DBI::dbExecute(con, "DROP TRIGGER fail_queue")
  stopifnot(DBI::dbIsValid(con), length(mails) == 0L)
  unknown <- cops_notify_diff_nodes(list(node(NA_character_, NA_character_)), good$nodes, con)
  stopifnot(length(unknown) == 0L)
  cat("OK\n")

  cat("routing controls, suppressed recipients, and repeated action identities: ")
  ev <- cops_notify_event("CPU_HIGH", "CPU", "HIGH", "OPEN", "CPU high", hostname = "node02")
  sel <- cops_notify_event("SEL_HIGH", "SEL", "HIGH", "LOGGED", "SEL fault", hostname = "node03")
  COPS_NOTIFICATION_CFG$groups$administrators <<- list(enabled = TRUE, recipients = list("admin@example.edu"))
  hardware_recipients <- c("admin@example.edu", "hardware@example.edu")
  for (event in list(ev, sel)) {
    matched <- cops_notify_rule_match(event, con)
    stopifnot(identical(cops_notify_feed_for_event(event), "hardware_alerts"),
      identical(matched$rule, "hardware_alerts"), isTRUE(matched$immediate),
      identical(sort(matched$groups), hardware_recipients))
  }
  COPS_NOTIFICATION_CFG$rules$high_alerts$enabled <<- FALSE
  stopifnot(is.null(cops_notify_rule_match(ev, con)),
    is.null(cops_notify_rule_match(sel, con)))
  COPS_NOTIFICATION_CFG$rules$high_alerts$enabled <<- TRUE
  sel_critical <- sel; sel_critical$severity <- "CRITICAL"
  COPS_NOTIFICATION_CFG$rules$critical_alerts$enabled <<- FALSE
  stopifnot(is.null(cops_notify_rule_match(sel_critical, con)),
    !is.null(cops_notify_rule_match(sel, con)))
  COPS_NOTIFICATION_CFG$rules$critical_alerts$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$enabled <<- FALSE
  stopifnot(is.null(cops_notify_rule_match(ev, con)),
    is.null(cops_notify_rule_match(sel, con)))
  # Recovery remains independently controlled even with hardware and the
  # original alert's severity disabled, and uses the recovery recipients.
  recovered_sel <- sel; recovered_sel$status <- "RECOVERED"; recovered_sel$event_type <- "RECOVERY"
  COPS_NOTIFICATION_CFG$rules$high_alerts$enabled <<- FALSE
  recovered_match <- cops_notify_rule_match(recovered_sel, con)
  stopifnot(identical(cops_notify_feed_for_event(recovered_sel), "recovery_alerts"),
    identical(recovered_match$rule, "recovery_alerts"), isTRUE(recovered_match$immediate),
    identical(sort(recovered_match$groups), c("admin@example.edu", "ops@example.edu")))
  COPS_NOTIFICATION_CFG$rules$recovery_alerts$enabled <<- FALSE
  stopifnot(is.null(cops_notify_rule_match(recovered_sel, con)))
  COPS_NOTIFICATION_CFG$rules$recovery_alerts$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$rules$high_alerts$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$immediate <<- FALSE
  stopifnot(is.null(cops_notify_queue_event(ev, con)),
    is.null(cops_notify_queue_event(sel, con)))
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$immediate <<- TRUE
  for (name in names(COPS_NOTIFICATION_CFG$groups)) COPS_NOTIFICATION_CFG$groups[[name]]$enabled <<- FALSE
  stopifnot(length(cops_notify_recipient_groups(ev, "hardware_alerts")) == 0L,
    length(cops_notify_rule_match(sel, con)$groups) == 0L)
  COPS_NOTIFICATION_CFG <<- cfg
  action <- cops_notify_event("POWER_ON", "POWER", "INFO", "OPEN", "power on", hostname = "node01")
  first <- cops_notify_queue_event(action, con); second <- cops_notify_queue_event(action, con)
  stopifnot(length(first) > 0L, length(second) > 0L, length(intersect(first, second)) == 0L)
  cat("OK\n")

  cat("isolated transport test and optional audit failure: ")
  prior <- DBI::dbGetQuery(con, "SELECT message_id, status FROM outbox")
  COPS_NOTIFICATION_CFG$enabled <<- FALSE
  # Acceptance must survive failure of the optional authentication audit DB.
  cops_auth_audit_log <<- function(...) stop("audit database unavailable")
  result <- cops_notify_send_test(con = con)
  stopifnot(result$status == "SENT", result$recipient == "mxa1026@case.edu", length(mails) == 1L,
    all(DBI::dbGetQuery(con, "SELECT status FROM outbox WHERE message_id != ?", params = list(result$message_id))$status == prior$status),
    fails(cops_notify_send_test("other@example.edu", con)),
    fails(cops_email_mime_message("a@example.edu\r\nBcc: b@example.edu", "COPS", "test", "body")),
    fails(cops_email_mime_message("mxa1026@case.edu", "COPS", "test", "body", message_id = "<id@host>\r\nBcc: other@example.edu")))
  COPS_NOTIFICATION_CFG$enabled <<- TRUE
  cat("OK\n")

  cat("digest incident counts and once-per-period queue-only scheduling: ")
  DBI::dbExecute(con, "DELETE FROM events")
  # Report due checks follow the configured display zone; pin it to UTC so
  # the fixture's 09:00 tick is unambiguous.
  COPS_NOTIFICATION_CFG$display_timezone <<- "UTC"
  now <- as.POSIXct("2026-09-07 09:00:00", tz = "UTC")
  critical <- cops_notify_event("OLD_CRITICAL", "CPU", "CRITICAL", "OPEN", "old critical", hostname = "old")
  critical$first_seen <- format(now - 30 * 86400, "%Y-%m-%dT%H:%M:%S%z")
  cops_notify_store_event(critical, con)
  high <- cops_notify_event("NEW_HIGH", "CPU", "HIGH", "OPEN", "new high", hostname = "new")
  high$first_seen <- format(now - 20 * 3600, "%Y-%m-%dT%H:%M:%S%z")
  cops_notify_store_event(high, con)
  daily <- cops_notify_daily_digest(FALSE, con, now)
  weekly <- cops_notify_weekly_report(FALSE, con, now)
  stopifnot(daily$open_critical == 1L, daily$new_critical == 0L, daily$new_high == 1L,
    weekly$critical == 1L, weekly$high == 1L)
  COPS_NOTIFICATION_CFG$rules$daily_digest$enabled <<- TRUE
  reports <- cops_notify_schedule_reports(con, now)
  stopifnot(length(reports) == 2L, length(mails) == 1L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM report_runs")$n == 2L,
    length(cops_notify_schedule_reports(con, now)) == 0L)
  report_rows <- DBI::dbGetQuery(con, "SELECT body_html FROM outbox WHERE template IN ('daily_digest','weekly_report')")
  stopifnot(nrow(report_rows) == 2L, all(nzchar(report_rows$body_html)))
  cat("OK\n")

  cat("one hardware repetition digest for SEL and hardware events: ")
  stopifnot(cops_notify_rule_interval_s(list()) == 0,
    cops_notify_rule_interval_s(list(repeat_days = 1L, repeat_hours = 2L, repeat_minutes = 30L)) == 95400,
    cops_notify_rule_interval_s(list(repeat_minutes = "5")) == 300)
  bad <- cfg; bad$rules$hardware_alerts$repeat_hours <- 24
  stopifnot(!suppressWarnings(cops_save_notification_config(bad)))
  DBI::dbExecute(con, "DELETE FROM events")
  DBI::dbExecute(con, "DELETE FROM outbox")
  DBI::dbExecute(con, "DELETE FROM report_runs")
  now2 <- as.POSIXct("2026-09-07 12:00:00", tz = "UTC")
  COPS_NOTIFICATION_CFG$rules$daily_digest$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$rules$weekly_report$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$groups$administrators <<- list(enabled = TRUE, recipients = list("admin@example.edu"))
  # An existing SEL row keeps its category and identity after the feed merge.
  legacy_sel <- cops_notify_event("SEL_LEGACY", "SEL", "HIGH", "LOGGED",
    "Existing SEL memory fault", hostname = "legacy-node")
  legacy_sel$first_seen <- format(now2 - 180, "%Y-%m-%dT%H:%M:%S%z")
  cops_notify_store_event(legacy_sel, con)
  legacy_row <- DBI::dbGetQuery(con, "SELECT * FROM events WHERE fingerprint=?",
    params = list(legacy_sel$fingerprint))
  # Interval mode demotes an immediate feed to digest — live dispatch path
  # stores both categories without sending a separate SEL notification.
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$repeat_minutes <<- 5L
  ev2 <- cops_notify_event("SEL_CRIT2", "SEL", "CRITICAL", "LOGGED", "PSU fault", hostname = "node10")
  ev3 <- cops_notify_event("CPU_DIGEST", "CPU", "HIGH", "OPEN", "CPU thermal fault", hostname = "node11")
  for (event in list(ev2, ev3)) {
    matched <- cops_notify_rule_match(event, con)
    stopifnot(identical(matched$rule, "hardware_alerts"), !isTRUE(matched$immediate),
      is.null(cops_notify_queue_event(event, con)))
    # Backdate the stored copy into the first digest window.
    stored_id <- DBI::dbGetQuery(con, "SELECT event_id FROM events WHERE fingerprint=?",
      params = list(event$fingerprint))$event_id
    stopifnot(length(stored_id) == 1L)
    DBI::dbExecute(con, "UPDATE events SET first_seen=?, last_seen=? WHERE event_id=?",
      params = list(format(now2 - 60, "%Y-%m-%dT%H:%M:%S%z"),
                    format(now2 - 60, "%Y-%m-%dT%H:%M:%S%z"), stored_id))
  }
  stopifnot(DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 0L)
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$enabled <<- FALSE
  stopifnot(length(cops_notify_schedule_reports(con, now2)) == 0L)
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$groups$administrators$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$groups$hardware$enabled <<- FALSE
  stopifnot(length(cops_notify_schedule_reports(con, now2)) == 0L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM report_runs")$n == 0L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 0L)
  COPS_NOTIFICATION_CFG$groups$administrators$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$groups$hardware$enabled <<- TRUE
  reports2 <- cops_notify_schedule_reports(con, now2)
  runs2 <- DBI::dbGetQuery(con, "SELECT report_type FROM report_runs")
  rows2 <- DBI::dbGetQuery(con, "SELECT recipient, template, body_text, body_html FROM outbox")
  stopifnot(identical(names(reports2), "hardware_alerts"),
    length(reports2$hardware_alerts) == 2L, nrow(runs2) == 1L,
    identical(runs2$report_type, "hardware_alerts"),
    nrow(rows2) == 2L,
    identical(sort(rows2$recipient), hardware_recipients),
    all(rows2$template == "hardware_alerts"), all(nzchar(rows2$body_html)),
    all(grepl("PSU fault", rows2$body_text, fixed = TRUE)),
    all(grepl("CPU thermal fault", rows2$body_text, fixed = TRUE)),
    all(grepl("Existing SEL memory fault", rows2$body_text, fixed = TRUE)),
    identical(legacy_row, DBI::dbGetQuery(con, "SELECT * FROM events WHERE fingerprint=?",
      params = list(legacy_sel$fingerprint))), length(mails) == 1L)
  # Same tick: no re-run. One minute early: still not due. Next interval: due
  # again but there is nothing new to report.
  stopifnot(length(cops_notify_schedule_reports(con, now2)) == 0L,
    !"hardware_alerts" %in% names(cops_notify_schedule_reports(con, now2 + 299)),
    !length(unlist(cops_notify_schedule_reports(con, now2 + 300))),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM report_runs")$n == 1L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 2L)
  COPS_NOTIFICATION_CFG <<- cfg
  cat("OK\n")

  cat("legacy SEL digest watermark preserves unreported hardware: ")
  DBI::dbExecute(con, "DELETE FROM events")
  DBI::dbExecute(con, "DELETE FROM outbox")
  DBI::dbExecute(con, "DELETE FROM report_runs")
  COPS_NOTIFICATION_CFG$display_timezone <<- "UTC"
  COPS_NOTIFICATION_CFG$rules$daily_digest$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$rules$weekly_report$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$repeat_minutes <<- 5L
  COPS_NOTIFICATION_CFG$groups$administrators <<- list(enabled = TRUE, recipients = list("admin@example.edu"))
  tick <- as.POSIXct("2026-09-07 12:05:00", tz = "UTC")
  # Hardware last ran at 12:00; legacy SEL last ran at 12:02. The older
  # SEL timestamp sorts later as text, so the watermark must compare instants.
  DBI::dbAppendTable(con, "report_runs", data.frame(
    run_id = c("hardware_alerts:legacy-hardware", "sel_alerts:legacy-earlier", "sel_alerts:legacy-latest"),
    report_type = c("hardware_alerts", "sel_alerts", "sel_alerts"),
    generated_at = c("2026-09-07T12:00:00Z", "2026-09-07T13:58:00+0200", "2026-09-07T08:02:00-0400"),
    sent_to = "hardware@example.edu", status = "QUEUED"))
  legacy_message <- cops_notify_queue("hardware@example.edu", "sel_alerts", "Legacy SEL report",
    "Previously queued SEL entries", dedupe_key = "sel_alerts:legacy-latest|hardware@example.edu", con = con)
  old_runs_query <- "SELECT * FROM report_runs WHERE run_id LIKE '%:legacy-%' ORDER BY run_id"
  old_runs <- DBI::dbGetQuery(con, old_runs_query)
  old_message <- DBI::dbGetQuery(con, "SELECT * FROM outbox WHERE message_id=?",
    params = list(legacy_message))
  entries <- data.frame(
    type = c("SEL_BEFORE", "SEL_BOUNDARY", "SEL_FRESH", "CPU_BETWEEN"),
    category = c("SEL", "SEL", "SEL", "CPU"),
    summary = c("Already reported SEL", "Boundary reported SEL", "Fresh SEL fault", "Unreported CPU fault"),
    stamp = c("2026-09-07T14:01:00+0200", "2026-09-07T12:02:00Z",
      "2026-09-07T08:03:00-0400", "2026-09-07T12:01:00Z"))
  for (i in seq_len(nrow(entries))) {
    entry <- cops_notify_event(entries$type[i], entries$category[i], "HIGH",
      if (entries$category[i] == "SEL") "LOGGED" else "OPEN",
      entries$summary[i], hostname = paste0("migration-node", i))
    entry$first_seen <- entries$stamp[i]
    cops_notify_store_event(entry, con)
  }
  old_events <- DBI::dbGetQuery(con, "SELECT * FROM events ORDER BY event_id")
  # Historical event queries still expose all four records; only outbound
  # digests suppress SEL entries already covered by the legacy feed.
  history <- cops_notify_feed_events(con, "hardware_alerts", tick - 300, tick)
  stopifnot(identical(sort(history$event_type), sort(entries$type)))
  migrated <- cops_notify_schedule_reports(con, tick)
  merged_rows <- DBI::dbGetQuery(con, "SELECT recipient, body_text FROM outbox WHERE template='hardware_alerts'")
  stopifnot(identical(names(migrated), "hardware_alerts"),
    nrow(merged_rows) == 2L, identical(sort(merged_rows$recipient), hardware_recipients),
    all(grepl("Fresh SEL fault", merged_rows$body_text, fixed = TRUE)),
    all(grepl("Unreported CPU fault", merged_rows$body_text, fixed = TRUE)),
    !any(grepl("Already reported SEL", merged_rows$body_text, fixed = TRUE)),
    !any(grepl("Boundary reported SEL", merged_rows$body_text, fixed = TRUE)),
    length(cops_notify_schedule_reports(con, tick)) == 0L,
    length(cops_notify_schedule_reports(con, tick + 299)) == 0L,
    length(cops_notify_schedule_reports(con, tick + 300)) == 0L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM report_runs")$n == 4L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 3L,
    identical(old_runs, DBI::dbGetQuery(con, old_runs_query)),
    identical(old_message, DBI::dbGetQuery(con, "SELECT * FROM outbox WHERE message_id=?",
      params = list(legacy_message))),
    identical(old_events, DBI::dbGetQuery(con, "SELECT * FROM events ORDER BY event_id")),
    length(mails) == 1L)
  COPS_NOTIFICATION_CFG <<- cfg
  cat("OK\n")

  cat("older SEL watermark catches up once without replaying hardware: ")
  DBI::dbExecute(con, "DELETE FROM events")
  DBI::dbExecute(con, "DELETE FROM outbox")
  DBI::dbExecute(con, "DELETE FROM report_runs")
  COPS_NOTIFICATION_CFG$display_timezone <<- "UTC"
  COPS_NOTIFICATION_CFG$rules$daily_digest$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$rules$weekly_report$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$repeat_minutes <<- 5L
  COPS_NOTIFICATION_CFG$groups$administrators <<- list(enabled = TRUE, recipients = list("admin@example.edu"))
  tick <- as.POSIXct("2026-09-07 12:07:00", tz = "UTC")
  # SEL last ran at 12:00, before hardware at 12:02. The hardware offset
  # sorts after the next UTC report even though it represents an older run.
  DBI::dbAppendTable(con, "report_runs", data.frame(
    run_id = c("sel_alerts:legacy-inverse-sel", "hardware_alerts:legacy-inverse-hardware"),
    report_type = c("sel_alerts", "hardware_alerts"),
    generated_at = c("2026-09-07T08:00:00-0400", "2026-09-07T14:02:00+0200"),
    sent_to = "hardware@example.edu", status = "QUEUED"))
  legacy_message <- cops_notify_queue("hardware@example.edu", "hardware_alerts", "Legacy hardware report",
    "Previously queued hardware entries", dedupe_key = "hardware_alerts:legacy-inverse-hardware|hardware@example.edu", con = con)
  old_runs <- DBI::dbGetQuery(con, old_runs_query)
  old_message <- DBI::dbGetQuery(con, "SELECT * FROM outbox WHERE message_id=?",
    params = list(legacy_message))
  entries <- data.frame(
    type = c("SEL_BACKLOG", "CPU_REPORTED", "CPU_FRESH"),
    category = c("SEL", "CPU", "CPU"),
    summary = c("Unreported older SEL", "Already reported CPU", "Fresh hardware fault"),
    stamp = c("2026-09-07T14:01:00+0200", "2026-09-07T08:01:00-0400", "2026-09-07T12:04:00Z"))
  for (i in seq_len(nrow(entries))) {
    entry <- cops_notify_event(entries$type[i], entries$category[i], "HIGH",
      if (entries$category[i] == "SEL") "LOGGED" else "OPEN",
      entries$summary[i], hostname = paste0("inverse-node", i))
    entry$first_seen <- entries$stamp[i]
    cops_notify_store_event(entry, con)
  }
  caught_up <- cops_notify_schedule_reports(con, tick)
  rows <- DBI::dbGetQuery(con, "SELECT message_id, body_text FROM outbox")
  first_rows <- rows[rows$message_id %in% unlist(caught_up$hardware_alerts), , drop = FALSE]
  stopifnot(identical(names(caught_up), "hardware_alerts"), nrow(first_rows) == 2L,
    all(grepl("Unreported older SEL", first_rows$body_text, fixed = TRUE)),
    all(grepl("Fresh hardware fault", first_rows$body_text, fixed = TRUE)),
    !any(grepl("Already reported CPU", first_rows$body_text, fixed = TRUE)),
    length(cops_notify_schedule_reports(con, tick)) == 0L,
    length(cops_notify_schedule_reports(con, tick + 299)) == 0L)
  next_cpu <- cops_notify_event("CPU_NEXT", "CPU", "HIGH", "OPEN", "Next hardware fault", hostname = "inverse-next")
  next_cpu$first_seen <- "2026-09-07T08:08:00-0400"
  cops_notify_store_event(next_cpu, con)
  second <- cops_notify_schedule_reports(con, tick + 300)
  rows <- DBI::dbGetQuery(con, "SELECT message_id, body_text FROM outbox")
  next_rows <- rows[rows$message_id %in% unlist(second$hardware_alerts), , drop = FALSE]
  stopifnot(identical(names(second), "hardware_alerts"), nrow(next_rows) == 2L,
    all(grepl("Next hardware fault", next_rows$body_text, fixed = TRUE)),
    !any(grepl("Unreported older SEL", next_rows$body_text, fixed = TRUE)),
    !any(grepl("Already reported CPU", next_rows$body_text, fixed = TRUE)),
    !any(grepl("Fresh hardware fault", next_rows$body_text, fixed = TRUE)),
    length(cops_notify_schedule_reports(con, tick + 300)) == 0L,
    length(cops_notify_schedule_reports(con, tick + 600)) == 0L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM report_runs")$n == 4L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 5L,
    identical(old_runs, DBI::dbGetQuery(con, old_runs_query)),
    identical(old_message, DBI::dbGetQuery(con, "SELECT * FROM outbox WHERE message_id=?",
      params = list(legacy_message))), length(mails) == 1L)
  COPS_NOTIFICATION_CFG <<- cfg
  cat("OK\n")

  cat("agent heartbeat liveness state machine: ")
  nowz <- function(secs = 0) format(Sys.time() - secs, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  agent_asset <- function(id, age, lc = "commissioned", st = "healthy",
                          host = paste0("h-", id), agent = paste0("ag-", id)) {
    list(asset_id = id, agent_id = agent, inventory_name = host,
         status = st, lifecycle_state = lc, last_seen = nowz(age),
         profile = "compute", cluster = "Pioneer",
         desired_version = NA, installed_version = "1",
         certificate_expiry = NA, last_update_result = "")
  }
  DBI::dbExecute(con, "DELETE FROM events")
  DBI::dbExecute(con, "DELETE FROM outbox")
  # Baseline seeding (documented choice): an asset first observed already
  # offline must NOT alert — first observation is indistinguishable from
  # "was offline before tracking existed", so the pass seeds state and only
  # alerts on a transition from a previously seen non-offline state.
  seeded <- cops_notify_agent_liveness(con, list(
    agent_asset("a1", 0), agent_asset("a2", 9000),
    agent_asset("a3", 9000, lc = "decommissioned", st = "retired"),
    agent_asset("a4", 9000, lc = "retired", st = "retired"),
    agent_asset("a5", 9000, agent = ""),                     # no agent binding
    agent_asset("a6", 0, st = "enrollment_pending")))        # pending enrollment
  stopifnot(length(seeded$events) == 0L,
    identical(seeded$state$a1$state, "ok"),
    identical(seeded$state$a2$state, "offline"),
    is.null(seeded$state$a3), is.null(seeded$state$a4),
    is.null(seeded$state$a5), is.null(seeded$state$a6))
  # ok -> offline fires AGENT_OFFLINE once; a2 (still offline) stays quiet.
  tr <- cops_notify_agent_liveness(con, list(agent_asset("a1", 8000), agent_asset("a2", 9000)), seeded$state)
  stopifnot(length(tr$events) == 1L,
    tr$events[[1]]$event_type == "AGENT_OFFLINE",
    tr$events[[1]]$category == "AGENT",
    tr$events[[1]]$severity == "WARNING",
    tr$events[[1]]$hostname == "h-a1",
    identical(cops_notify_feed_for_event(tr$events[[1]]), "hardware_alerts"),
    identical(cops_notify_template_for(tr$events[[1]]), "agent_offline"))
  stored <- cops_notify_store_event(tr$events[[1]], con)
  cops_notify_queue_event(stored, con)
  stopifnot(DBI::dbGetQuery(con,
    "SELECT count(*) n FROM outbox WHERE template = 'agent_offline'")$n >= 1L,
    identical(cops_or_dash(tr$events[[1]]$metadata$condition, ""), "agent_offline"),
    identical(cops_or_dash(tr$events[[1]]$metadata$asset_id, ""), "a1"))
  # Repeated evaluation of the same offline state dedupes — no second event
  # or message while the incident is open.
  rep1 <- cops_notify_agent_liveness(con, list(agent_asset("a1", 8100), agent_asset("a2", 9100)), tr$state)
  stopifnot(length(rep1$events) == 0L)
  queued_before <- DBI::dbGetQuery(con,
    "SELECT count(*) n FROM outbox WHERE template = 'agent_offline'")$n
  stored2 <- cops_notify_store_event(tr$events[[1]], con)
  cops_notify_queue_event(stored2, con)
  stopifnot(DBI::dbGetQuery(con,
    "SELECT count(*) n FROM outbox WHERE template = 'agent_offline'")$n == queued_before,
    DBI::dbGetQuery(con,
      "SELECT occurrence_count n FROM events WHERE event_type = 'AGENT_OFFLINE'")$n == 2L)
  # offline -> stale records the state but must NOT recover (not "ok").
  st <- cops_notify_agent_liveness(con, list(agent_asset("a1", 1000)), rep1$state)
  stopifnot(length(st$events) == 0L, identical(st$state$a1$state, "stale"),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE event_type='AGENT_OFFLINE' AND status='OPEN'")$n == 1L)
  # stale -> ok closes the incident with a RECOVERY mail (an incident exists).
  rc <- cops_notify_agent_liveness(con, list(agent_asset("a1", 5)), st$state)
  stopifnot(length(rc$events) == 1L, rc$events[[1]]$event_type == "RECOVERY",
    identical(cops_notify_template_for(rc$events[[1]]), "agent_recovered"))
  cops_notify_queue_event(cops_notify_store_event(rc$events[[1]], con), con)
  stopifnot(DBI::dbGetQuery(con,
    "SELECT count(*) n FROM outbox WHERE template = 'agent_recovered'")$n >= 1L,
    DBI::dbGetQuery(con, "SELECT status FROM events WHERE event_type='AGENT_OFFLINE'")$status == "RECOVERED")
  # ok -> ok with no incident must NOT emit a recovery.
  nr <- cops_notify_agent_liveness(con, list(agent_asset("a1", 5)), rc$state)
  stopifnot(length(nr$events) == 0L)
  # Decommissioned/retired assets never alert, even after being tracked: a
  # tracked asset that is retired drops its state and silently resolves an
  # open incident.
  tr2 <- cops_notify_agent_liveness(con, list(agent_asset("a2", 0)), rep1$state)
  stopifnot(length(tr2$events) == 0L)          # a2: offline->ok, no incident -> silent
  tr3 <- cops_notify_agent_liveness(con, list(agent_asset("a2", 8000)), tr2$state)
  stopifnot(length(tr3$events) == 1L)          # now tracked ok -> offline fires
  cops_notify_store_event(tr3$events[[1]], con)
  retired <- cops_notify_agent_liveness(con,
    list(agent_asset("a2", 8000, lc = "decommissioned", st = "retired")), tr3$state)
  stopifnot(length(retired$events) == 0L, is.null(retired$state$a2),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE event_type='AGENT_OFFLINE' AND status IN ('OPEN','ACKNOWLEDGED')")$n == 0L)
  # Threshold change respected: shrink offline_sec and a previously-healthy
  # heartbeat age now maps to the offline state (helper contract, not local math).
  saved_thresholds <- cops_agent_thresholds()
  COPS_SITE$agent_stale_sec <<- 20
  COPS_SITE$agent_offline_sec <<- 60
  th_pass <- cops_notify_agent_liveness(con, list(agent_asset("b1", 30)), list())
  stopifnot(identical(th_pass$state$b1$state, "stale"),   # 30s > 20s stale, < 60s offline
    length(th_pass$events) == 0L)                         # first-seen stale: seed, no alert
  th_pass2 <- cops_notify_agent_liveness(con, list(agent_asset("b1", 70)), th_pass$state)
  stopifnot(identical(th_pass2$state$b1$state, "offline"),
    length(th_pass2$events) == 1L)                        # stale -> offline fires
  COPS_SITE$agent_stale_sec <<- saved_thresholds$stale_sec
  COPS_SITE$agent_offline_sec <<- saved_thresholds$offline_sec
  # Maintenance suppression: an OPEN Slurm maintenance incident covering the
  # node suppresses the offline fire and freezes the tracked state so the
  # alert still arms for after the window.
  maint_ev <- cops_notify_event("SLURM_NODE_STATE", "SLURM", "INFO", "OPEN",
    "h-m1 entered maintenance drain", hostname = "h-m1",
    metadata = list(condition = "maintenance"))
  cops_notify_store_event(maint_ev, con)
  m_seed <- cops_notify_agent_liveness(con, list(agent_asset("m1", 0)), list())
  stopifnot(identical(m_seed$state$m1$state, "ok"))
  m_off <- cops_notify_agent_liveness(con, list(agent_asset("m1", 9000)), m_seed$state)
  stopifnot(length(m_off$events) == 0L,
    identical(m_off$state$m1$state, "ok"))                # frozen, not "offline"
  cops_notify_resolve_event(maint_ev$fingerprint, con)
  m_after <- cops_notify_agent_liveness(con, list(agent_asset("m1", 9000)), m_off$state)
  stopifnot(length(m_after$events) == 1L,
    m_after$events[[1]]$event_type == "AGENT_OFFLINE")    # fires once maintenance ends
  cat("OK\n")

  cat("liveness pass through cops_notify_process_snapshot: ")
  saved_assets_fn <- cops_notify_agent_assets
  cops_notify_agent_assets <<- function() list(agent_asset("e1", 0))
  DBI::dbExecute(con, "DELETE FROM events")
  snap_good <- snap(node())
  invisible(cops_notify_process_snapshot(snap_good, NULL, con, dispatch = FALSE))
  checkpoint <- readRDS(COPS_SITE$notify_snapshot)
  stopifnot(identical(checkpoint$agent_liveness$e1$state, "ok"))   # state rides the snapshot checkpoint
  cops_notify_agent_assets <<- function() list(agent_asset("e1", 9000))
  evs <- cops_notify_process_snapshot(snap_good, NULL, con, dispatch = FALSE)
  stopifnot(any(vapply(evs, function(e) identical(e$event_type, "AGENT_OFFLINE"), logical(1))),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE event_type='AGENT_OFFLINE' AND status='OPEN'")$n == 1L)
  # Second identical tick: dedupe holds (occurrence_count bumps, no dup row).
  invisible(cops_notify_process_snapshot(snap_good, NULL, con, dispatch = FALSE))
  stopifnot(DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE event_type='AGENT_OFFLINE'")$n == 1L)
  # A registry failure must not abort the other passes or lose state.
  cops_notify_agent_assets <<- function() stop("registry unavailable")
  evs2 <- cops_notify_process_snapshot(snap_good, NULL, con, dispatch = FALSE)
  stopifnot(is.list(evs2))
  cops_notify_agent_assets <<- saved_assets_fn
  cat("OK\n")

  cat("error_summary sanitization strips credential-shaped strings: ")
  dirty <- paste("sendmail failure:", "password=hunter2",
    "smtp_token: abcDEF123", "user:s3cret@relay",
    "Bearer eyJhbGciOiJIUzI1NiJ9.payload", "enr-a1b2c3d4e5f6a7b8c9d0e1f2")
  clean <- cops_sanitize_error(dirty)
  stopifnot(!grepl("hunter2|abcDEF123|s3cret|eyJhbGci|a1b2c3d4e5f6a7b8", clean),
    grepl("REDACTED", clean))
  mid <- paste0("MSG-SANIT-", as.integer(Sys.time()))
  DBI::dbExecute(con,
    "INSERT INTO outbox (message_id, template, recipient, subject, status, created_at)
     VALUES (?,?,?,?,?,?)",
    params = list(mid, "test_email", "ops@example.edu", "sanit", "SENDING", nowz()))
  cops_notify_record_attempt(mid, "FAILED", error = dirty,
    transport = "local_sendmail", response = dirty, con = con)
  cops_notify_update_message(mid, "RETRY", error = dirty, con = con)
  stored_err <- DBI::dbGetQuery(con,
    "SELECT error_summary FROM outbox WHERE message_id = ?", params = list(mid))$error_summary
  att_err <- DBI::dbGetQuery(con,
    "SELECT error_summary, transport_response FROM delivery_attempts WHERE message_id = ?",
    params = list(mid))
  stopifnot(!grepl("hunter2|s3cret|eyJhbGci", stored_err),
    !grepl("hunter2|s3cret|eyJhbGci", att_err$error_summary[1]),
    !grepl("hunter2|s3cret|eyJhbGci", att_err$transport_response[1]),
    is.na(cops_sanitize_error(NULL)), is.na(cops_sanitize_error(NA)))
  DBI::dbExecute(con, "DELETE FROM outbox WHERE message_id = ?", params = list(mid))
  cat("OK\n")

  cat("agent template rendering escapes hostile values: ")
  hostile <- cops_notify_template_samples()$agent_offline
  hostile$hostname <- "comp<img src=x onerror=alert(1)>"
  hostile$profile <- "gpu<script>"
  hostile$cluster <- "P\"><svg>"
  hostile$details <- "heart<beat>&\"quotes\""
  rendered <- cops_notification_render("agent_offline", hostile, html = TRUE)
  stopifnot(!grepl("<img src=x|gpu<script>|heart<beat>", rendered$html, fixed = FALSE),
    grepl("&lt;img", rendered$html, fixed = TRUE) || grepl("&lt;", rendered$html, fixed = TRUE),
    !grepl("\n", rendered$subject), nzchar(rendered$text))
  rec_render <- cops_notification_render("agent_recovered",
    cops_notify_template_samples()$agent_recovered, html = TRUE)
  stopifnot(nzchar(rec_render$html), nzchar(rec_render$text),
    grepl("RECOVERED", rec_render$subject, fixed = TRUE))
  cat("OK\n")

  cat("CLI drains existing mail when collection is missing: ")
  worker_cfg <- cfg
  for (name in names(worker_cfg$groups)) worker_cfg$groups[[name]] <- list(enabled = FALSE, recipients = list())
  for (name in names(worker_cfg$rules)) worker_cfg$rules[[name]]$enabled <- FALSE
  yaml::write_yaml(worker_cfg, Sys.getenv("COPS_NOTIFICATIONS_CONFIG"))
  fake_sendmail <- file.path(root, "sendmail")
  writeLines(c("#!/bin/sh", "cat >/dev/null", "exit 0"), fake_sendmail)
  Sys.chmod(fake_sendmail, "0755")
  queued <- cops_notify_queue("mxa1026@case.edu", "test_email", "CLI isolation test", "fixture", test_mode = TRUE, con = con)
  worker <- processx::run("Rscript", c("--vanilla", "bin/cops-notify", "process"),
    env = c(COPS_ENV_FILE = "/dev/null", COPS_APP_DIR = normalizePath("."),
      COPS_ENV = "development", COPS_LIB_DIR = root,
      COPS_NOTIFICATIONS_CONFIG = Sys.getenv("COPS_NOTIFICATIONS_CONFIG"),
      COPS_NOTIFY_TEST_RECIPIENT = "mxa1026@case.edu",
      COPS_AUTH_DB = file.path(root, "auth.sqlite"), COPS_AUDIT_LOG = file.path(root, "audit.log"),
      COPS_CACHE_DIR = file.path(root, "missing-cache"),
      COPS_COLLECTION_FILE = file.path(root, "missing-snapshot.json"),
      COPS_NOTIFY_WORKER_LOCK = file.path(root, "worker.lock"),
      COPS_SENDMAIL_PATH = fake_sendmail), error_on_status = FALSE, timeout = 15000)
  # A completed tick exits 0 even when evaluation is DEGRADED — degradation
  # is persisted worker_status, not a process execution failure; exit 2 is
  # reserved for the outer error handler in bin/cops-notify.
  stopifnot(worker$status == 0L, grepl("DEGRADED", worker$stdout, fixed = TRUE),
    DBI::dbGetQuery(con, "SELECT status FROM outbox WHERE message_id=?", params = list(queued))$status == "SENT",
    !dir.exists(file.path(root, "worker.lock")))
  cat("OK\n")
}
main()
cat("notification engine integration tests: OK\n")

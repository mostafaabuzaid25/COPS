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
  evs <- cops_notify_process_snapshot(down, good, con, dispatch = FALSE)
  stopifnot(length(evs) == 2L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE status='OPEN'")$n == 2L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 4L)
  cops_notify_process_snapshot(down, good, con, dispatch = FALSE)
  stopifnot(DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox")$n == 4L)
  cops_notify_process_snapshot(good, down, con, dispatch = FALSE)
  recovered <- DBI::dbGetQuery(con, "SELECT status, severity FROM events")
  stopifnot(all(recovered$status == "RECOVERED"), all(recovered$severity == "HIGH"),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM outbox WHERE template='recovery'")$n == 4L)
  before <- DBI::dbGetQuery(con, "SELECT count(*) n FROM events")$n
  checkpoint <- readRDS(COPS_SITE$notify_snapshot)
  # The anti-flood throttle would legitimately suppress this flap; expire the
  # windows so the fixture exercises the transactional rollback path instead.
  DBI::dbExecute(con, "DELETE FROM suppression")
  DBI::dbExecute(con, "CREATE TEMP TRIGGER fail_queue BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT,'fixture failure'); END")
  stopifnot(fails(cops_notify_process_snapshot(down, good, con, dispatch = FALSE)),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events")$n == before,
    identical(checkpoint, readRDS(COPS_SITE$notify_snapshot)))
  DBI::dbExecute(con, "DROP TRIGGER fail_queue")
  stopifnot(DBI::dbIsValid(con), length(mails) == 0L)
  unknown <- cops_notify_diff_nodes(list(node(NA_character_, NA_character_)), good$nodes, con)
  stopifnot(length(unknown) == 0L)
  cat("OK\n")

  cat("routing controls, suppressed recipients, and repeated action identities: ")
  ev <- cops_notify_event("CPU_HIGH", "CPU", "HIGH", "OPEN", "CPU high", hostname = "node02")
  COPS_NOTIFICATION_CFG$rules$high_alerts$enabled <<- FALSE
  stopifnot(is.null(cops_notify_rule_match(ev, con)))
  COPS_NOTIFICATION_CFG$rules$high_alerts$enabled <<- TRUE
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$immediate <<- FALSE
  stopifnot(is.null(cops_notify_queue_event(ev, con)))
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$immediate <<- TRUE
  for (name in names(COPS_NOTIFICATION_CFG$groups)) COPS_NOTIFICATION_CFG$groups[[name]]$enabled <<- FALSE
  stopifnot(length(cops_notify_recipient_groups(ev, "hardware_alerts")) == 0L)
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

  cat("per-feed repetition interval digests: ")
  stopifnot(cops_notify_rule_interval_s(list()) == 0,
    cops_notify_rule_interval_s(list(repeat_days = 1L, repeat_hours = 2L, repeat_minutes = 30L)) == 95400,
    cops_notify_rule_interval_s(list(repeat_minutes = "5")) == 300)
  bad <- cfg; bad$rules$sel_alerts$repeat_hours <- 24
  stopifnot(!suppressWarnings(cops_save_notification_config(bad)))
  DBI::dbExecute(con, "DELETE FROM events")
  DBI::dbExecute(con, "DELETE FROM report_runs")
  now2 <- as.POSIXct("2026-09-07 12:00:00", tz = "UTC")
  # Interval mode demotes an immediate feed to digest — live dispatch path
  # returns non-immediate so cops_notify_queue_event only stores the event.
  COPS_NOTIFICATION_CFG$rules$sel_alerts$repeat_minutes <<- 5L
  ev2 <- cops_notify_event("SEL_CRIT2", "SEL", "CRITICAL", "OPEN", "PSU fault", hostname = "node10")
  match2 <- cops_notify_rule_match(ev2, con)
  stopifnot(!is.null(match2), !isTRUE(match2$immediate),
    is.null(cops_notify_queue_event(ev2, con)))
  # Backdate the stored copy into the first digest window.
  stored_id <- DBI::dbGetQuery(con, "SELECT event_id FROM events WHERE fingerprint=?",
    params = list(ev2$fingerprint))$event_id
  stopifnot(length(stored_id) == 1L)
  DBI::dbExecute(con, "UPDATE events SET first_seen=?, last_seen=? WHERE event_id=?",
    params = list(format(now2 - 60, "%Y-%m-%dT%H:%M:%S%z"),
                  format(now2 - 60, "%Y-%m-%dT%H:%M:%S%z"), stored_id))
  reports2 <- cops_notify_schedule_reports(con, now2)
  stopifnot("sel_alerts" %in% names(reports2),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM report_runs WHERE report_type='sel_alerts'")$n == 1L,
    DBI::dbGetQuery(con,
      "SELECT count(*) n FROM outbox WHERE template='sel_alerts' AND body_text LIKE '%PSU fault%'")$n >= 1L)
  # Same tick: no re-run. One minute early: still not due. Next interval: due
  # again but there is nothing new to report.
  stopifnot(length(cops_notify_schedule_reports(con, now2)) == 0L,
    !"sel_alerts" %in% names(cops_notify_schedule_reports(con, now2 + 299)),
    !length(unlist(cops_notify_schedule_reports(con, now2 + 300))))
  COPS_NOTIFICATION_CFG$rules$sel_alerts$repeat_minutes <<- NULL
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

# SEL snapshot ingestion, durable delivery identity, and hardware digest routing.
# All state is temporary; any attempted mail dispatch fails this fixture.
suppressPackageStartupMessages({
  source("R/utils.R")
  source("R/profile_registry.R")
  source("R/site.R")
  source("R/api_client.R")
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
})

main <- function() {
  root <- tempfile("cops-sel-notify-")
  dir.create(root)
  on.exit(unlink(root, recursive = TRUE), add = TRUE)
  Sys.setenv(COPS_ENV = "development", COPS_NOTIFICATIONS_CONFIG = file.path(root, "routing.yml"))
  COPS_SITE$notify_snapshot <<- file.path(root, "previous.rds")
  COPS_SITE$lib_dir <<- root
  COPS_NOTIFICATION_CFG <<- COPS_NOTIFICATION_DEFAULTS
  COPS_NOTIFICATION_CFG$display_timezone <<- "UTC"
  for (group in names(COPS_NOTIFICATION_CFG$groups)) COPS_NOTIFICATION_CFG$groups[[group]]$enabled <<- FALSE
  COPS_NOTIFICATION_CFG$groups$hardware <<- list(enabled = TRUE, recipients = list("hardware@example.edu"))
  COPS_NOTIFICATION_CFG$groups$operators <<- list(enabled = TRUE, recipients = list("ops@example.edu"))
  COPS_NOTIFICATION_CFG$groups$weekly_reports <<- list(enabled = TRUE, recipients = list("weekly@example.edu"))
  COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = TRUE)
  cops_notify_audit_log <<- function(...) invisible(NULL)
  cops_auth_audit_log <<- function(...) invisible(NULL)
  cops_notify_process_outbox <<- function(...) stop("SEL fixture must never dispatch mail")
  cops_notify_agent_assets <<- function() NULL
  con <- cops_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)
  base_time <- Sys.time() - 120
  stamp <- function(offset = 0) cops_notify_timestamp(base_time + offset)
  record <- function(id, severity = "Info", direction = "Asserted", description = paste("entry", id)) {
    list(record_id = as.character(id), severity = severity, timestamp = paste0("11/21/2026 10:00:", id),
      sensor = "DIMM A1", description = description, state = direction)
  }
  node <- function(records = list(), at = 0, status = "ok") {
    list(node = "node01", hostname = "node01", bmc_ip = "192.0.2.1", bmc = list(status = "ok"),
      slurm = list(state = "IDLE"), sel = list(status = status, events = records,
        collected_at = stamp(at), source = "freeipmi_oob", source_type = "oob",
        transport = "freeipmi_oob", fresh = TRUE, bounded = TRUE, window = 50L))
  }
  snapshot <- function(nd) list(generated_at = cops_notify_timestamp(), nodes = list(node01 = nd))
  process <- function(nd, previous = NULL) cops_notify_process_snapshot(snapshot(nd), previous, con, dispatch = FALSE)
  count <- function(table) DBI::dbGetQuery(con, paste("SELECT count(*) n FROM", table))$n
  empty <- snapshot(node())

  cat("successful baseline and all SEL severities with unchanged Slurm: ")
  backlog <- process(node(list(record("old", "Critical"))), list(nodes = list()))
  stopifnot(!length(backlog), count("events") == 0L, count("outbox") == 0L)
  # Reset only the fixture checkpoint to a verified empty initial log.
  process(node(), list(nodes = list()))
  records <- list(record("01", "Critical"), record("02", "High"), record("03", "Warning"),
                  record("04", "Info"), record("05", "Critical", "Deasserted"))
  emitted <- process(node(records, 5))
  stored <- DBI::dbGetQuery(con, "SELECT * FROM events")
  stopifnot(length(emitted) == 5L, count("events") == 5L, count("outbox") == 5L,
    all(stored$category == "SEL"), all(stored$status == "LOGGED"),
    identical(sort(stored$severity), sort(c("CRITICAL", "HIGH", "WARNING", "INFO", "INFO"))),
    all(vapply(emitted, function(ev) identical(cops_notify_feed_for_event(ev), "hardware_alerts"), logical(1))))
  metadata <- jsonlite::fromJSON(stored$metadata[1])
  stopifnot(nzchar(metadata$sel_raw), metadata$source_type == "oob",
    nzchar(metadata$event_timestamp), metadata$bmc_ip == "192.0.2.1")
  cat("OK\n")

  cat("reordering, bounded rollover, restart, and checkpoint replay dedupe: ")
  process(node(rev(records), 6))
  process(node(list(records[[5]]), 7))
  process(node(records, 8))
  # Replaying the pre-event checkpoint must use the durable event ID, since
  # ordinary LOGGED rows are not found by the open-incident fingerprint query.
  process(node(records, 9), empty)
  stopifnot(count("events") == 5L, count("outbox") == 5L)
  save_snapshot <- cops_notify_save_current_snapshot
  cops_notify_save_current_snapshot <<- function(...) FALSE
  records[[6]] <- record("06", "Info")
  suppressWarnings(process(node(records, 10)))
  cops_notify_save_current_snapshot <<- save_snapshot
  process(node(records, 10))
  stopifnot(count("events") == 6L, count("outbox") == 6L)
  # Reused hardware record IDs with different timestamps/content are new.
  reused <- record("01", "Warning", description = "record ID reused after log clear")
  process(node(c(records, list(reused)), 11))
  stopifnot(count("events") == 7L, count("outbox") == 7L)
  cat("OK\n")

  cat("unavailable evidence, stale snapshots, missing nodes, and cleared logs: ")
  invalid <- node(list(record("ignored")), 12, "failed")
  process(invalid)
  for (field in c("stale", "partial")) {
    bad <- node(list(record("ignored")), 12)
    bad$sel[[field]] <- TRUE
    process(bad)
  }
  bad <- node(list(record("ignored")), 12); bad$sel$fresh <- FALSE
  process(bad)
  bad <- node(list(record("ignored")), 12); bad$sel$sel_state <- "unknown_after_clear"
  process(bad)
  process(node(list(record("older-snapshot")), 1))
  cops_notify_process_snapshot(list(generated_at = cops_notify_timestamp(), nodes = list()),
    con = con, dispatch = FALSE)
  process(node(records, 13))
  process(node(list(), 14))
  process(node(records, 15))
  stopifnot(count("events") == 7L, count("outbox") == 7L,
    !any(DBI::dbGetQuery(con, "SELECT status FROM events")$status %in% c("OPEN", "RECOVERED")))
  # Failed/partial observations never establish a silent baseline.
  first <- cops_notify_diff_sel(list(node01 = invalid))
  stopifnot(!length(first$state))
  first <- cops_notify_diff_sel(list(node01 = node(list(record("baseline")))))
  stopifnot(!length(first$events), length(first$state$node01$keys) == 1L)
  # An old-format checkpoint's good baseline survives an unavailable first
  # upgraded read, then only the newly observed record is emitted.
  old_nodes <- list(node01 = node(list(record("baseline")), 10))
  upgraded <- cops_notify_diff_sel(list(node01 = invalid), old_nodes)
  resumed <- cops_notify_diff_sel(list(node01 = node(list(record("baseline"), record("new")), 20)),
    state = upgraded$state)
  stopifnot(length(resumed$events) == 1L, resumed$events[[1]]$metadata$record_id == "new")
  cat("OK\n")

  cat("legacy raw logs, hostname fallback, and exact evidence preservation: ")
  legacy <- node(); legacy$node <- NULL; legacy$hostname <- "legacy01"
  legacy$sel <- list(status = 0L, raw = "", collected_at = stamp(20))
  prior <- cops_notify_diff_sel(list(legacy01 = legacy))
  line <- "0a | 11/21/2026 | 10:00:00 | DIMM A1 | Critical ECC fault | Asserted"
  legacy$sel$raw <- line
  legacy$sel$collected_at <- stamp(21)
  newer <- cops_notify_diff_sel(list(legacy01 = legacy), state = prior$state)
  stopifnot(length(newer$events) == 1L, newer$events[[1]]$hostname == "legacy01",
    newer$events[[1]]$metadata$sel_raw == line, newer$events[[1]]$severity == "CRITICAL")
  legacy$hostname <- NULL
  stopifnot(length(cops_notify_diff_sel(list(legacy01 = legacy), state = prior$state)$events) == 1L)
  malformed <- legacy; malformed$sel$raw <- "BMC connection failed"
  stopifnot(is.null(cops_notify_sel_observation(malformed)))
  cat("OK\n")

  cat("transaction rollback preserves unseen records for retry: ")
  checkpoint <- readRDS(COPS_SITE$notify_snapshot)
  extra <- c(records, list(record("transaction")))
  DBI::dbExecute(con, "CREATE TEMP TRIGGER sel_fail_queue BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT,'fixture failure'); END")
  result <- tryCatch(process(node(extra, 30)), error = identity)
  stopifnot(inherits(result, "error"), count("events") == 7L,
    identical(checkpoint, readRDS(COPS_SITE$notify_snapshot)))
  DBI::dbExecute(con, "DROP TRIGGER sel_fail_queue")
  process(node(extra, 30))
  stopifnot(count("events") == 8L, count("outbox") == 8L)
  cat("OK\n")

  cat("hardware scheduling, severity gates, and incident-free daily/weekly summaries: ")
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$repeat_minutes <<- 5L
  digest_rows <- c(extra, list(record("digest", "High")))
  process(node(digest_rows, 35))
  stopifnot(count("events") == 9L, count("outbox") == 8L)
  now <- Sys.time() + 2
  feed <- cops_notify_feed_events(con, "hardware_alerts", now - 300, now)
  stopifnot(nrow(feed) == 9L, all(feed$category == "SEL"),
    length(cops_notify_feed_digest("hardware_alerts", con, now, now - 300, dispatch = FALSE)) == 1L)
  daily <- cops_notify_daily_digest(FALSE, con, now)
  weekly <- cops_notify_weekly_report(FALSE, con, now)
  notable <- cops_notify_digest_notable(cops_notify_report_activity(con, now - 86400, now), limit = 20L)
  stopifnot(daily$open_critical == 0L, daily$open_high == 0L, daily$open_warning == 0L,
    daily$new_critical == 1L, daily$recovered == 0L, weekly$sel_critical == 1L,
    weekly$critical == 0L, weekly$high == 0L, weekly$recovered == 0L,
    any(notable$severity == "INFO"), any(notable$severity == "HIGH"))
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$repeat_minutes <<- NULL
  COPS_NOTIFICATION_CFG$rules$high_alerts$enabled <<- FALSE
  before <- count("outbox")
  digest_rows[[length(digest_rows) + 1L]] <- record("high-disabled", "High")
  process(node(digest_rows, 40))
  stopifnot(count("outbox") == before, count("events") == 10L)
  COPS_NOTIFICATION_CFG$rules$hardware_alerts$enabled <<- FALSE
  digest_rows[[length(digest_rows) + 1L]] <- record("hardware-disabled", "Info")
  process(node(digest_rows, 45))
  stopifnot(count("outbox") == before, count("events") == 11L)
  cat("OK\n")
}
main()
cat("SEL notification tests: OK\n")

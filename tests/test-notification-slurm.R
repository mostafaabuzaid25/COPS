# Slurm state classification, snapshot-diff transitions, render/time
# correctness, and delivery-priority policy — Phase B regressions.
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
})
main <- function() {
  root <- tempfile("cops-slurm-")
  dir.create(root)
  on.exit(unlink(root, recursive = TRUE), add = TRUE)
  Sys.setenv(COPS_ENV = "development", COPS_NOTIFY_TEST_RECIPIENT = "mxa1026@case.edu",
    COPS_NOTIFICATIONS_CONFIG = file.path(root, "routing.yml"))
  COPS_SITE$notify_snapshot <<- file.path(root, "previous.rds")
  COPS_SITE$lib_dir <<- root
  COPS_NOTIFICATION_CFG <<- COPS_NOTIFICATION_DEFAULTS
  COPS_NOTIFICATION_CFG$display_timezone <<- "UTC"
  COPS_NOTIFICATION_CFG$groups$operators <<- list(enabled = TRUE, recipients = list("ops@example.edu"))
  COPS_NOTIFICATION_CFG$groups$slurm <<- list(enabled = TRUE, recipients = list("slurm@example.edu"))
  COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = TRUE)
  cops_notify_audit_log <<- function(...) invisible(NULL)
  cops_auth_audit_log <<- function(...) invisible(NULL)
  cops_notify_from <<- function() "COPS <cops@example.edu>"
  cops_discover_mail <<- function() list(ready = TRUE, send_capable = TRUE,
    sendmail_path = "/mock/sendmail", reason = "test transport")
  mails <- character()
  cops_safe_process_run <<- function(command, args, stdin, ...) {
    mails <<- c(mails, stdin)
    list(status = 0L, stdout = "accepted by fixture", stderr = "")
  }
  cops_notify_init_db()
  con <- cops_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)

  cat("parser table: ")
  p <- cops_notify_slurm_parse("MIXED+PLANNED")
  stopifnot(p$base == "MIXED", identical(p$flags, "PLANNED"), p$label == "MIXED+PLANNED")
  p <- cops_notify_slurm_parse("IDLE*")
  stopifnot(p$base == "IDLE", identical(p$flags, "NOT_RESPONDING"), p$label == "IDLE+NOT_RESPONDING")
  p <- cops_notify_slurm_parse("IDLE~")
  stopifnot(p$base == "IDLE", identical(p$flags, "POWERED_DOWN"))
  p <- cops_notify_slurm_parse("DOWN+DRAIN")
  stopifnot(p$base == "DOWN", identical(p$flags, "DRAIN"), p$label == "DOWN+DRAIN")
  p <- cops_notify_slurm_parse("DRAINED$")
  stopifnot(p$base == "DRAINED", identical(p$flags, "MAINTENANCE"))
  p <- cops_notify_slurm_parse("MIXED-")
  stopifnot(p$base == "MIXED", identical(p$flags, "PLANNED"), p$label == "MIXED+PLANNED")
  p <- cops_notify_slurm_parse("IDLE+POWERED_DOWN")
  stopifnot(p$base == "IDLE", identical(p$flags, "POWERED_DOWN"),
    !identical(cops_notify_slurm_classify(p)$condition, "down"))
  p <- cops_notify_slurm_parse("")
  stopifnot(p$base == "UNKNOWN")
  p <- cops_notify_slurm_parse("missing")
  stopifnot(p$base == "UNKNOWN")
  p <- cops_notify_slurm_parse(" not_configured ")
  stopifnot(p$base == "UNKNOWN")
  # Structured snapshot fields take precedence over the display label.
  p <- cops_notify_slurm_parse("idle", flags = list(state_base = "DRAINED",
    state_flags = c("MAINTENANCE"), reason_set_by = "root", reason_set_at = "T1",
    safe_for_maintenance = TRUE))
  stopifnot(p$base == "DRAINED", identical(p$flags, "MAINTENANCE"),
    p$reason_set_by == "root", isTRUE(p$safe_for_maintenance))
  cat("OK\n")

  cat("classification table: ")
  cl <- function(raw, reason = "", flags = NULL) {
    cops_notify_slurm_classify(cops_notify_slurm_parse(raw, flags = flags), reason = reason)
  }
  stopifnot(cl("UNKNOWN")$condition == "data_quality",
    !isTRUE(cl("UNKNOWN")$incident))
  stopifnot(cl("IDLE*")$condition == "unresponsive",
    cl("IDLE*")$severity == "WARNING", isTRUE(cl("IDLE*")$incident))
  stopifnot(cl("DOWN*")$condition == "down")  # NOT_RESPONDING is moot on a down base
  d <- cl("DOWN", reason = "scheduled maintenance")
  stopifnot(d$condition == "maintenance", d$severity == "INFO", isTRUE(d$incident))
  d <- cl("IDLE+DRAIN", reason = "bad DIMM")
  stopifnot(d$condition == "drain", d$severity == "WARNING", isTRUE(d$incident))
  stopifnot(cl("DOWN")$condition == "down", cl("DOWN")$severity == "CRITICAL")
  stopifnot(cl("FAIL")$condition == "down", cl("FAIL")$severity == "CRITICAL")
  stopifnot(cl("FAILING")$condition == "failing", cl("FAILING")$severity == "HIGH")
  stopifnot(cl("ERROR")$condition == "failing")
  stopifnot(cl("DRAINING", reason = "firmware upgrade")$condition == "maintenance")
  d <- cl("DRAINED$")
  stopifnot(d$condition == "maintenance", d$severity == "INFO", isTRUE(d$incident))
  stopifnot(cl("IDLE+POWERED_DOWN")$condition == "power_activity",
    !isTRUE(cl("IDLE+POWERED_DOWN")$incident))
  stopifnot(cl("FUTURE")$condition == "power_activity")
  stopifnot(cl("MIXED+PLANNED")$condition == "planned",
    !isTRUE(cl("MIXED+PLANNED")$incident))
  stopifnot(cl("ALLOCATED+RESERVED")$condition == "reserved")
  stopifnot(cl("RESERVED", reason = "hardware replacement")$condition == "maintenance",
    cl("RESERVED", reason = "hardware replacement")$severity == "INFO")
  stopifnot(cl("IDLE")$condition == "healthy", cl("MIXED")$condition == "healthy",
    cl("ALLOCATED")$condition == "healthy", cl("COMPLETING")$condition == "healthy")
  cat("OK\n")

  cat("diff_nodes transitions: ")
  nstate <- function(state, reason = "", extra = list()) {
    c(list(node = "n1", hostname = "n1", ssh = list(status = "reachable"),
      bmc = list(status = "ok"), slurm = c(list(state = state, reason = reason), extra)))
  }
  ev_of <- function(cur, prev) cops_notify_diff_nodes(list(cur), list(prev), con)
  # IDLE -> MIXED+PLANNED -> MIXED: one LOGGED activity, zero OPEN, zero recovery.
  e1 <- ev_of(nstate("MIXED+PLANNED"), nstate("IDLE"))
  stopifnot(length(e1) == 1L, identical(e1[[1]]$status, "LOGGED"),
    identical(e1[[1]]$event_type, "SLURM_NODE_ACTIVITY"))
  e2 <- ev_of(nstate("MIXED"), nstate("MIXED+PLANNED"))
  stopifnot(length(e2) == 0L)
  stopifnot(DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE status='OPEN'")$n == 0L)
  # IDLE -> IDLE+DRAIN -> DOWN+DRAIN: open, escalate, two mails, CRITICAL second.
  before_mails <- length(mails)
  e3 <- ev_of(nstate("IDLE+DRAIN", "bad DIMM"), nstate("IDLE"))
  for (e in e3) { e <- cops_notify_store_event(e, con); cops_notify_queue_event(e, con) }
  stopifnot(length(e3) == 1L, e3[[1]]$severity == "WARNING", e3[[1]]$status == "OPEN")
  e4 <- ev_of(nstate("DOWN+DRAIN", "bad DIMM"), nstate("IDLE+DRAIN", "bad DIMM"))
  stopifnot(length(e4) == 1L, e4[[1]]$severity == "CRITICAL")
  stored <- lapply(e4, function(e) cops_notify_store_event(e, con))
  for (e in stored) cops_notify_queue_event(e, con)
  stopifnot(isTRUE(stored[[1]]$escalated), identical(stored[[1]]$previous_severity, "WARNING"))
  queued <- DBI::dbGetQuery(con,
    "SELECT subject FROM outbox WHERE template='slurm_alert' ORDER BY created_at, message_id")
  stopifnot(nrow(queued) >= 2L, any(grepl("CRITICAL", queued$subject, fixed = TRUE)),
    nrow(queued[grepl("CRITICAL", queued$subject, fixed = TRUE), , drop = FALSE]) >= 1L,
    nrow(queued[!grepl("CRITICAL", queued$subject, fixed = TRUE), , drop = FALSE]) >= 1L)
  stopifnot(DBI::dbGetQuery(con,
    "SELECT count(*) n FROM events WHERE status IN ('OPEN','ACKNOWLEDGED')")$n == 1L)
  # DOWN+DRAIN -> IDLE: one RECOVERED event.
  e5 <- ev_of(nstate("IDLE"), nstate("DOWN+DRAIN", "bad DIMM"))
  for (e in e5) { e <- cops_notify_store_event(e, con); cops_notify_queue_event(e, con) }
  stopifnot(length(e5) == 1L, identical(e5[[1]]$status, "RECOVERED"),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE status IN ('OPEN','ACKNOWLEDGED')")$n == 0L)
  # IDLE -> UNKNOWN with an open incident: stays open, no events.
  e6 <- ev_of(nstate("IDLE+DRAIN", "bad DIMM"), nstate("IDLE"))
  for (e in e6) { e <- cops_notify_store_event(e, con); cops_notify_queue_event(e, con) }
  e7 <- ev_of(nstate("UNKNOWN"), nstate("IDLE+DRAIN", "bad DIMM"))
  stopifnot(length(e7) == 0L,
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE status IN ('OPEN','ACKNOWLEDGED')")$n == 1L)
  # UNKNOWN -> IDLE: the still-open incident recovers.
  e8 <- ev_of(nstate("IDLE"), nstate("UNKNOWN"))
  for (e in e8) { e <- cops_notify_store_event(e, con); cops_notify_queue_event(e, con) }
  stopifnot(length(e8) == 1L, identical(e8[[1]]$status, "RECOVERED"),
    DBI::dbGetQuery(con, "SELECT count(*) n FROM events WHERE status IN ('OPEN','ACKNOWLEDGED')")$n == 0L)
  # Maintenance incident recovery carries maintenance wording.
  em <- ev_of(nstate("DRAINED", "firmware upgrade"), nstate("IDLE"))
  stopifnot(length(em) == 1L, identical(em[[1]]$severity, "INFO"), isTRUE(em[[1]]$metadata$condition == "maintenance"))
  stored_m <- cops_notify_store_event(em[[1]], con)
  cops_notify_queue_event(stored_m, con)
  rec_m <- cops_notify_event_recovery(
    cops_notify_event_fingerprint("SLURM", "SLURM_NODE_STATE", "n1"),
    "n1 back to IDLE", con)
  stopifnot(!is.null(rec_m),
    identical(rec_m$recommendation, "Maintenance drain cleared; node returned to service."),
    grepl("maintenance", rec_m$details, fixed = TRUE))
  cops_notify_store_event(rec_m, con)
  # Identical label produces nothing.
  stopifnot(length(ev_of(nstate("IDLE*"), nstate("IDLE*"))) == 0L)
  # slurm_activity feed routing.
  stopifnot(identical(cops_notify_feed_for_event(
    list(status = "LOGGED", category = "SLURM")), "slurm_activity"))
  cat("OK\n")

  cat("render correctness: ")
  hostile <- list(hostname = "n1", summary = "Fan A & B <failed> \"quoted\" C:\\x \\1 fin é",
    severity = "HIGH", status = "OPEN")
  r <- cops_notification_render("critical_alert", hostile, html = TRUE)
  stopifnot(grepl("Fan A & B <failed>", r$subject, fixed = TRUE),
    grepl("C:\\x \\1 fin é", r$subject, fixed = TRUE),
    !grepl("&amp;", r$subject, fixed = TRUE),
    grepl("C:\\x \\1 fin é", r$text, fixed = TRUE))
  if (!is.null(r$html)) {
    stopifnot(grepl("&amp;", r$html, fixed = TRUE) || grepl("&lt;failed&gt;", r$html, fixed = TRUE))
  }
  stopifnot(identical(cops_render_template("x {{missing}} y", list()), "x  y"),
    identical(cops_render_template("{{v}}", list(v = "a\\1b")), "a\\1b"),
    cops_render_template("{{n}}", list(n = 1e12)) == "1000000000000")
  # timestamp fields normalize into the display zone with a raw _utc sibling.
  data <- list(first_seen = "2026-03-08T06:59:00Z", hostname = "n1")
  nd <- cops_notify_normalize_times(data)
  stopifnot(grepl("EST", nd$first_seen, fixed = TRUE) || grepl("UTC", nd$first_seen, fixed = TRUE),
    identical(nd$first_seen_utc, "2026-03-08T06:59:00Z"))
  COPS_NOTIFICATION_CFG$display_timezone <<- "America/New_York"
  nd <- cops_notify_normalize_times(list(first_seen = "2026-03-08T06:59:00Z"))
  stopifnot(grepl("Mar 08, 2026 1:59 AM EST", nd$first_seen, fixed = TRUE))
  COPS_NOTIFICATION_CFG$display_timezone <<- "UTC"
  cat("OK\n")

  cat("time handling: ")
  t1 <- cops_notify_parse_time("2026-03-08T02:59:00-0400")
  t2 <- cops_notify_parse_time("2026-03-08T06:59:00Z")
  stopifnot(t1 == t2)
  COPS_NOTIFICATION_CFG$display_timezone <<- "America/New_York"
  stopifnot(grepl("EST$", cops_notify_fmt("2026-03-08T06:59:00Z", "datetime")),
    grepl("EDT$", cops_notify_fmt("2026-03-08T07:01:00Z", "datetime")))
  rng <- cops_notify_fmt_range("2026-10-21T17:04:00Z", "2026-10-21T19:04:00Z")
  stopifnot(grepl("October 21, 2026", rng, fixed = TRUE), grepl("EDT$", rng))
  COPS_NOTIFICATION_CFG$display_timezone <<- "UTC"
  # Legacy SEL rows and other hardware share one window even when their
  # stored timestamps use different offsets for the same instant.
  DBI::dbExecute(con, "DELETE FROM events")
  ev_a <- cops_notify_event("SEL_EVT", "SEL", "HIGH", "OPEN", "a", hostname = "nA")
  ev_a$first_seen <- "2026-09-07T08:00:00-0400"
  cops_notify_store_event(ev_a, con)
  ev_b <- cops_notify_event("SEL_EVT2", "SEL", "HIGH", "OPEN", "b", hostname = "nB")
  ev_b$first_seen <- "2026-09-07T12:00:00Z"
  cops_notify_store_event(ev_b, con)
  ev_c <- cops_notify_event("BMC_EVT", "BMC", "HIGH", "OPEN", "c", hostname = "nC")
  ev_c$first_seen <- "2026-09-07T14:00:00+0200"
  cops_notify_store_event(ev_c, con)
  ev_old <- cops_notify_event("SEL_OLD", "SEL", "HIGH", "LOGGED", "old", hostname = "nOld")
  ev_old$first_seen <- "2026-09-07T06:59:59-0400"
  cops_notify_store_event(ev_old, con)
  ev_resolved <- cops_notify_event("SEL_RESOLVED", "SEL", "HIGH", "RECOVERED", "resolved", hostname = "nResolved")
  ev_resolved$first_seen <- "2026-09-07T10:00:00Z"
  ev_resolved$resolved_at <- "2026-09-07T08:00:00-0400"
  cops_notify_store_event(ev_resolved, con)
  window_start <- as.POSIXct("2026-09-07 11:00:00", tz = "UTC")
  window_end <- as.POSIXct("2026-09-07 13:00:00", tz = "UTC")
  got <- cops_notify_feed_events(con, "hardware_alerts", window_start, window_end)
  recovered <- cops_notify_feed_events(con, "recovery_alerts", window_start, window_end)
  stopifnot(identical(sort(got$hostname), c("nA", "nB", "nC")),
    identical(recovered$hostname, "nResolved"),
    nrow(cops_notify_feed_events(con, "sel_alerts", window_start, window_end)) == 0L)
  cat("OK\n")

  cat("queue priority policy: ")
  DBI::dbExecute(con, "DELETE FROM outbox")
  DBI::dbExecute(con, "DELETE FROM events")
  COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour <<- 1
  COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient <<- 2
  # Hourly cap saturated by a SENT row in the same lane.
  cops_notify_queue("ops@example.edu", "critical_alert", "warmup", "b",
    dedupe_key = "warmup", con = con)
  DBI::dbExecute(con, "UPDATE outbox SET status='SENT', sent_at=? WHERE dedupe_key='warmup'",
    params = list(cops_notify_timestamp()))
  # WARNING at the same template hits the hourly cap; CRITICAL bypasses it.
  warn_id <- cops_notify_queue("ops@example.edu", "critical_alert", "warn", "b",
    dedupe_key = "w1", con = con)
  stopifnot(DBI::dbGetQuery(con,
    "SELECT status FROM outbox WHERE message_id=?", params = list(warn_id))$status == "SUPPRESSED")
  crit_id <- cops_notify_queue("ops@example.edu", "critical_alert", "crit", "b",
    dedupe_key = "c1", priority = TRUE, con = con)
  stopifnot(DBI::dbGetQuery(con,
    "SELECT status FROM outbox WHERE message_id=?", params = list(crit_id))$status == "PENDING")
  # Even priority is bounded by twice the pending cap (pending rows now: 1).
  DBI::dbExecute(con, "DELETE FROM outbox WHERE message_id=?", params = list(warn_id))
  DBI::dbExecute(con, "UPDATE outbox SET status='SENT', sent_at=? WHERE message_id=?",
    params = list(cops_notify_timestamp(Sys.time() - 7200), crit_id))
  for (i in 1:4) {
    cops_notify_queue("ops@example.edu", "critical_alert", paste("fill", i), "b",
      dedupe_key = paste0("fill", i), priority = TRUE, con = con)
  }
  n_pending <- DBI::dbGetQuery(con,
    "SELECT count(*) n FROM outbox WHERE status='PENDING'")$n
  stopifnot(n_pending <= 4L)
  blocked <- cops_notify_queue("ops@example.edu", "critical_alert", "over", "b",
    dedupe_key = "over", priority = TRUE, con = con)
  row <- DBI::dbGetQuery(con,
    "SELECT status, error_summary FROM outbox WHERE message_id=?", params = list(blocked))
  stopifnot(row$status == "SUPPRESSED",
    identical(row$error_summary, "recipient hourly safety cap (priority bypass unavailable)"))
  COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour <<-
    COPS_NOTIFICATION_DEFAULTS$delivery$max_per_recipient_per_hour
  COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient <<-
    COPS_NOTIFICATION_DEFAULTS$delivery$max_pending_per_recipient
  cat("OK\n")
}
main()
cat("notification slurm/time/render/queue tests: OK\n")

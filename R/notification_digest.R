# R/notification_digest.R — incident summaries and durable report scheduling

# Summaries count incident identities, not email batches or repeat notices.
# Legacy rules keep their identity in the transition ledger; new rules also
# have an explicit incident record. Test transitions are excluded throughout.
cops_notify_report_events <- function(con) {
  events <- DBI::dbGetQuery(con,
    "SELECT event_id AS incident_id, category, severity, status, first_seen, resolved_at
     FROM events")
  incidents <- DBI::dbGetQuery(con,
    "SELECT i.incident_id, CASE WHEN i.condition_type='service_availability'
        THEN 'SERVICE' ELSE 'RULE' END AS category, r.severity,
       CASE WHEN i.state='RESOLVED' THEN 'RECOVERED'
            WHEN i.state='SUPPRESSED' THEN 'SUPPRESSED' ELSE 'OPEN' END AS status,
       i.opened_at AS first_seen, i.resolved_at
     FROM notification_incidents i JOIN notification_rules r ON r.rule_id=i.rule_id")
  legacy <- DBI::dbGetQuery(con,
    "SELECT t.incident_id, 'RULE' AS category, r.severity,
       CASE WHEN max(CASE WHEN t.transition='RECOVERED' THEN 1 ELSE 0 END)=1
         THEN 'RECOVERED' ELSE 'OPEN' END AS status,
       min(t.observed_at) AS first_seen,
       max(CASE WHEN t.transition='RECOVERED' THEN t.observed_at END) AS resolved_at
     FROM notification_rule_transitions t
       JOIN notification_rules r ON r.rule_id=t.rule_id
     WHERE t.test_mode=0 AND t.incident_id IS NOT NULL AND t.incident_id!=''
       AND NOT EXISTS (SELECT 1 FROM notification_incidents i WHERE i.incident_id=t.incident_id)
     GROUP BY t.incident_id, r.severity")
  rbind(events, incidents, legacy)
}

cops_notify_report_activity <- function(con, start, now = Sys.time()) {
  events <- cops_notify_report_events(con)
  parsed <- function(values) vapply(values, function(value) {
    as.numeric(cops_notify_parse_time(value))
  }, numeric(1))
  opened <- parsed(events$first_seen)
  resolved <- parsed(events$resolved_at)
  visible <- !is.na(opened) & opened <= as.numeric(now)
  list(events = events,
    opened = visible & opened >= as.numeric(start),
    open = visible & events$status %in% c("OPEN", "ACKNOWLEDGED") &
      !events$category %in% c("MAINT", "POWER", "AUDIT"),
    recovered = !is.na(resolved) & resolved >= as.numeric(start) & resolved <= as.numeric(now))
}

cops_notify_report_recipients <- function(report_type) {
  groups <- if (identical(report_type, "weekly_report")) "weekly_reports" else c("operators", "administrators")
  for (name in groups) {
    group <- cops_notify_group(name)
    if (!isTRUE(group$enabled)) next
    recipients <- unique(tolower(trimws(as.character(unlist(group$recipients)))))
    recipients <- recipients[!is.na(recipients) & nzchar(recipients)]
    if (length(recipients)) return(recipients)
  }
  # Empty or disabled routing is intentional; never bypass it with an admin
  # address that the operator did not configure for the report.
  character()
}

cops_notify_report_queue <- function(report_type, date, subject, body, con,
                                     now = Sys.time(), dispatch = TRUE) {
  if (!cops_notify_enabled()) return(character())
  recipients <- cops_notify_report_recipients(report_type)
  if (!length(recipients)) return(character())
  run_id <- paste(report_type, date, sep = ":")
  # SAVEPOINT composes with the evaluator's existing transaction while keeping
  # the once-per-period claim and all outbox inserts atomic for direct callers.
  DBI::dbExecute(con, "SAVEPOINT cops_report_queue")
  completed <- FALSE
  on.exit(if (!completed) {
    try(DBI::dbExecute(con, "ROLLBACK TO SAVEPOINT cops_report_queue"), silent = TRUE)
    try(DBI::dbExecute(con, "RELEASE SAVEPOINT cops_report_queue"), silent = TRUE)
  }, add = TRUE)
  claimed <- DBI::dbExecute(con,
    "INSERT OR IGNORE INTO report_runs(run_id,report_type,generated_at,sent_to,status)
     VALUES (?,?,?,?, 'QUEUED')", params = list(run_id, report_type,
       format(now, "%Y-%m-%dT%H:%M:%S%z"), paste(recipients, collapse = ",")))
  ids <- character()
  if (claimed == 1L) {
    ids <- vapply(recipients, function(recipient) {
      content <- paste0("<h1 style='font-size:24px'>", cops_escape_html(subject), "</h1>",
        "<div style='white-space:pre-wrap;line-height:1.7'>", cops_escape_html(body), "</div>")
      html <- cops_email_html_wrap(content, max_width = 680L, preheader = subject)
      cops_notify_queue(recipient, report_type, subject, body, body_html = html,
        dedupe_key = paste(run_id, recipient, sep = "|"), con = con)
    }, "")
  }
  DBI::dbExecute(con, "RELEASE SAVEPOINT cops_report_queue")
  completed <- TRUE
  if (isTRUE(dispatch) && length(ids)) cops_notify_process_outbox(con = con, message_ids = ids)
  ids
}

cops_notify_weekly_report <- function(send = FALSE, con = NULL, now = Sys.time(), dispatch = TRUE) {
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)
  day <- as.Date(format(now, "%Y-%m-%d"))
  start <- as.POSIXct(paste(day - 7L, "00:00:00"), tz = attr(now, "tzone") %||% "")
  activity <- cops_notify_report_activity(con, start, now)
  events <- activity$events
  count <- function(mask) sum(mask, na.rm = TRUE)
  weekly <- list(week_start = as.character(day - 7L), week_end = as.character(day),
    total_managed = NA_integer_, online = NA_integer_,
    critical = count(activity$open & events$severity == "CRITICAL"),
    high = count(activity$open & events$severity == "HIGH"),
    warning = count(activity$open & events$severity == "WARNING"),
    recovered = count(activity$recovered),
    ssh_failures = count(activity$opened & events$category == "SSH"),
    bmc_failures = count(activity$opened & events$category == "BMC"),
    slurm_changes = count(activity$opened & events$category == "SLURM"),
    sel_critical = count(activity$opened & events$category == "SEL" & events$severity == "CRITICAL"),
    top_recommendations = "Review unresolved Critical and High incidents.")
  if (isTRUE(send)) {
    body <- paste("COPS Weekly Data Center Operations Report",
      paste0("Period: ", weekly$week_start, " through ", format(now, "%Y-%m-%d %H:%M %Z")), "",
      paste0("Critical open alerts: ", weekly$critical),
      paste0("High open alerts: ", weekly$high),
      paste0("Warnings open: ", weekly$warning),
      paste0("Recovered incidents in period: ", weekly$recovered),
      paste0("New SSH failures: ", weekly$ssh_failures),
      paste0("New BMC failures: ", weekly$bmc_failures),
      paste0("New Slurm incidents: ", weekly$slurm_changes),
      paste0("New Critical SEL incidents: ", weekly$sel_critical), "",
      "Open counts include incidents that began before this reporting period.",
      "COPS Cluster Operations", sep = "\n")
    tag <- cops_notify_dev_tag()
    subject <- paste0(tag, if (nzchar(tag)) " " else "",
      "[COPS] Weekly Operations Report - ", weekly$week_start, " to ", weekly$week_end)
    weekly$message_ids <- cops_notify_report_queue("weekly_report", weekly$week_end,
      subject, body, con, now, dispatch)
  }
  invisible(weekly)
}

cops_notify_daily_digest <- function(send = FALSE, con = NULL, now = Sys.time(), dispatch = TRUE) {
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)
  today <- format(now, "%Y-%m-%d")
  start <- now - 24 * 60 * 60
  activity <- cops_notify_report_activity(con, start, now)
  events <- activity$events
  count <- function(mask) sum(mask, na.rm = TRUE)
  digest <- list(date = today,
    new_critical = count(activity$opened & events$severity == "CRITICAL"),
    new_high = count(activity$opened & events$severity == "HIGH"),
    new_warning = count(activity$opened & events$severity == "WARNING"),
    open_critical = count(activity$open & events$severity == "CRITICAL"),
    open_high = count(activity$open & events$severity == "HIGH"),
    open_warning = count(activity$open & events$severity == "WARNING"),
    recovered = count(activity$recovered))
  if (isTRUE(send)) {
    body <- paste("COPS Daily Operations Summary", paste0("Date: ", digest$date), "",
      paste0("New Critical/High in the past 24 hours: ", digest$new_critical + digest$new_high),
      paste0("New warnings in the past 24 hours: ", digest$new_warning),
      paste0("Unresolved Critical: ", digest$open_critical),
      paste0("Unresolved High: ", digest$open_high),
      paste0("Unresolved warnings: ", digest$open_warning),
      paste0("Recovered in the past 24 hours: ", digest$recovered), "",
      "Open counts include incidents that began before today.",
      "COPS Cluster Operations", sep = "\n")
    tag <- cops_notify_dev_tag()
    subject <- paste0(tag, if (nzchar(tag)) " " else "", "[COPS] Daily Operations Summary - ", today)
    digest$message_ids <- cops_notify_report_queue("daily_digest", today,
      subject, body, con, now, dispatch)
  }
  invisible(digest)
}

# Called by the worker after evaluation. Due checks use the worker's local
# timezone; the durable run identity makes timer retries and restarts harmless.
cops_notify_schedule_reports <- function(con = NULL, now = Sys.time()) {
  if (!cops_notify_enabled()) return(invisible(list()))
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)
  local <- as.POSIXlt(now)
  results <- list()
  for (type in c("daily_digest", "weekly_report")) {
    config <- COPS_NOTIFICATION_CFG$rules[[type]]
    if (!isTRUE(config$enabled)) next
    hour <- suppressWarnings(as.integer(config$hour %||% 0L))
    minute <- suppressWarnings(as.integer(config$minute %||% 0L))
    if (length(hour) != 1L || is.na(hour) || hour < 0L || hour > 23L ||
        length(minute) != 1L || is.na(minute) || minute < 0L || minute > 59L) next
    if (local$hour * 60L + local$min < hour * 60L + minute) next
    if (type == "weekly_report") {
      dow <- suppressWarnings(as.integer(config$dow %||% 1L))
      if (length(dow) != 1L || is.na(dow) || dow < 0L || dow > 6L || dow != local$wday) next
    }
    run_id <- paste(type, format(now, "%Y-%m-%d"), sep = ":")
    if (nrow(DBI::dbGetQuery(con, "SELECT run_id FROM report_runs WHERE run_id=?",
                          params = list(run_id)))) next
    results[[type]] <- if (type == "weekly_report") {
      cops_notify_weekly_report(TRUE, con, now, dispatch = FALSE)
    } else cops_notify_daily_digest(TRUE, con, now, dispatch = FALSE)
  }
  invisible(results)
}

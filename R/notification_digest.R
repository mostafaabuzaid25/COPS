# R/notification_digest.R — incident summaries and durable report scheduling

# Summaries count incident identities, not email batches or repeat notices.
# Legacy rules keep their identity in the transition ledger; new rules also
# have an explicit incident record. Test transitions are excluded throughout.
cops_notify_report_events <- function(con) {
  events <- DBI::dbGetQuery(con,
    "SELECT event_id AS incident_id, category, severity, status, first_seen, resolved_at,
            hostname, summary
     FROM events")
  incidents <- DBI::dbGetQuery(con,
    "SELECT i.incident_id, CASE WHEN i.condition_type='service_availability'
        THEN 'SERVICE' ELSE 'RULE' END AS category, r.severity,
       CASE WHEN i.state='RESOLVED' THEN 'RECOVERED'
            WHEN i.state='SUPPRESSED' THEN 'SUPPRESSED' ELSE 'OPEN' END AS status,
       i.opened_at AS first_seen, i.resolved_at,
       NULL AS hostname, NULL AS summary
     FROM notification_incidents i JOIN notification_rules r ON r.rule_id=i.rule_id")
  legacy <- DBI::dbGetQuery(con,
    "SELECT t.incident_id, 'RULE' AS category, r.severity,
       CASE WHEN max(CASE WHEN t.transition='RECOVERED' THEN 1 ELSE 0 END)=1
         THEN 'RECOVERED' ELSE 'OPEN' END AS status,
       min(t.observed_at) AS first_seen,
       max(CASE WHEN t.transition='RECOVERED' THEN t.observed_at END) AS resolved_at,
       NULL AS hostname, NULL AS summary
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
  # Interval-driven feed digests route exactly like their live counterparts.
  if (!report_type %in% c("daily_digest", "weekly_report") &&
      report_type %in% names(COPS_NOTIFICATION_CFG$rules)) {
    return(cops_notify_recipient_groups(NULL, report_type))
  }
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

# Fleet health counts for digests, read defensively from the live merged
# snapshot so a missing cache degrades to "—" rather than a failed report.
cops_notify_digest_node_counts <- function() {
  snap <- tryCatch(
    if (exists("cops_cache_read_live", mode = "function")) cops_cache_read_live() else NULL,
    error = function(e) NULL)
  nodes <- if (is.list(snap) && length(snap$nodes)) snap$nodes else list()
  total <- length(nodes)
  if (!total) return(list(total = "—", healthy = "—", down = "—"))
  healthy <- sum(vapply(nodes, function(n) {
    identical(toupper(as.character(n$health$state %||% "")), "HEALTHY")
  }, logical(1)))
  list(total = total, healthy = healthy, down = total - healthy)
}

# Open incidents and newly observed SEL evidence with populated summaries,
# most severe first — the "Notable events" section of digest templates.
# SEL records are immutable log entries, not evidence of an ongoing fault;
# include them in the reporting window without inflating open-incident counts.
# Returns a data.frame (severity/node/event) for the color-coded table;
# cops_notify_digest_notable_text() renders the same rows for text mail.
cops_notify_digest_notable <- function(activity, limit = 5L) {
  events <- activity$events
  recent_sel <- activity$opened & events$category == "SEL" & events$status == "LOGGED"
  ok <- (activity$open | recent_sel) & !is.na(events$summary) & nzchar(events$summary)
  idx <- which(ok)
  if (!length(idx))
    return(data.frame(severity = character(0), node = character(0),
                      event = character(0), stringsAsFactors = FALSE))
  sev <- c(CRITICAL = 1L, HIGH = 2L, WARNING = 3L, INFO = 4L)
  rank <- sev[toupper(as.character(events$severity[idx]))]
  rank[is.na(rank)] <- 5L
  idx <- idx[order(rank, events$first_seen[idx],
                  decreasing = c(FALSE, TRUE), method = "radix")]
  idx <- utils::head(idx, limit)
  hosts <- as.character(events$hostname[idx])
  hosts[is.na(hosts) | !nzchar(hosts)] <- "fleet"
  data.frame(severity = toupper(as.character(events$severity[idx])),
             node = hosts,
             event = as.character(events$summary[idx]),
             stringsAsFactors = FALSE)
}

cops_notify_digest_notable_text <- function(events_df) {
  if (is.null(events_df) || !nrow(events_df)) return("No open incidents.")
  paste(vapply(seq_len(nrow(events_df)), function(i) {
    paste0("- [", events_df$severity[i], "] ", events_df$node[i],
           " — ", events_df$event[i])
  }, character(1)), collapse = "\n")
}

cops_notify_report_queue <- function(report_type, date, subject, body, con,
                                     now = Sys.time(), dispatch = TRUE,
                                     body_html = NULL) {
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
       cops_notify_timestamp(now), paste(recipients, collapse = ",")))
  ids <- character()
  if (claimed == 1L) {
    ids <- vapply(recipients, function(recipient) {
      cops_notify_queue(recipient, report_type, subject, body,
        body_html = if (nzchar(cops_or_dash(body_html, ""))) body_html else NULL,
        dedupe_key = paste(run_id, recipient, sep = "|"), con = con)
    }, "")
  }
  DBI::dbExecute(con, "RELEASE SAVEPOINT cops_report_queue")
  completed <- TRUE
  if (isTRUE(dispatch) && length(ids)) cops_notify_process_outbox(con = con, message_ids = ids)
  ids
}

cops_notify_weekly_report <- function(send = FALSE, con = NULL, now = Sys.time(), dispatch = TRUE,
                                      run_label = NULL) {
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)
  day <- as.Date(format(now, "%Y-%m-%d", tz = cops_notify_display_tz()))
  start <- as.POSIXct(paste(day - 7L, "00:00:00"), tz = cops_notify_display_tz())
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
    nodes <- cops_notify_digest_node_counts()
    notable <- cops_notify_digest_notable(activity)
    weekly_summary <- paste0(
      "Opened this week: ", count(activity$opened),
      " · Recovered: ", weekly$recovered, "\n",
      "Still open: ", weekly$critical, " critical / ",
      weekly$high, " high / ", weekly$warning, " warnings\n",
      cops_notify_digest_notable_text(notable))
    clusters_summary <- paste(
      paste0("New SSH failures: ", weekly$ssh_failures),
      paste0("New BMC failures: ", weekly$bmc_failures),
      paste0("New Slurm incidents: ", weekly$slurm_changes),
      paste0("New critical SEL events: ", weekly$sel_critical),
      sep = "\n")
    data <- list(week_start = weekly$week_start, week_end = weekly$week_end,
      nodes_total = nodes$total, nodes_healthy = nodes$healthy,
      nodes_down = nodes$down,
      alerts_opened = count(activity$opened),
      alerts_resolved = weekly$recovered,
      open_critical = weekly$critical, open_high = weekly$high,
      open_warning = weekly$warning,
      weekly_summary = weekly_summary, clusters_summary = clusters_summary)
    rendered <- tryCatch(
      cops_notification_render("weekly_digest", data, html = TRUE),
      error = function(e) NULL)
    tag <- cops_notify_dev_tag()
    subject <- if (!is.null(rendered)) rendered$subject else
      paste0("[COPS] Weekly Operations Report - ", weekly$week_start, " to ", weekly$week_end)
    subject <- paste0(tag, if (nzchar(tag)) " " else "", subject)
    body <- if (!is.null(rendered)) rendered$text else paste(
      "COPS Weekly Data Center Operations Report",
      paste0("Period: ", weekly$week_start, " through ", cops_notify_fmt(now, "datetime")), "",
      paste0("Critical open alerts: ", weekly$critical),
      paste0("High open alerts: ", weekly$high),
      paste0("Warnings open: ", weekly$warning),
      paste0("Recovered incidents in period: ", weekly$recovered),
      clusters_summary, "",
      "Open counts include incidents that began before this reporting period.",
      "COPS Cluster Operations", sep = "\n")
    weekly$message_ids <- cops_notify_report_queue("weekly_report", run_label %||% weekly$week_end,
      subject, body, con, now, dispatch, body_html = rendered$html)
  }
  invisible(weekly)
}

cops_notify_daily_digest <- function(send = FALSE, con = NULL, now = Sys.time(), dispatch = TRUE,
                                     run_label = NULL) {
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
    nodes <- cops_notify_digest_node_counts()
    notable <- cops_notify_digest_notable(activity)
    daily_summary <- cops_notify_digest_notable_text(notable)
    data <- list(date = today,
      notable_events = notable,
      generated_at = cops_notify_timestamp(now),
      nodes_total = nodes$total, nodes_healthy = nodes$healthy,
      nodes_down = nodes$down,
      alerts_count = count(activity$open),
      alerts_resolved = digest$recovered,
      new_critical = digest$new_critical, new_high = digest$new_high,
      new_warning = digest$new_warning,
      open_critical = digest$open_critical, open_high = digest$open_high,
      open_warning = digest$open_warning,
      daily_summary = daily_summary)
    rendered <- tryCatch(
      cops_notification_render("daily_digest", data, html = TRUE),
      error = function(e) NULL)
    tag <- cops_notify_dev_tag()
    subject <- if (!is.null(rendered)) rendered$subject else
      paste0("[COPS] Daily Operations Summary - ", today)
    subject <- paste0(tag, if (nzchar(tag)) " " else "", subject)
    body <- if (!is.null(rendered)) rendered$text else paste(
      "COPS Daily Operations Summary", paste0("Date: ", digest$date), "",
      daily_summary, "",
      "Open counts include incidents that began before today.",
      "COPS Cluster Operations", sep = "\n")
    digest$message_ids <- cops_notify_report_queue("daily_digest", run_label %||% today,
      subject, body, con, now, dispatch, body_html = rendered$html)
  }
  invisible(digest)
}

# Events belonging to a feed inside a digest window. Recovery digests use the
# incident's resolved_at; every other feed uses first_seen — matching the
# moment the event would have dispatched had it been immediate.
cops_notify_feed_events <- function(con, feed, window_start, now = Sys.time()) {
  # Stored stamps may be "Z" (new) or legacy %z offsets; lexical ordering
  # cannot compare offsets across representations, so the SQL pre-filter
  # backs the window out by a day (max plausible zone skew) and uses the
  # lexically-smaller of the two written forms.  The R filter below does
  # the exact instant comparison.
  raw <- window_start - 86400
  bound <- min(cops_notify_timestamp(raw),
               format(raw, "%Y-%m-%dT%H:%M:%S%z", tz = "UTC"))
  rows <- DBI::dbGetQuery(con,
    "SELECT event_id, event_type, category, severity, status, hostname,
            summary, current_value, first_seen, resolved_at
       FROM events WHERE first_seen >= ? OR resolved_at >= ?",
    params = list(bound, bound))
  if (!nrow(rows)) return(rows[0, , drop = FALSE])
  keep <- vapply(seq_len(nrow(rows)), function(i) {
    ev <- list(status = rows$status[i], event_type = rows$event_type[i],
               category = rows$category[i], severity = rows$severity[i])
    if (!identical(cops_notify_feed_for_event(ev), feed)) return(FALSE)
    stamp <- cops_notify_parse_time(
      if (identical(feed, "recovery_alerts")) rows$resolved_at[i] else rows$first_seen[i])
    !is.na(stamp) && stamp >= window_start && stamp <= now
  }, logical(1))
  rows[keep, , drop = FALSE]
}

cops_notify_feed_digest <- function(feed, con, now = Sys.time(),
                                    window_start, dispatch = TRUE) {
  query_start <- window_start
  sel_cutoff <- NA_real_
  if (identical(feed, "hardware_alerts")) {
    # Legacy hardware and SEL feeds can have different reporting windows.
    # Keep each source's coverage until the first combined report, then use
    # the combined report's durable claim. Old reports/outbox stay untouched.
    legacy <- DBI::dbGetQuery(con,
      "SELECT generated_at FROM report_runs WHERE report_type = 'sel_alerts'
       OR (report_type = 'hardware_alerts' AND run_id LIKE 'hardware_alerts:sel-merged:%')")
    stamps <- vapply(legacy$generated_at, function(value)
      as.numeric(cops_notify_parse_time(value)), numeric(1))
    stamps <- stamps[is.finite(stamps) & stamps <= as.numeric(now)]
    if (length(stamps)) {
      sel_cutoff <- max(stamps)
      query_start <- min(window_start, as.POSIXct(sel_cutoff, origin = "1970-01-01", tz = "UTC"))
    }
  }
  events <- cops_notify_feed_events(con, feed, query_start, now)
  if (nrow(events) && is.finite(sel_cutoff)) {
    observed <- vapply(events$first_seen, function(value)
      as.numeric(cops_notify_parse_time(value)), numeric(1))
    keep <- ifelse(events$category == "SEL", observed > sel_cutoff,
                   observed >= as.numeric(window_start))
    events <- events[keep, , drop = FALSE]
  }
  if (!nrow(events)) return(invisible(character()))
  rendered <- cops_email_render(
    cops_email_build_digest(events, feed, query_start, now))
  tag <- cops_notify_dev_tag()
  subject <- paste0(tag, if (nzchar(tag)) " " else "", rendered$subject)
  label <- paste0(if (identical(feed, "hardware_alerts")) "sel-merged:" else "",
                  format(now, "%Y%m%d%H%M"))
  cops_notify_report_queue(feed, label, subject,
                           rendered$text, con, now, dispatch,
                           body_html = rendered$html)
}

# Called by the worker after evaluation. Due checks use the worker's local
# timezone; the durable run identity makes timer retries and restarts harmless.
cops_notify_schedule_reports <- function(con = NULL, now = Sys.time()) {
  if (!cops_notify_enabled()) return(invisible(list()))
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)
  # Due checks and run labels use the configured display zone, not the
  # worker's local zone — report identity must be stable across hosts.
  display_tz <- cops_notify_display_tz()
  local <- as.POSIXlt(now, tz = display_tz)
  results <- list()
  last_run <- function(type) {
    rows <- DBI::dbGetQuery(con,
      "SELECT generated_at FROM report_runs WHERE report_type = ?",
      params = list(type))
    stamps <- vapply(rows$generated_at, function(value)
      as.numeric(cops_notify_parse_time(value)), numeric(1))
    stamps <- stamps[is.finite(stamps)]
    as.POSIXct(if (length(stamps)) max(stamps) else NA_real_,
               origin = "1970-01-01", tz = "UTC")
  }
  for (name in names(COPS_NOTIFICATION_CFG$rules)) {
    config <- COPS_NOTIFICATION_CFG$rules[[name]]
    if (!isTRUE(config$enabled)) next
    interval <- cops_notify_rule_interval_s(config)
    if (interval > 0) {
      # Repetition cadence: due once the previous run is at least one interval
      # old. The first run covers only the last interval — never full history.
      last <- last_run(name)
      if (!is.na(last) && as.numeric(difftime(now, last, units = "secs")) < interval) next
      window_start <- if (is.na(last)) now - interval else last
      label <- format(now, "%Y%m%d%H%M", tz = display_tz)
      res <- if (name == "weekly_report") {
        cops_notify_weekly_report(TRUE, con, now, dispatch = FALSE, run_label = label)
      } else if (name == "daily_digest") {
        cops_notify_daily_digest(TRUE, con, now, dispatch = FALSE, run_label = label)
      } else {
        cops_notify_feed_digest(name, con, now, window_start, dispatch = FALSE)
      }
      # An empty feed digest is not a report — don't count it as a run.
      if (length(unlist(res)) > 0) results[[name]] <- res
      next
    }
    if (!name %in% c("daily_digest", "weekly_report")) next
    hour <- suppressWarnings(as.integer(config$hour %||% 0L))
    minute <- suppressWarnings(as.integer(config$minute %||% 0L))
    if (length(hour) != 1L || is.na(hour) || hour < 0L || hour > 23L ||
        length(minute) != 1L || is.na(minute) || minute < 0L || minute > 59L) next
    if (local$hour * 60L + local$min < hour * 60L + minute) next
    if (name == "weekly_report") {
      dow <- suppressWarnings(as.integer(config$dow %||% 1L))
      if (length(dow) != 1L || is.na(dow) || dow < 0L || dow > 6L || dow != local$wday) next
    }
    run_id <- paste(name, format(now, "%Y-%m-%d", tz = display_tz), sep = ":")
    if (nrow(DBI::dbGetQuery(con, "SELECT run_id FROM report_runs WHERE run_id=?",
                          params = list(run_id)))) next
    results[[name]] <- if (name == "weekly_report") {
      cops_notify_weekly_report(TRUE, con, now, dispatch = FALSE)
    } else cops_notify_daily_digest(TRUE, con, now, dispatch = FALSE)
  }
  invisible(results)
}

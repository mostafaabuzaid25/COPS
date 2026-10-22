# R/notification_events.R — normalized event creation and fingerprinting

# Keep the historical encoding so existing event identities continue to match
# after upgrades. Creation and recovery must call the same hashing function.
cops_notify_event_fingerprint <- function(category, event_type, hostname = NULL,
                                          component = NULL) {
  value <- paste(c(category, event_type, tolower(hostname), tolower(component)), collapse = "::")
  digest::digest(value, "sha1", serialize = FALSE)
}

cops_notify_event <- function(event_type, category, severity, status,
                              summary, details = NULL, hostname = NULL,
                              cluster = NULL, rack = NULL, component = NULL,
                              source = NULL, previous_value = NULL,
                              current_value = NULL, recommendation = NULL,
                              snapshot_timestamp = NULL, metadata = NULL) {
  if (is.null(severity) || !severity %in% c("INFO","WARNING","HIGH","CRITICAL")) severity <- "INFO"
  # LOGGED is an activity record: stored, digestible, never an incident.
  if (is.null(status) || !status %in% c("OPEN","ACKNOWLEDGED","RECOVERED","SUPPRESSED","LOGGED")) status <- "OPEN"
  if (is.null(summary)) summary <- ""
  if (is.null(details)) details <- ""

  fingerprint <- cops_notify_event_fingerprint(category, event_type, hostname, component)

  list(
    event_id = NULL,
    event_type = event_type,
    category = category,
    severity = severity,
    status = status,
    hostname = hostname,
    cluster = cluster,
    rack = rack,
    component = component,
    source = source,
    summary = summary,
    details = details,
    first_seen = NULL,
    last_seen = NULL,
    resolved_at = NULL,
    previous_value = previous_value,
    current_value = current_value,
    recommendation = recommendation,
    fingerprint = fingerprint,
    occurrence_count = 1,
    snapshot_timestamp = snapshot_timestamp,
    metadata = metadata %||% list()
  )
}

cops_notify_event_recovery <- function(fingerprint, summary, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- cops_notify_timestamp()
  ev <- DBI::dbGetQuery(con,
    "SELECT * FROM events WHERE fingerprint = ? AND status IN ('OPEN','ACKNOWLEDGED') ORDER BY last_seen DESC, rowid DESC LIMIT 1",
    params = list(fingerprint))
  if (nrow(ev) == 0) return(NULL)

  # The recovery reads the incident's recorded condition so a maintenance
  # drain closing does not mail the same generic wording as a DOWN node.
  old_meta <- ev$metadata[1]
  if (!is.list(old_meta)) {
    old_meta <- tryCatch(
      jsonlite::fromJSON(cops_or_dash(old_meta, ""), simplifyVector = FALSE),
      error = function(e) NULL)
  }
  condition <- cops_or_dash(old_meta$condition, "")

  opened <- cops_notify_parse_time(ev$first_seen[1])
  resolved <- cops_notify_parse_time(now)
  duration_secs <- if (!is.na(opened) && !is.na(resolved))
    as.numeric(difftime(resolved, opened, units = "secs")) else NA_real_

  list(
    event_id = ev$event_id[1],
    event_type = "RECOVERY",
    category = ev$category[1],
    severity = "INFO",
    status = "RECOVERED",
    hostname = ev$hostname[1],
    cluster = ev$cluster[1],
    rack = ev$rack[1],
    component = ev$component[1],
    source = ev$source[1],
    summary = summary,
    details = if (nzchar(condition)) {
      sprintf("Condition cleared (%s). Original: %s", condition, ev$summary[1])
    } else {
      paste("Condition cleared. Original:", ev$summary[1])
    },
    original_summary = ev$summary[1],
    duration = cops_notify_duration_text(duration_secs),
    first_seen = ev$first_seen[1],
    last_seen = ev$last_seen[1],
    resolved_at = now,
    previous_value = ev$current_value[1],
    current_value = NULL,
    recommendation = if (identical(condition, "maintenance")) {
      "Maintenance drain cleared; node returned to service."
    } else "No action required.",
    fingerprint = fingerprint,
    occurrence_count = ev$occurrence_count[1],
    snapshot_timestamp = now,
    metadata = list()
  )
}

#' Human-readable incident duration ("2d 4h", "3h 12m", "45m") — empty when
#' the interval is unknown or malformed.
cops_notify_duration_text <- function(secs) {
  s <- suppressWarnings(as.numeric(secs)[1])
  if (!is.finite(s) || s < 0) return("")
  d <- floor(s / 86400)
  h <- floor((s %% 86400) / 3600)
  m <- floor((s %% 3600) / 60)
  if (d > 0) sprintf("%dd %dh", d, h)
  else if (h > 0) sprintf("%dh %dm", h, m)
  else if (m > 0) sprintf("%dm", m)
  else sprintf("%ds", floor(s))
}

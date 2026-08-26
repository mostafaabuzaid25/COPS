# R/notification_digest.R — daily digest and weekly report

cops_notify_weekly_report <- function(send = FALSE) {
  cops_notify_init_db()
  con <- cops_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)

  # Load last 7 days of event activity.
  since <- as.character(Sys.Date() - 7)
  events <- DBI::dbGetQuery(con,
    "SELECT * FROM events WHERE first_seen >= ? ORDER BY first_seen DESC",
    params = list(since))

  weekly <- list(
    week_start = as.character(Sys.Date() - 7),
    week_end = as.character(Sys.Date()),
    total_managed = 0,
    online = 0,
    critical = sum(events$severity == "CRITICAL" & events$status != "RECOVERED"),
    high = sum(events$severity == "HIGH" & events$status != "RECOVERED"),
    warning = sum(events$severity == "WARNING" & events$status != "RECOVERED"),
    recovered = sum(events$status == "RECOVERED"),
    ssh_failures = sum(events$category == "SSH"),
    bmc_failures = sum(events$category == "BMC"),
    slurm_changes = sum(events$category == "SLURM"),
    sel_critical = sum(events$category == "SEL" & events$severity == "CRITICAL"),
    top_recommendations = c("No recommendations generated")
  )

  if (isTRUE(send)) {
    # Build a short plain-text summary.
    body <- paste(
      "COPS Weekly Data Center Operations Report",
      paste0("Week: ", weekly$week_start, " to ", weekly$week_end),
      "",
      paste0("Critical open alerts: ", weekly$critical),
      paste0("High open alerts: ", weekly$high),
      paste0("Warnings open: ", weekly$warning),
      paste0("Recovered incidents: ", weekly$recovered),
      paste0("SSH failures: ", weekly$ssh_failures),
      paste0("BMC failures: ", weekly$bmc_failures),
      paste0("Slurm state changes: ", weekly$slurm_changes),
      paste0("Critical SEL events: ", weekly$sel_critical),
      "",
      "Items requiring attention: review Critical and High open events.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )

    recipients <- cops_notify_group("weekly_reports")$recipients
    if (length(recipients) == 0) recipients <- c(cops_site()$admin_email)
    dev_tag <- cops_notify_dev_tag()
    subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "",
                      "[COPS] Weekly Data Center Operations Report — ",
                      weekly$week_start, " to ", weekly$week_end)
    for (r in recipients) {
      msg <- cops_notify_queue(r, "weekly_report", subject, body, con = con)
      cops_notify_log("queued weekly report to ", r, " msg=", msg)
    }
    cops_notify_process_outbox(con = con)
  }

  invisible(weekly)
}

cops_notify_daily_digest <- function(send = FALSE) {
  cops_notify_init_db()
  con <- cops_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)

  today <- as.character(Sys.Date())
  events <- DBI::dbGetQuery(con,
    "SELECT * FROM events WHERE date(first_seen) = ? OR date(resolved_at) = ?",
    params = list(today, today))

  digest <- list(
    date = today,
    new_critical = sum(events$severity == "CRITICAL" & as.character(as.Date(events$first_seen)) == today),
    open_critical = sum(events$severity == "CRITICAL" & events$status != "RECOVERED"),
    open_high = sum(events$severity == "HIGH" & events$status != "RECOVERED"),
    recovered = sum(events$status == "RECOVERED" & as.character(as.Date(events$resolved_at)) == today)
  )

  if (isTRUE(send)) {
    body <- paste(
      "COPS Daily Operations Summary",
      paste0("Date: ", digest$date),
      "",
      paste0("New Critical/High today: ", digest$new_critical),
      paste0("Unresolved Critical: ", digest$open_critical),
      paste0("Unresolved High: ", digest$open_high),
      paste0("Recovered today: ", digest$recovered),
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
    recipients <- cops_notify_group("operators")$recipients
    if (length(recipients) == 0) recipients <- cops_notify_group("administrators")$recipients
    if (length(recipients) == 0) recipients <- c(cops_site()$admin_email)
    dev_tag <- cops_notify_dev_tag()
    subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "",
                      "[COPS] Daily Operations Summary — ", today)
    for (r in recipients) {
      cops_notify_queue(r, "daily_digest", subject, body, con = con)
    }
    cops_notify_process_outbox(con = con)
  }

  invisible(digest)
}

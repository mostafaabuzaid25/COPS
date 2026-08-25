# R/notification_delivery.R — central notification delivery pipeline
#
# Provides one shared mail path: queue messages into the SQLite outbox,
# then process the outbox with the configured transport (sendmail/SMTP).
# All delivery is audited.

# Strip CR/LF from email addresses to prevent header injection.
ksl_sanitize_recipient <- function(x) {
  if (is.null(x) || length(x) == 0) return("")
  x <- as.character(x)
  x <- gsub("[\r\n]", "", x)
  trimws(x)
}

ksl_notify_queue_event <- function(ev, con = NULL) {
  if (is.null(ev) || !ksl_notify_enabled()) return(NULL)

  rule <- ksl_notify_rule_match(ev)
  if (is.null(rule) || length(rule$groups) == 0) return(NULL)

  # Dedup: if event is already open and not immediate, do not queue.
  existing <- ksl_notify_event_exists(ev$fingerprint, con)
  if (!is.null(existing) && isTRUE(existing$updated)) return(NULL)

  template <- ksl_notify_template_for(ev)
  if (is.null(template)) return(NULL)

  rendered <- ksl_notification_render(template, ev, html = FALSE)
  dev_tag <- ksl_notify_dev_tag()
  subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "", rendered$subject)

  msg_ids <- character(0)
  for (recipient in rule$groups) {
    recipient <- ksl_sanitize_recipient(recipient)
    if (!nzchar(recipient)) next
    msg_id <- ksl_notify_queue(recipient, template, subject, rendered$text,
                               body_html = rendered$html, event_id = ev$event_id, con = con)
    msg_ids <- c(msg_ids, msg_id)
    ksl_notify_log("queued ", ev$event_type, " to ", recipient, " msg=", msg_id)
  }
  msg_ids
}

ksl_notify_template_for <- function(ev) {
  if (ev$category == "RECOVERY" || ev$event_type == "RECOVERY") return("recovery")
  if (ev$category == "AUTH") {
    switch(ev$event_type,
      "ACCESS_APPROVED" = "access_approved",
      "ENROLLMENT_TOKEN" = "enrollment_token",
      "RESET_TOKEN"      = "reset_token",
      "ENROLLMENT_COMPLETED" = "enrollment_completed",
      "critical_alert"
    )
  } else if (ev$category == "SEL") {
    "sel_alert"
  } else if (ev$category == "SLURM") {
    "slurm_alert"
  } else {
    "critical_alert"
  }
}

ksl_notify_process_outbox <- function(limit = 50, con = NULL) {
  if (!ksl_notify_enabled()) return(NULL)

  close_con <- is.null(con)
  con <- if (is.null(con)) ksl_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  pending <- ksl_notify_outbox_pending(limit, con)
  if (nrow(pending) == 0) return(invisible(data.frame()))

  mail <- ksl_discover_mail()
  from <- ksl_notify_from()

  for (i in seq_len(nrow(pending))) {
    row <- pending[i, , drop = FALSE]
    if (identical(Sys.getenv("KSL_ENV"), "development") && !nzchar(Sys.getenv("COPS_DEV_SEND_EMAIL", ""))) {
      # Development dry-run unless explicitly enabled.
      ksl_notify_record_attempt(row$message_id, "SUPPRESSED",
        error = "Development environment: email suppressed unless COPS_DEV_SEND_EMAIL is set",
        transport = "dry-run", con = con)
      ksl_notify_update_message(row$message_id, "SUPPRESSED", error = "dry-run", transport = "dry-run", con = con)
      next
    }

    if (!isTRUE(mail$ready)) {
      ksl_notify_record_attempt(row$message_id, "FAILED",
        error = mail$reason, transport = "none", con = con)
      ksl_notify_update_message(row$message_id, "RETRY", error = mail$reason, transport = "none", con = con)
      next
    }

    transport <- mail$transport
    res <- FALSE
    err <- NULL
    if (identical(transport, "local_sendmail")) {
      res <- ksl_send_email_sendmail(row$recipient, from, row$subject, row$body_text, mail$sendmail_path)
      if (!res) err <- "sendmail returned non-zero"
    } else if (identical(transport, "local_mua")) {
      res <- ksl_send_email_mailx(row$recipient, from, row$subject, row$body_text,
                                   mail$mailx_cmd_path %||% mail$mail_cmd_path %||% mail$snail_cmd_path)
      if (!res) err <- "mail command returned non-zero"
    } else if (nzchar(Sys.getenv("COPS_SMTP_HOST", ""))) {
      res <- ksl_send_email_smtp(row$recipient, from, row$subject, row$body_text)
      if (!res) err <- "SMTP send failed"
      transport <- "smtp"
    } else {
      err <- "No usable transport"
    }

    ksl_notify_record_attempt(row$message_id, if(res) "SENT" else "FAILED",
      error = err, transport = transport, con = con)
    if (res) {
      ksl_notify_update_message(row$message_id, "SENT", transport = transport, con = con)
    } else {
      ksl_notify_update_message(row$message_id, "RETRY", error = err, transport = transport, con = con)
    }
  }

  invisible(pending)
}

ksl_send_email_mailx <- function(to, from, subject, body, mailx_path) {
  if (is.null(mailx_path) || !nzchar(mailx_path)) return(FALSE)
  tryCatch({
    res <- ksl_safe_process_run(mailx_path, c("-s", subject, "-r", from, to),
      timeout = KSL_NOTIFICATION_CFG$delivery$timeout_s, stdin = body)
    res$status == 0
  }, error = function(e) {
    FALSE
  })
}

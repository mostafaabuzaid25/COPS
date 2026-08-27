# R/notification_delivery.R — central notification delivery pipeline
#
# Provides one shared mail path: queue messages into the SQLite outbox,
# then process the outbox with the configured transport (sendmail/SMTP).
# All delivery is audited.

cops_notify_queue_event <- function(ev, con = NULL) {
  if (is.null(ev) || !cops_notify_enabled()) return(NULL)

  rule <- cops_notify_rule_match(ev)
  if (is.null(rule) || length(rule$groups) == 0) return(NULL)

  # Dedup: if event is already open and not immediate, do not queue.
  existing <- cops_notify_event_exists(ev$fingerprint, con)
  if (!is.null(existing) && isTRUE(existing$updated)) return(NULL)

  template <- cops_notify_template_for(ev)
  if (is.null(template)) return(NULL)

  rendered <- cops_notification_render(template, ev, html = FALSE)
  dev_tag <- cops_notify_dev_tag()
  subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "", rendered$subject)

  msg_ids <- character(0)
  for (recipient in rule$groups) {
    recipient <- cops_sanitize_recipient(recipient)
    if (!nzchar(recipient)) next
    msg_id <- cops_notify_queue(recipient, template, subject, rendered$text,
                               body_html = rendered$html, event_id = ev$event_id, con = con)
    msg_ids <- c(msg_ids, msg_id)
    cops_notify_log("queued ", ev$event_type, " to ", recipient, " msg=", msg_id)
  }
  msg_ids
}

cops_notify_template_for <- function(ev) {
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

cops_notify_process_outbox <- function(limit = 50, con = NULL) {
  if (!cops_notify_enabled()) {
    cops_notify_suppress_audit("OUTBOX_SUPPRESSED", reason = "notifications_disabled")
    return(NULL)
  }

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  pending <- cops_notify_outbox_pending(limit, con)
  if (nrow(pending) == 0) return(invisible(data.frame()))

  mail <- cops_discover_mail()
  from <- cops_notify_from()

  for (i in seq_len(nrow(pending))) {
    row <- pending[i, , drop = FALSE]
    if (identical(Sys.getenv("COPS_ENV"), "development") && !nzchar(Sys.getenv("COPS_DEV_SEND_EMAIL", ""))) {
      # Development dry-run unless explicitly enabled, EXCEPT for the
      # administrator "Send test mail" message so the transport can be
      # verified in the dev environment.
      if (!identical(row$template, "test_email")) {
        cops_notify_record_attempt(row$message_id, "SUPPRESSED",
          error = "Development environment: email suppressed unless COPS_DEV_SEND_EMAIL is set",
          transport = "dry-run", con = con)
        cops_notify_update_message(row$message_id, "SUPPRESSED", error = "dry-run", transport = "dry-run", con = con)
        next
      }
    }

    if (!isTRUE(mail$ready)) {
      cops_notify_record_attempt(row$message_id, "FAILED",
        error = mail$reason, transport = "none", con = con)
      cops_notify_update_message(row$message_id, "RETRY", error = mail$reason, transport = "none", con = con)
      next
    }

    # Always prefer sendmail when it is available; only fall back to
    # configured SMTP if sendmail is not present.
    transport <- mail$transport
    res <- FALSE
    err <- NULL
    html <- cops_or_dash(row$body_html, "")
    if (!is.null(mail$sendmail_path) && nzchar(mail$sendmail_path)) {
      res <- cops_send_email_sendmail(row$recipient, from, row$subject,
                                      row$body_text, mail$sendmail_path,
                                      body_html = html)
      if (!res) err <- "sendmail returned non-zero"
      transport <- "local_sendmail"
    } else if (nzchar(Sys.getenv("COPS_SMTP_HOST", ""))) {
      res <- cops_send_email_smtp(row$recipient, from, row$subject,
                                  row$body_text, body_html = html)
      if (!res) err <- "SMTP send failed"
      transport <- "smtp"
    } else {
      err <- "No usable transport"
    }

    cops_notify_record_attempt(row$message_id, if(res) "SENT" else "FAILED",
      error = err, transport = transport, con = con)
    if (res) {
      cops_notify_update_message(row$message_id, "SENT", transport = transport, con = con)
    } else {
      next_attempt <- as.integer(row$attempt_count) + 1L
      final_status <- if (next_attempt >= as.integer(COPS_NOTIFICATION_CFG$delivery$max_retries)) "FAILED" else "RETRY"
      cops_notify_update_message(row$message_id, final_status, error = err, transport = transport, con = con)
    }
  }

  invisible(pending)
}

cops_send_email_mailx <- function(to, from, subject, body, mailx_path) {
  if (is.null(mailx_path) || !nzchar(mailx_path)) return(FALSE)
  tryCatch({
    res <- cops_safe_process_run(mailx_path, c("-s", subject, "-r", from, to),
      timeout = COPS_NOTIFICATION_CFG$delivery$timeout_s, stdin = body)
    res$status == 0
  }, error = function(e) {
    FALSE
  })
}

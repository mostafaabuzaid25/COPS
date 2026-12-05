# R/notification_delivery.R — central notification delivery pipeline
#
# Provides one shared mail path: queue messages into the SQLite outbox,
# then process the outbox through the server's local sendmail interface.
# All delivery is audited.

#' Anti-flood policy per event. Recovery mail is never throttled — operators
#' must always see incidents close. Everything else shares the configured
#' open cooldown window and per-window send cap (cooldowns.open).
cops_notify_throttle_policy <- function(ev) {
  if (identical(ev$status, "RECOVERED") || identical(ev$event_type, "RECOVERY")) {
    return(list(seconds = 0, max_immediate = Inf))
  }
  cd <- COPS_NOTIFICATION_CFG$cooldowns %||% list()
  secs <- suppressWarnings(as.integer(cd$open$seconds %||% 300))[1]
  if (is.na(secs) || secs < 0) secs <- 300L
  cap <- suppressWarnings(as.integer(cd$open$max_immediate %||% 3))[1]
  if (is.na(cap) || cap < 1) cap <- 3L
  list(seconds = secs, max_immediate = cap)
}

cops_notify_queue_event <- function(ev, con = NULL) {
  if (is.null(ev) || !cops_notify_enabled() || isTRUE(ev$updated)) return(NULL)
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  # Throttle identity is the pre-uniquified fingerprint: AUDIT/MAINT/POWER
  # occurrences each get a unique stored fingerprint, but repeats of the same
  # action on the same target must share one suppression window.
  throttle_fp <- cops_or_dash(ev$fingerprint, "")

  cops_notify_with_savepoint(con, function() {
    if (!nzchar(cops_or_dash(ev$event_id, ""))) {
      # Actions are separate occurrences, even when actor/host/action match.
      # Reachability and hardware events remain deduplicated open incidents.
      if (ev$category %in% c("MAINT", "POWER", "AUDIT")) {
        ev$event_id <- paste0("EV", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
          paste0(sample(c(letters, 0:9), 12, TRUE), collapse = ""))
        ev$fingerprint <- paste(ev$fingerprint, ev$event_id, sep = ":")
      }
      ev <- cops_notify_store_event(ev, con)
      if (isTRUE(ev$updated)) return(NULL)
    }
    rule <- cops_notify_rule_match(ev, con = con)
    if (is.null(rule) || !isTRUE(rule$immediate) || length(rule$groups) == 0) return(NULL)

    # Anti-flood window: allow up to cooldowns.open.max_immediate sends per
    # throttle identity per cooldowns.open.seconds, then suppress until the
    # window expires. Stops action spam and post-recovery flap loops.
    pol <- cops_notify_throttle_policy(ev)
    sup_active <- FALSE
    sup_count <- 0L
    if (is.finite(pol$max_immediate) && pol$seconds > 0 && nzchar(throttle_fp)) {
      sup <- DBI::dbGetQuery(con,
        "SELECT until, sent_count FROM suppression WHERE fingerprint = ?",
        params = list(throttle_fp))
      if (nrow(sup) > 0) {
        until <- cops_notify_parse_time(sup$until[1])
        sup_active <- !is.na(until) && until > Sys.time()
        sup_count <- suppressWarnings(as.integer(sup$sent_count[1]))
        if (is.na(sup_count)) sup_count <- 0L
        if (sup_active && sup_count >= pol$max_immediate) {
          cops_notify_log("throttled ", ev$event_type, " (", sup_count,
                          "/", pol$max_immediate, " in window)")
          return(NULL)
        }
      }
    }

    template <- cops_notify_template_for(ev)
    if (is.null(template)) return(NULL)
    rendered <- cops_notification_render(template, ev, html = TRUE)
    dev_tag <- cops_notify_dev_tag()
    subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "", rendered$subject)
    if (isTRUE(ev$escalated)) {
      # The escalation re-mail must carry the new severity even when the
      # template subject does not print it (e.g. slurm_alert).
      subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "",
        "[", cops_or_dash(ev$severity, ""), "] ", rendered$subject)
    }
    # CRITICAL and recovery mail bypass the per-recipient hourly cap.
    recovered <- identical(ev$status, "RECOVERED") || identical(ev$event_type, "RECOVERY")
    priority <- identical(ev$severity, "CRITICAL") || recovered
    msg_ids <- character()
    for (recipient in unique(as.character(unlist(rule$groups)))) {
      if (!cops_email_valid(recipient)) next
      dedupe_key <- paste("event", ev$event_id,
        if (isTRUE(ev$escalated)) ev$severity else NULL,
        template, tolower(recipient), sep = "|")
      msg_id <- cops_notify_queue(recipient, template, subject, rendered$text,
        body_html = rendered$html, event_id = ev$event_id,
        dedupe_key = dedupe_key, priority = priority, con = con)
      msg_ids <- c(msg_ids, msg_id)
      cops_notify_log("queued ", ev$event_type, " to ", recipient, " msg=", msg_id)
    }
    if (length(msg_ids) && is.finite(pol$max_immediate) && pol$seconds > 0 &&
        nzchar(throttle_fp)) {
      until_txt <- cops_notify_timestamp(Sys.time() + pol$seconds)
      if (sup_active) {
        DBI::dbExecute(con,
          "UPDATE suppression SET sent_count = ? WHERE fingerprint = ?",
          params = list(sup_count + 1L, throttle_fp))
      } else {
        DBI::dbExecute(con,
          "INSERT OR REPLACE INTO suppression (fingerprint, until, reason, sent_count, window_started)
           VALUES (?,?,?,?,?)",
          params = list(throttle_fp, until_txt, rule$rule, 1L, cops_notify_timestamp()))
      }
    }
    msg_ids
  })
}

cops_notify_template_for <- function(ev) {
  if (ev$category == "RECOVERY" || ev$event_type == "RECOVERY") {
    if (identical(ev$category, "AGENT")) return("agent_recovered")
    return("recovery")
  }
  if (ev$category == "AGENT") return("agent_offline")
  if (ev$category == "AUTH") {
    switch(ev$event_type,
      "ACCESS_APPROVED" = "access_approved",
      "TEMPORARY_PASSWORD" = "temporary_password",
      "PASSWORD_CHANGED" = "password_changed",
      "critical_alert"
    )
  } else if (ev$category == "SEL") {
    "sel_alert"
  } else if (ev$category == "SLURM") {
    "slurm_alert"
  } else if (ev$category == "MAINT") {
    "maintenance_alert"
  } else if (ev$category == "POWER") {
    "power_alert"
  } else if (ev$category == "AUDIT") {
    "audit_alert"
  } else if (ev$category == "WORKLOAD") {
    "workload_policy_alert"
  } else {
    "critical_alert"
  }
}

# Resolve expired claims conservatively. SMTP submission and SQLite cannot be
# committed together: a crashed worker may have already delivered its message.
# Retrying that unknown result automatically can send duplicate operational mail.
cops_notify_recover_claims <- function(con, message_ids = NULL) {
  rows <- DBI::dbGetQuery(con, "SELECT * FROM outbox WHERE status='SENDING'")
  if (!is.null(message_ids)) rows <- rows[rows$message_id %in% message_ids, , drop = FALSE]
  for (i in seq_len(nrow(rows))) {
    row <- rows[i, , drop = FALSE]
    expires <- suppressWarnings(as.numeric(row$claim_expires_at))
    if (!is.finite(expires)) {
      started <- cops_notify_parse_time(cops_or_dash(row$last_attempt_at, row$created_at))
      expires <- as.numeric(started) + 600
    }
    if (is.finite(expires) && expires > as.numeric(Sys.time())) next
    cops_db_lock_tolerant(function() cops_notify_with_savepoint(con, function() {
      reason <- "Delivery outcome unknown after worker claim expired; inspect the mail transport before resending"
      changed <- DBI::dbExecute(con,
        "UPDATE outbox SET status='FAILED', error_summary=?, next_attempt_at=NULL,
         claim_token=NULL, claim_expires_at=NULL
         WHERE message_id=? AND status='SENDING' AND claim_token IS ? AND last_attempt_at IS ?",
        params = list(reason, row$message_id, cops_na_text(row$claim_token), cops_na_text(row$last_attempt_at)))
      if (changed == 1L) cops_notify_record_attempt(row$message_id, "UNKNOWN", error = reason,
        transport = "worker-recovery", con = con)
    }), timeout_ms = 90000L)
  }
  # Older workers could leave exhausted RETRY rows permanently hidden from
  # pending selection. Give those rows a truthful terminal state as well.
  exhausted <- DBI::dbGetQuery(con,
    "SELECT message_id FROM outbox WHERE status IN ('PENDING','RETRY') AND attempt_count>=?",
    params = list(cops_notify_max_attempts()))$message_id
  if (!is.null(message_ids)) exhausted <- intersect(exhausted, message_ids)
  for (id in exhausted) cops_db_lock_tolerant(function() DBI::dbExecute(con,
    "UPDATE outbox SET status='FAILED', next_attempt_at=NULL,
      error_summary=COALESCE(error_summary, 'Delivery attempt limit reached')
     WHERE message_id=? AND status IN ('PENDING','RETRY') AND attempt_count>=?",
    params = list(id, cops_notify_max_attempts())), timeout_ms = 90000L)
  invisible(NULL)
}

cops_notify_process_outbox <- function(limit = 50, con = NULL, message_ids = NULL) {
  config_ok <- !exists("COPS_NOTIFICATION_CONFIG_STATUS") || isTRUE(COPS_NOTIFICATION_CONFIG_STATUS$ok)
  if (!config_ok || (!cops_notify_enabled() && is.null(message_ids))) {
    cops_notify_suppress_audit("OUTBOX_SUPPRESSED", reason = "notifications_disabled")
    return(NULL)
  }
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  # character(0) deliberately means process nothing; NULL means the worker's
  # normal queue. An administrator test must pass only the IDs it just queued.
  if (!is.null(message_ids) && !length(message_ids)) return(invisible(data.frame()))
  if (!cops_notify_enabled()) {
    selected <- DBI::dbGetQuery(con, "SELECT message_id, template, test_mode FROM outbox")
    selected <- selected[selected$message_id %in% message_ids, , drop = FALSE]
    test_rows <- vapply(seq_len(nrow(selected)), function(i)
      cops_notify_is_test(selected$template[i], isTRUE(selected$test_mode[i] == 1L)), logical(1))
    message_ids <- selected$message_id[test_rows]
    if (!length(message_ids)) return(invisible(data.frame()))
  }
  cops_notify_recover_claims(con, message_ids)
  pending <- cops_notify_outbox_pending(limit, con, message_ids)
  if (!nrow(pending)) return(invisible(pending))
  mail <- NULL
  from <- NULL
  processed <- character()

  for (i in seq_len(nrow(pending))) {
    row <- pending[i, , drop = FALSE]
    token <- cops_notify_claim_message(row, con)
    if (is.null(token)) next
    processed <- c(processed, row$message_id)
    is_test <- cops_notify_is_test(row$template, isTRUE(as.integer(row$test_mode) == 1L))
    test_recipient <- if (is_test) tryCatch(cops_notify_test_recipient(), error = function(e) "") else ""
    if (!cops_email_valid(row$recipient) || grepl("[[:cntrl:]]", row$recipient) ||
        (is_test && (!nzchar(test_recipient) || !identical(tolower(row$recipient), tolower(test_recipient))))) {
      cops_notify_finish_attempt(row$message_id, token, "FAILED",
        error = if (is_test) "Test recipient does not match the configured test mailbox" else "Invalid notification recipient",
        transport = "policy", con = con)
      next
    }
    if (identical(Sys.getenv("COPS_ENV"), "development") &&
        !tolower(trimws(Sys.getenv("COPS_DEV_SEND_EMAIL", ""))) %in% c("1", "true", "yes") && !is_test) {
      cops_notify_finish_attempt(row$message_id, token, "SUPPRESSED",
        error = "Development email suppressed; explicitly enable COPS_DEV_SEND_EMAIL to deliver",
        transport = "dry-run", con = con)
      next
    }
    if (is.null(mail)) mail <- tryCatch(cops_discover_mail(), error = function(e)
      list(ready = FALSE, reason = conditionMessage(e)))
    if (!isTRUE(mail$ready) || !nzchar(cops_or_dash(mail$sendmail_path, ""))) {
      cops_notify_finish_attempt(row$message_id, token, "RETRY",
        error = cops_or_dash(mail$reason, "Local sendmail is unavailable"), transport = "none", con = con)
      next
    }
    if (is.null(from)) from <- cops_notify_from()
    transport_id <- paste0("<", row$message_id, "@cops.local>")
    # Transport exceptions are isolated to this message. The accepted result
    # itself is committed outside this catch so a database failure never turns
    # a known SMTP acceptance into an automatic transport retry.
    result <- tryCatch(cops_send_email_sendmail_result(row$recipient, from,
      row$subject, row$body_text, mail$sendmail_path,
      body_html = cops_or_dash(row$body_html, ""), message_id = transport_id,
      cc = cops_or_dash(row$cc, "")),
      error = function(e) list(ok = FALSE, exit_code = NA_integer_, response = conditionMessage(e)))
    accepted <- isTRUE(result$ok)
    response <- cops_or_dash(result$response, "")
    err <- if (accepted) NULL else if (nzchar(response)) response else
      paste0("sendmail exited with status ", cops_or_dash(result$exit_code, "unknown"))
    cops_notify_finish_attempt(row$message_id, token, if (accepted) "SENT" else "RETRY",
      error = err, transport = "local_sendmail", transport_id = transport_id,
      exit_code = result$exit_code, response = response, con = con)
  }
  if (!length(processed)) return(invisible(pending[0, , drop = FALSE]))
  rows <- DBI::dbGetQuery(con, "SELECT * FROM outbox")
  invisible(rows[match(processed, rows$message_id), , drop = FALSE])
}

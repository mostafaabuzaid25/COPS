# R/notification_engine.R — snapshot-driven event generation
#
# Compares the current COPS snapshot against the previous one and emits
# normalized, de-duplicated events for the notification pipeline.

cops_notify_process_snapshot <- function(current, previous = NULL, con = NULL,
                                         dispatch = TRUE) {
  if (!cops_notify_enabled()) {
    cops_notify_suppress_audit("SNAPSHOT_PROCESS_SUPPRESSED", reason = "notifications_disabled")
    return(NULL)
  }
  if (is.null(current) || is.null(current$nodes)) return(NULL)
  if (is.null(previous)) previous <- cops_notify_load_previous_snapshot()
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)

  DBI::dbExecute(con, "BEGIN IMMEDIATE")
  committed <- FALSE
  on.exit(if (!committed) try(DBI::dbRollback(con), silent = TRUE), add = TRUE, after = FALSE)
  events <- c(cops_notify_diff_nodes(current$nodes, previous$nodes, con),
              cops_notify_diff_infra(current$infrastructure,
                                     previous$infrastructure, con),
              cops_notify_diff_collection(current, previous, con))
  # Persist event identity and its outbox messages in the same transaction.
  # No sendmail call runs while holding SQLite's writer lock.
  for (i in seq_along(events)) {
    if (is.null(events[[i]])) next
    events[[i]] <- cops_notify_store_event(events[[i]], con)
    cops_notify_queue_event(events[[i]], con)
  }
  DBI::dbCommit(con)
  committed <- TRUE
  if (!isTRUE(cops_notify_save_current_snapshot(current))) {
    warning("Notification snapshot checkpoint could not be saved; event dedupe remains active")
  }
  if (isTRUE(dispatch)) cops_notify_process_outbox(limit = 100, con = con)
  invisible(events)
}

cops_notify_load_previous_snapshot <- function() {
  path <- cops_site()$notify_snapshot
  if (file.exists(path)) tryCatch(readRDS(path), error = function(e) NULL) else NULL
}

cops_notify_save_current_snapshot <- function(current) {
  path <- cops_site()$notify_snapshot
  if (!dir.exists(dirname(path))) dir.create(dirname(path), recursive = TRUE, mode = "0700")
  if (dir.exists(dirname(path))) Sys.chmod(dirname(path), "0700")
  tmp <- tempfile("cops-notify-snapshot-", tmpdir = dirname(path))
  saveRDS(current, tmp)
  Sys.chmod(tmp, mode = "0600")
  if (!file.rename(tmp, path)) {
    unlink(tmp)
    return(FALSE)
  }
  Sys.chmod(path, mode = "0600")
  invisible(TRUE)
}

# Worker-safe state normalization; notification collection must not depend on
# the rack renderer or its color palette being loaded.
# Thin compatibility wrapper — R/notification_slurm.R does exact token
# parsing now; this preserves the historical normalized-label contract
# for external callers without substring matching.
cops_notify_slurm_state <- function(value) {
  parsed <- cops_notify_slurm_parse(value)
  if (parsed$base == "UNKNOWN") return("")
  tolower(parsed$base)
}

cops_notify_diff_nodes <- function(curr, prev, con) {
  if (is.null(curr) || length(curr) == 0) return(list())
  prev <- if (is.null(prev)) list() else prev
  prev_by_name <- setNames(prev, vapply(prev, function(n) n$node %||% "", ""))

  events <- list()
  for (n in curr) {
    nm <- n$node %||% ""
    if (!nzchar(nm)) next
    p <- prev_by_name[[nm]]

    # SSH reachability.
    ssh_now <- cops_or_dash(n$ssh$status, "")
    ssh_prev <- if (is.null(p)) "" else cops_or_dash(p$ssh$status, "")
    if (ssh_now != ssh_prev) {
      if (ssh_now == "reachable") {
        rec <- cops_notify_event_recovery(cops_notify_event_fingerprint("SSH", "SSH_UNREACHABLE", nm),
          paste0(nm, " SSH reachable"), con)
        if (!is.null(rec)) events <- c(events, list(rec))
      } else if (ssh_now %in% c("unreachable", "timeout", "failed", "error", "offline") && ssh_prev == "reachable") {
        ev <- cops_notify_event(
          event_type = "SSH_UNREACHABLE", category = "SSH", severity = "HIGH", status = "OPEN",
          summary = paste0(nm, " is SSH unreachable"),
          details = ssh_now, hostname = nm, cluster = n$cluster, rack = n$rack,
          current_value = ssh_now,
          previous_value = ssh_prev, recommendation = "Check SSH reachability and node power."
        )
        ev$component <- "ssh"
        events <- c(events, list(ev))
      }
    }

    # BMC reachability.
    bmc_now <- cops_or_dash(n$bmc$status, "")
    bmc_prev <- if (is.null(p)) "" else cops_or_dash(p$bmc$status, "")
    if (bmc_now != bmc_prev) {
      if (bmc_now %in% c("ok","OK")) {
        rec <- cops_notify_event_recovery(cops_notify_event_fingerprint("BMC", "BMC_UNREACHABLE", nm),
          paste0(nm, " BMC recovered"), con)
        if (!is.null(rec)) events <- c(events, list(rec))
      } else if (tolower(bmc_now) %in% c("unreachable", "timeout", "failed", "error", "offline") && bmc_prev %in% c("ok","OK")) {
        ev <- cops_notify_event(
          event_type = "BMC_UNREACHABLE", category = "BMC", severity = "HIGH", status = "OPEN",
          summary = paste0(nm, " is BMC unreachable"),
          details = bmc_now, hostname = nm, cluster = n$cluster, rack = n$rack,
          current_value = bmc_now,
          previous_value = bmc_prev, recommendation = "Check BMC network and power."
        )
        ev$component <- "bmc"
        events <- c(events, list(ev))
      }
    }

    # Slurm state — parsed token-wise and classified by policy; a bare
    # substring such as "POWERED_DOWN" must never look like DOWN, and a
    # data-quality state must never open or close an incident.
    cur <- cops_notify_slurm_parse(n$slurm$state, flags = n$slurm)
    prev_sl <- if (is.null(p)) NULL else cops_notify_slurm_parse(p$slurm$state, flags = p$slurm)
    if (!is.null(prev_sl) && identical(cur$label, prev_sl$label)) next
    reason <- cops_or_dash(n$slurm$reason, "")
    cls <- cops_notify_slurm_classify(cur, reason = reason)
    if (!identical(cls$condition, "data_quality")) {
      fp <- cops_notify_event_fingerprint("SLURM", "SLURM_NODE_STATE", nm)
      meta <- list(condition = cls$condition, tone = cls$tone,
        base = cur$base, flags = cur$flags, raw = cur$raw,
        reason_set_by = cops_or_dash(n$slurm$reason_set_by, ""),
        reason_set_at = cops_or_dash(n$slurm$reason_set_at, ""),
        prev_base = if (is.null(prev_sl)) "" else prev_sl$base,
        prev_flags = if (is.null(prev_sl)) character() else prev_sl$flags)
      prev_label <- if (is.null(prev_sl)) "" else prev_sl$label
      ev <- cops_notify_event(
        event_type = cls$event_type, category = "SLURM",
        severity = cls$severity,
        status = if (cls$incident) "OPEN" else "LOGGED",
        summary = paste0(nm, " ", cls$summary_verb, " ", cur$label),
        details = reason, hostname = nm,
        cluster = n$cluster, rack = n$rack,
        current_value = cur$label, previous_value = prev_label,
        recommendation = cls$recommendation,
        metadata = meta)
      # Component is display/DB evidence only — it is assigned after the
      # constructor so the event fingerprint stays component-free and
      # recovery matching is unaffected.
      ev$component <- "slurm"
      ev$cpu_allocated <- cops_or_dash(n$slurm$cpu_allocated, "")
      ev$cpu_total <- cops_or_dash(n$slurm$cpu_total, "")
      mem_mb <- function(v) {
        v <- cops_or_dash(v, "")
        if (nzchar(v)) paste0(v, " MB") else ""
      }
      ev$memory_allocated <- mem_mb(n$slurm$memory_allocated_mb)
      ev$memory_total <- mem_mb(n$slurm$memory_total_mb)
      ev$partitions <- cops_or_dash(n$slurm$partitions, "")
      if (cls$incident) {
        events <- c(events, list(ev))
      } else if (cls$condition == "healthy") {
        rec <- cops_notify_event_recovery(fp, paste0(nm, " back to ", cur$label), con)
        if (!is.null(rec)) events <- c(events, list(rec))
      } else {
        # Activity record: unique per occurrence so each row is stored
        # independently and never recovery-matched.
        ev$fingerprint <- paste(fp,
          paste0(format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
            paste0(sample(c(letters, 0:9), 6, TRUE), collapse = "")), sep = ":")
        events <- c(events, list(ev))
      }
    }
  }

  events
}

#' Infrastructure (SNMP) quality transitions — a PDU/switch/UPS moving to
#' unreachable/unavailable is an event; recovery closes it.  Entries carry
#' source_type=snmp so the notification record keeps its provenance.
cops_notify_diff_infra <- function(curr, prev, con) {
  if (is.null(curr) || !length(curr)) return(list())
  prev <- if (is.null(prev)) list() else prev
  events <- list()
  for (a in curr) {
    nm <- cops_or_dash(a$asset_id %||% a$hostname, "")
    if (!nzchar(nm)) next
    if (!isTRUE(a$snmp_configured)) next   # not-configured is not an outage
    p <- prev[[nm]]
    q_now <- tolower(cops_or_dash(a$quality, "unavailable"))
    q_prev <- if (is.null(p)) "" else tolower(cops_or_dash(p$quality, ""))
    if (identical(q_now, q_prev)) next
    cls <- toupper(cops_or_dash(a$device_class, "device"))
    if (q_now %in% c("good")) {
      rec <- cops_notify_event_recovery(
        cops_notify_event_fingerprint("SNMP", "SNMP_UNREACHABLE", nm),
        paste0(nm, " SNMP reachable"), con)
      if (!is.null(rec)) events <- c(events, list(rec))
    } else if (q_now %in% c("unavailable", "unreachable") &&
               q_prev %in% c("good", "stale")) {
      ev <- cops_notify_event(
        event_type = "SNMP_UNREACHABLE", category = "SNMP",
        severity = "HIGH", status = "OPEN", source = "snmp",
        summary = paste0(nm, " (", cls, ") is SNMP unreachable"),
        details = q_now, hostname = nm, rack = a$rack, current_value = q_now,
        previous_value = q_prev,
        recommendation = paste0("Check management network and the ",
                                cls, " SNMP agent/credential."))
      ev$component <- "snmp"
      events <- c(events, list(ev))
    }
    # Device-normalized events (threshold/alarm records the profile
    # emitted) enter the same event pipeline — dedupe keys on
    # asset+kind+metric so a still-open alarm doesn't re-mail every poll.
    dev_events <- if (is.list(a$events)) a$events else list()
    for (ev in dev_events) {
      if (!is.list(ev)) next
      ev_kind <- cops_or_dash(ev$kind, "event")
      ev_metric <- cops_or_dash(ev$metric, "")
      sev <- toupper(cops_or_dash(ev$severity, "warning"))
      if (!sev %in% c("CRITICAL", "WARNING", "HIGH")) sev <- "WARNING"
      events <- c(events, list(cops_notify_event(
        event_type = "SNMP_DEVICE_EVENT", category = "SNMP",
        severity = sev, status = "OPEN", source = "snmp",
        component = paste(ev_kind, ev_metric, sep = ":"),
        summary = paste0(nm, " (", cls, "): ",
                         cops_or_dash(ev$message, ev_metric)),
        details = cops_or_dash(ev$message, ""),
        hostname = nm, current_value = ev_metric)))
    }
  }
  events
}

cops_notify_diff_collection <- function(curr, prev, con) {
  events <- list()

  # Snapshot age.
  generated <- cops_notify_parse_time(curr$generated_at)
  age_min <- as.numeric(difftime(Sys.time(), generated, units = "mins"))
  if (!is.finite(age_min) || age_min > cops_notify_threshold("collection_stale_min")) {
    events <- c(events, list(cops_notify_event(
      event_type = "SNAPSHOT_STALE", category = "COLLECTION", severity = "WARNING", status = "OPEN",
      summary = "COPS snapshot is stale",
      details = if (is.finite(age_min)) paste0("Snapshot age is ", round(age_min, 1), " minutes") else "Snapshot timestamp is missing or invalid",
      current_value = paste(round(age_min, 1), "min"),
      recommendation = "Verify collection services and refresh."
    )))
  } else if (age_min >= -1) {
    rec <- cops_notify_event_recovery(cops_notify_event_fingerprint("COLLECTION", "SNAPSHOT_STALE"),
      "COPS collection is current again", con)
    if (!is.null(rec)) events <- c(events, list(rec))
  }

  events
}

# Shared synthetic transport check for CLI and Shiny. Only this message may be
# dispatched; queued operational mail remains owned by the background worker.
cops_notify_send_test <- function(to = cops_notify_test_recipient(), con = NULL,
                                  template = NULL, data = NULL) {
  authorized <- cops_notify_test_recipient()
  if (!cops_email_valid(to) || !identical(tolower(trimws(to)), tolower(authorized))) {
    stop("Only ", authorized, " is authorized for test email")
  }
  if (!isTRUE(COPS_NOTIFICATION_CONFIG_STATUS$ok)) stop("Notification configuration is invalid")
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  cops_notify_init_db(con)
  if (!is.null(template)) {
    # Template preview send: authorized recipient lock still applies; the
    # message is flagged test_mode so it never suppresses production events.
    if (is.null(data)) data <- cops_notify_template_samples()[[template]]
    if (is.null(data)) data <- list()
    rendered <- cops_notification_render(template, data, html = TRUE)
    subject <- trimws(paste(cops_notify_dev_tag(),
      cops_escape_subject(cops_or_dash(rendered$subject,
        paste0("[COPS TEST] ", template)))))
    body <- cops_or_dash(rendered$text, "")
    html <- cops_or_dash(rendered$html, "")
    id <- cops_notify_queue(authorized, template, subject, body,
      body_html = if (nzchar(html)) html else NULL, test_mode = TRUE, con = con)
  } else {
  rendered <- cops_email_render(cops_email_build_test_email(
    list(recipient = authorized)))
  subject <- trimws(paste(cops_notify_dev_tag(), rendered$subject))
  id <- cops_notify_queue(authorized, "test_email", subject, rendered$text,
    body_html = rendered$html, test_mode = TRUE, con = con)
  }
  cops_notify_process_outbox(con = con, message_ids = id)
  result <- DBI::dbGetQuery(con,
    "SELECT message_id, recipient, status, error_summary FROM outbox WHERE message_id = ?",
    params = list(id))
  if (nrow(result) != 1L) stop("Test message was not recorded")
  as.list(result[1L, , drop = FALSE])
}

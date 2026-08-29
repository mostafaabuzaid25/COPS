# R/notification_engine.R — snapshot-driven event generation
#
# Compares the current COPS snapshot against the previous one and emits
# normalized, de-duplicated events for the notification pipeline.

cops_notify_process_snapshot <- function(current, previous = NULL) {
  if (!cops_notify_enabled()) {
    cops_notify_suppress_audit("SNAPSHOT_PROCESS_SUPPRESSED", reason = "notifications_disabled")
    return(NULL)
  }
  if (is.null(current) || is.null(current$nodes)) return(NULL)
  if (is.null(previous)) previous <- cops_notify_load_previous_snapshot()

  cops_notify_init_db()
  con <- cops_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)

  DBI::dbExecute(con, "BEGIN IMMEDIATE")
  on.exit(DBI::dbRollback(con), add = TRUE, after = FALSE)

  events <- c(
    cops_notify_diff_nodes(current$nodes, previous$nodes, con),
    cops_notify_diff_collection(current, previous, con)
  )

  # Store all events (including recovery events) in the database.
  for (ev in events) {
    if (is.null(ev)) next
    cops_notify_store_event(ev, con)
  }

  DBI::dbCommit(con)
  on.exit(NULL)

  # Queue immediate notifications.
  for (ev in events) {
    if (is.null(ev)) next
    cops_notify_queue_event(ev, con)
  }

  # Process the outbox once.
  cops_notify_process_outbox(limit = 100, con = con)
  cops_notify_save_current_snapshot(current)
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
        rec <- cops_notify_event_recovery(paste0("SSH::", tolower(nm)),
          paste0(nm, " SSH reachable"), con)
        if (!is.null(rec)) events <- c(events, list(rec))
      } else if (ssh_prev == "reachable") {
        events <- c(events, list(cops_notify_event(
          event_type = "SSH_UNREACHABLE", category = "SSH", severity = "HIGH", status = "OPEN",
          summary = paste0(nm, " is SSH unreachable"),
          details = ssh_now, hostname = nm, current_value = ssh_now,
          previous_value = ssh_prev, recommendation = "Check SSH reachability and node power."
        )))
      }
    }

    # BMC reachability.
    bmc_now <- cops_or_dash(n$bmc$status, "")
    bmc_prev <- if (is.null(p)) "" else cops_or_dash(p$bmc$status, "")
    if (bmc_now != bmc_prev) {
      if (bmc_now %in% c("ok","OK")) {
        rec <- cops_notify_event_recovery(paste0("BMC::", tolower(nm)),
          paste0(nm, " BMC recovered"), con)
        if (!is.null(rec)) events <- c(events, list(rec))
      } else if (bmc_prev %in% c("ok","OK")) {
        events <- c(events, list(cops_notify_event(
          event_type = "BMC_UNREACHABLE", category = "BMC", severity = "HIGH", status = "OPEN",
          summary = paste0(nm, " is BMC unreachable"),
          details = bmc_now, hostname = nm, current_value = bmc_now,
          previous_value = bmc_prev, recommendation = "Check BMC network and power."
        )))
      }
    }

    # Slurm state.
    sl_now <- tolower(cops_or_dash(cops_slurm_lookup(n$slurm$state), ""))
    sl_prev <- if (is.null(p)) "" else tolower(cops_or_dash(cops_slurm_lookup(p$slurm$state), ""))
    if (sl_now != sl_prev) {
      sev <- if (sl_now %in% c("down","fail","failing")) "CRITICAL" else "WARNING"
      if (sl_now %in% c("idle","up","resumed","","unknown")) next
      events <- c(events, list(cops_notify_event(
        event_type = "SLURM_NODE_STATE", category = "SLURM", severity = sev, status = "OPEN",
        summary = paste0(nm, " entered ", toupper(sl_now)),
        details = n$slurm$reason %||% "", hostname = nm,
        current_value = toupper(sl_now), previous_value = toupper(sl_prev),
        recommendation = "Review Slurm state and drain reason."
      )))
    }
  }

  events
}

cops_notify_diff_collection <- function(curr, prev, con) {
  events <- list()
  ts <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")

  # Snapshot age.
  generated <- cops_notify_parse_time(curr$generated_at %||% Sys.time())
  if (is.na(generated)) generated <- Sys.time()
  age_min <- as.numeric(difftime(Sys.time(), generated, units = "mins"))
  if (is.finite(age_min) && age_min > cops_notify_threshold("collection_stale_min")) {
    events <- c(events, list(cops_notify_event(
      event_type = "SNAPSHOT_STALE", category = "COLLECTION", severity = "WARNING", status = "OPEN",
      summary = "COPS snapshot is stale",
      details = paste0("Snapshot age is ", round(age_min, 1), " minutes"),
      current_value = paste(round(age_min, 1), "min"),
      recommendation = "Verify collection services and refresh."
    )))
  }

  events
}

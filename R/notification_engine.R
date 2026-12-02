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
  reach_prev <- if (is.null(previous$reachability)) list() else previous$reachability
  node_diff <- cops_notify_diff_nodes(current$nodes, previous$nodes, con, reach_prev)
  infra_diff <- cops_notify_diff_infra(current$infrastructure,
                                       previous$infrastructure, con, reach_prev)
  reach_node <- attr(node_diff, "reach_state")
  reach_infra <- attr(infra_diff, "reach_state")
  # If neither diff ran (both inputs empty), carry the checkpointed
  # streaks forward unchanged rather than wiping them.
  current$reachability <- if (is.null(reach_node) && is.null(reach_infra))
    reach_prev else c(reach_node, reach_infra)
  events <- c(node_diff, infra_diff,
              cops_notify_diff_collection(current, previous, con))
  # SEL is an append-only evidence stream, independent of Slurm transitions.
  # Its checkpoint remembers records that rolled out of the bounded SEL view.
  sel <- cops_notify_diff_sel(current$nodes, previous$nodes, previous$sel_seen)
  events <- c(events, sel$events)
  current$sel_seen <- sel$state
  # Agent heartbeat liveness — the registry's assets.last_seen is the
  # authoritative liveness signal (the SSH/BMC diffs above are legacy).
  # Isolated so a registry hiccup never aborts the other passes; its
  # per-asset state rides the same snapshot checkpoint as prev$nodes.
  agent_live <- tryCatch(
    cops_notify_agent_liveness(con, cops_notify_agent_assets(),
                               if (is.null(previous)) NULL else previous$agent_liveness),
    error = function(e) {
      cops_notify_log("agent liveness pass failed: ", conditionMessage(e))
      NULL
    })
  if (!is.null(agent_live)) {
    events <- c(events, agent_live$events)
    if (!is.null(agent_live$state)) current$agent_liveness <- agent_live$state
  }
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

#' Normalize a successful SEL observation without initiating any hardware read.
#' NULL means unavailable/partial evidence; empty records is a verified empty log.
cops_notify_sel_observation <- function(node) {
  sel <- node[["sel"]] %||% node[["bmc"]][["sel"]]
  if (!is.list(sel)) return(NULL)
  status <- tolower(cops_or_dash(sel$status, ""))
  if (!status %in% c("ok", "success", "collected", "0") ||
      identical(sel$fresh, FALSE) || isTRUE(sel$stale) || isTRUE(sel$partial) ||
      identical(sel$sel_state, "unknown_after_clear")) return(NULL)
  # An explicit interactive SEL read has its own freshness, independent of
  # the older IPMI collection envelope. Legacy rows rely on that envelope.
  if (!isTRUE(sel$fresh) &&
      tolower(cops_or_dash(node$sources$ipmi$state, "")) %in%
        c("stale", "failed", "error", "missing", "unreachable")) return(NULL)
  raw <- cops_or_dash(sel$raw, "")
  records <- sel$events
  if (is.data.frame(records)) records <- lapply(seq_len(nrow(records)), function(i)
    as.list(records[i, , drop = FALSE]))
  if (!length(records) && nzchar(raw)) {
    if (!exists("cops_parse_sel_raw", mode = "function")) return(NULL)
    records <- cops_parse_sel_raw(raw)
    if (!length(records) && !grepl("SEL has no entries", raw, ignore.case = TRUE)) return(NULL)
  }
  if (is.null(records)) records <- list()
  if (!is.list(records) || any(!vapply(records, is.list, logical(1)))) return(NULL)
  count <- suppressWarnings(as.integer(sel$entries %||% sel$count %||% 0L)[1])
  if (!length(records) && is.finite(count) && count > 0) return(NULL)
  lines <- trimws(strsplit(raw, "\n", fixed = TRUE)[[1]])
  normalized <- list()
  for (record in records) {
    field <- function(name) trimws(cops_or_dash(record[[name]], ""))
    entry <- list(record_id = field("record_id"), timestamp = field("timestamp"),
      sensor = field("sensor"), description = field("description"),
      direction = cops_or_dash(field("state"), field("direction")))
    # Empty/malformed rows cannot establish a baseline or an event identity.
    if (!nzchar(entry$sensor) && !nzchar(entry$description)) return(NULL)
    entry$key <- digest::digest(as.character(jsonlite::toJSON(entry, auto_unbox = TRUE)),
                                "sha1", serialize = FALSE)
    severity <- toupper(field("severity"))
    if (severity == "RECOVERED" || grepl("de[- ]?assert", entry$direction, ignore.case = TRUE)) {
      severity <- "INFO"
    }
    if (!severity %in% c("INFO", "WARNING", "HIGH", "CRITICAL")) severity <- "INFO"
    entry$severity <- severity
    # Keep the exact source line when available. Structured-only records
    # retain all of their normalized evidence in a readable representation.
    matches <- lines[vapply(lines, function(line) {
      parts <- trimws(strsplit(line, "|", fixed = TRUE)[[1]])
      length(parts) > 1L && nzchar(entry$record_id) && identical(parts[1], entry$record_id)
    }, logical(1))]
    entry$raw <- if (length(matches) == 1L) matches[1] else
      paste(entry$record_id, entry$timestamp, entry$sensor,
            entry$description, entry$direction, sep = " | ")
    normalized[[entry$key]] <- entry
  }
  list(records = normalized, collected_at = cops_or_dash(sel$collected_at,
    cops_or_dash(node$sources$ipmi$collected_at, "")),
    source = cops_or_dash(sel$source, "sel"),
    source_type = cops_or_dash(sel$source_type, ""),
    transport = cops_or_dash(sel$transport, ""))
}

#' New SEL records join the hardware feed as LOGGED activity, not inferred
#' incidents. A bounded log losing a row or being cleared proves no recovery.
#' The first usable observation seeds a silent baseline; later records each
#' have a deterministic event ID, protecting delivery even after checkpoint
#' failure/replay. Seen hashes survive missing nodes and bounded-log rollover.
cops_notify_diff_sel <- function(curr, prev = NULL, state = NULL) {
  state <- if (is.list(state)) state else list()
  events <- list()
  nodes_by_name <- function(nodes) {
    result <- list()
    for (i in seq_along(nodes)) {
      node <- nodes[[i]]
      if (!is.list(node)) next
      name <- cops_or_dash(node$node,
        cops_or_dash(node$hostname, cops_or_dash(names(nodes)[i], "")))
      if (nzchar(name)) result[[tolower(name)]] <- node
    }
    result
  }
  previous <- nodes_by_name(prev)
  current <- nodes_by_name(curr)
  # Upgrade the old checkpoint before inspecting current evidence. A failed
  # or older first read must not erase the last successful baseline.
  for (name in names(previous)) {
    if (!is.null(state[[name]])) next
    old <- cops_notify_sel_observation(previous[[name]])
    if (!is.null(old)) state[[name]] <- list(keys = names(old$records), collected_at = old$collected_at)
  }
  for (name in names(current)) {
    node <- current[[name]]
    observation <- cops_notify_sel_observation(node)
    if (is.null(observation)) next
    known <- state[[name]]
    stamp <- cops_notify_parse_time(observation$collected_at)
    prior_stamp <- cops_notify_parse_time(known$collected_at)
    if (!is.na(stamp) && !is.na(prior_stamp) && stamp < prior_stamp) next
    keys <- names(observation$records)
    new_keys <- if (is.null(known)) character() else setdiff(keys, known$keys)
    for (key in new_keys) {
      record <- observation$records[[key]]
      hostname <- cops_or_dash(node$node, cops_or_dash(node$hostname, name))
      ev <- cops_notify_event("SEL_EVENT", "SEL", record$severity, "LOGGED",
        summary = paste0(hostname, " SEL: ", cops_or_dash(record$sensor, "event"),
          if (nzchar(record$description)) paste0(" — ", record$description) else ""),
        details = record$raw, hostname = hostname, cluster = node$cluster,
        rack = node$rack, component = key, source = observation$source,
        current_value = record$direction, snapshot_timestamp = observation$collected_at,
        recommendation = "Review the SEL entry and current hardware health.",
        metadata = list(record_id = record$record_id, event_timestamp = record$timestamp,
          direction = record$direction, sel_raw = record$raw,
          sel_explanation = record$description, source_type = observation$source_type,
          transport = observation$transport, bmc_ip = cops_or_dash(node$bmc_ip, "")))
      # The component shown to operators is the sensor; the fingerprint has
      # already incorporated the complete immutable record identity.
      ev$component <- cops_or_dash(record$sensor, "SEL event")
      ev$event_id <- paste0("EVSEL-", ev$fingerprint)
      events[[length(events) + 1L]] <- ev
    }
    state[[name]] <- list(keys = union(known$keys, keys),
      collected_at = if (!is.na(stamp)) observation$collected_at else known$collected_at)
  }
  list(events = events, state = state)
}

# Worker-safe state normalization; notification collection must not depend on
# the rack renderer or its color palette being loaded.
# Thin compatibility wrapper — R/notification_slurm.R does exact token
# parsing now; this preserves the historical normalized-label contract
# for external callers without substring matching.

#' Consecutive-bad-sample bookkeeping for reachability diffs. A HIGH
#' unreachable incident opens only after `reachability_min_samples`
#' consecutive observed-bad sweeps — a single transient probe failure
#' must never raise an incident. Observed-good samples reset the streak;
#' unobserved samples (empty/stale/missing state) carry it forward so a
#' skipped sweep neither counts as failure nor credits recovery. Streaks
#' ride the snapshot checkpoint as `current$reachability`.
cops_notify_reach_min_samples <- function() {
  v <- suppressWarnings(as.integer(tryCatch(
    cops_notify_threshold("reachability_min_samples"), error = function(e) NULL)))
  if (length(v) != 1L || !is.finite(v) || v < 1L) 2L else v
}

cops_notify_reach_streak <- function(reach_prev, key, bad, good) {
  prev_bad <- as.integer(reach_prev[[key]]$bad %||% 0L)
  list(bad = if (bad) prev_bad + 1L else if (good) 0L else prev_bad,
       prev_bad = prev_bad)
}

cops_notify_diff_nodes <- function(curr, prev, con, reach_prev = NULL) {
  if (is.null(curr) || length(curr) == 0) return(list())
  prev <- if (is.null(prev)) list() else prev
  reach_prev <- if (is.null(reach_prev)) list() else reach_prev
  reach_min <- cops_notify_reach_min_samples()
  prev_by_name <- setNames(prev, vapply(prev, function(n) n$node %||% "", ""))

  events <- list()
  reach_state <- list()
  for (n in curr) {
    nm <- n$node %||% ""
    if (!nzchar(nm)) next
    p <- prev_by_name[[nm]]

    # SSH reachability — opens on the streak-threshold crossing, not the
    # first bad transition; recovery still closes on the first good sample.
    ssh_now <- cops_or_dash(n$ssh$status, "")
    ssh_prev <- if (is.null(p)) "" else cops_or_dash(p$ssh$status, "")
    ssh_bad <- ssh_now %in% c("unreachable", "timeout", "failed", "error", "offline")
    ssh_good <- identical(ssh_now, "reachable")
    ssh_key <- paste0("ssh|", nm)
    ssh_streak <- cops_notify_reach_streak(reach_prev, ssh_key, ssh_bad, ssh_good)
    reach_state[[ssh_key]] <- list(bad = ssh_streak$bad)
    if (ssh_good && !identical(ssh_now, ssh_prev)) {
      rec <- cops_notify_event_recovery(cops_notify_event_fingerprint("SSH", "SSH_UNREACHABLE", nm),
        paste0(nm, " SSH reachable"), con)
      if (!is.null(rec)) events <- c(events, list(rec))
    } else if (ssh_bad && ssh_streak$prev_bad < reach_min && ssh_streak$bad >= reach_min) {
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

    # BMC reachability — same consecutive-bad gate: one failed
    # `chassis power status` probe is a transient, not an incident.
    bmc_now <- cops_or_dash(n$bmc$status, "")
    bmc_prev <- if (is.null(p)) "" else cops_or_dash(p$bmc$status, "")
    bmc_good <- bmc_now %in% c("ok", "OK")
    bmc_bad <- tolower(bmc_now) %in% c("unreachable", "timeout", "failed", "error", "offline")
    bmc_key <- paste0("bmc|", nm)
    bmc_streak <- cops_notify_reach_streak(reach_prev, bmc_key, bmc_bad, bmc_good)
    reach_state[[bmc_key]] <- list(bad = bmc_streak$bad)
    if (bmc_good && !identical(bmc_now, bmc_prev)) {
      rec <- cops_notify_event_recovery(cops_notify_event_fingerprint("BMC", "BMC_UNREACHABLE", nm),
        paste0(nm, " BMC recovered"), con)
      if (!is.null(rec)) events <- c(events, list(rec))
    } else if (bmc_bad && bmc_streak$prev_bad < reach_min && bmc_streak$bad >= reach_min) {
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

  attr(events, "reach_state") <- reach_state
  events
}

#' Infrastructure (SNMP) quality transitions — a PDU/switch/UPS moving to
#' unreachable/unavailable is an event; recovery closes it.  Entries carry
#' source_type=snmp so the notification record keeps its provenance.
cops_notify_diff_infra <- function(curr, prev, con, reach_prev = NULL) {
  if (is.null(curr) || !length(curr)) return(list())
  prev <- if (is.null(prev)) list() else prev
  reach_prev <- if (is.null(reach_prev)) list() else reach_prev
  reach_min <- cops_notify_reach_min_samples()
  events <- list()
  reach_state <- list()
  for (a in curr) {
    nm <- cops_or_dash(a$asset_id %||% a$hostname, "")
    if (!nzchar(nm)) next
    if (!isTRUE(a$snmp_configured)) next   # not-configured is not an outage
    p <- prev[[nm]]
    q_now <- tolower(cops_or_dash(a$quality, "unavailable"))
    q_prev <- if (is.null(p)) "" else tolower(cops_or_dash(p$quality, ""))
    cls <- toupper(cops_or_dash(a$device_class, "device"))
    snmp_bad <- q_now %in% c("unavailable", "unreachable")
    snmp_good <- identical(q_now, "good")
    snmp_key <- paste0("snmp|", nm)
    snmp_streak <- cops_notify_reach_streak(reach_prev, snmp_key, snmp_bad, snmp_good)
    reach_state[[snmp_key]] <- list(bad = snmp_streak$bad)
    if (snmp_good && !identical(q_now, q_prev)) {
      rec <- cops_notify_event_recovery(
        cops_notify_event_fingerprint("SNMP", "SNMP_UNREACHABLE", nm),
        paste0(nm, " SNMP reachable"), con)
      if (!is.null(rec)) events <- c(events, list(rec))
    } else if (snmp_bad && snmp_streak$prev_bad < reach_min && snmp_streak$bad >= reach_min) {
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
  attr(events, "reach_state") <- reach_state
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

#' Load the agent registry rows for the heartbeat liveness pass.  Returns NULL
#' when the registry file or helper is unavailable (the engine then skips the
#' pass and keeps the previous tracked state — a transient registry problem
#' must never fire or lose alerts).
cops_notify_agent_assets <- function() {
  if (!exists("cops_registry_list_assets", mode = "function")) return(NULL)
  path <- tryCatch(cops_registry_path(), error = function(e) "")
  if (!nzchar(cops_or_dash(path, "")) || !file.exists(path)) return(NULL)
  tryCatch(cops_registry_list_assets(), error = function(e) NULL)
}

#' Diff authoritative agent heartbeat liveness: assets.last_seen against the
#' shared `cops_agent_thresholds()` / `cops_agent_status_label()` contract —
#' the same helper every other consumer uses; the timeout math is never
#' re-implemented here.
#'
#' Tracked liveness states per asset_id (persisted on the notification
#' snapshot checkpoint as `agent_liveness`, mirroring how prev$nodes carries
#' SSH/BMC state for the pass above):
#'   "ok"      — agent heartbeats within stale_sec (Healthy and the
#'               update/certificate/unplaced labels all mean "agent alive")
#'   "stale"   — heartbeat age exceeds stale_sec but not offline_sec
#'   "offline" — heartbeat age exceeds offline_sec
#'
#' Excluded — never tracked, never alerted: no agent_id; lifecycle_state
#' retired/decommissioned/merged; status retired/inventory_only/slurm_only;
#' labels Retired / No Agent / Enrollment Pending (no heartbeat authority
#' exists for those rows).
#'
#' Transition contract:
#'   * asset never seen before     -> seed the baseline silently; NEVER alert.
#'     A first observation of "offline" is indistinguishable from "was offline
#'     before tracking existed", so seeding avoids an alert storm on first
#'     deploy or upgrade.  Exception: a first-seen "ok" asset still runs the
#'     recovery check so an OPEN incident orphaned by a lost state map closes.
#'   * tracked state -> "offline"  -> one AGENT_OFFLINE incident (OPEN, WARNING,
#'     hardware feed); repeat evaluations dedupe on the OPEN fingerprint.
#'   * tracked state -> "ok"       -> recovery mail only while an OPEN
#'     AGENT_OFFLINE incident exists (cops_notify_event_recovery).
#'   * tracked state -> "stale"    -> record only; no event.
#'   * tracked asset becomes excluded or disappears -> state dropped; an OPEN
#'     incident is resolved silently (no mail — decommissioned assets never
#'     alert).
#'
#' Maintenance suppression: while an OPEN Slurm maintenance incident covers
#' the node (metadata condition == "maintenance" — the same signal the Slurm
#' diff pass records), an "offline" transition is suppressed AND the tracked
#' state is frozen, so a heartbeat that never resumes still alerts on the
#' ok -> offline edge once the maintenance window closes.
#'
#' Returns list(events = <event objects>, state = <new per-asset map>).  The
#' events are stored + queued by the caller inside the same transaction as the
#' other diff passes.
cops_notify_agent_liveness <- function(con, assets, prev = NULL) {
  if (!exists("cops_agent_status_label", mode = "function")) {
    cops_notify_log("agent liveness skipped: cops_agent_status_label not loaded")
    return(list(events = list(), state = prev))
  }
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  if (is.null(prev)) {
    prev <- tryCatch(cops_notify_load_previous_snapshot()$agent_liveness,
                     error = function(e) NULL)
  }
  prev <- if (is.list(prev)) prev else list()
  thresholds <- tryCatch(cops_agent_thresholds(), error = function(e)
    list(stale_sec = 900L, offline_sec = 7200L))
  # An OPEN Slurm maintenance incident for the node suppresses the offline
  # fire (drained nodes are legitimately quiet).  Read the same recorded
  # condition the Slurm diff pass stamps into event metadata.
  under_maintenance <- function(host) {
    if (!nzchar(host)) return(FALSE)
    metas <- tryCatch(DBI::dbGetQuery(con,
      "SELECT metadata FROM events WHERE hostname = ?
       AND status IN ('OPEN','ACKNOWLEDGED')", params = list(host))$metadata,
      error = function(e) NULL)
    if (is.null(metas) || !length(metas)) return(FALSE)
    any(vapply(metas, function(m) {
      md <- tryCatch(jsonlite::fromJSON(cops_or_dash(m, ""),
                                      simplifyVector = FALSE),
                     error = function(e) NULL)
      identical(cops_or_dash(md$condition, ""), "maintenance")
    }, logical(1)))
  }
  rows <- list()
  if (is.data.frame(assets)) {
    if (nrow(assets))
      rows <- lapply(seq_len(nrow(assets)),
                     function(i) as.list(assets[i, , drop = FALSE]))
  } else if (is.list(assets)) {
    rows <- Filter(is.list, assets)
  }
  events <- list()
  state <- list()
  for (a in rows) {
    id <- cops_or_dash(a$asset_id, "")
    if (!nzchar(id)) next
    lifecycle <- tolower(cops_or_dash(a$lifecycle_state, ""))
    status <- tolower(cops_or_dash(a$status, ""))
    if (!nzchar(cops_or_dash(a$agent_id, "")) ||
        lifecycle %in% c("retired", "decommissioned", "merged") ||
        status %in% c("retired", "inventory_only", "slurm_only"))
      next  # dropped from the tracked map; an open incident resolves below
    name <- cops_or_dash(a$inventory_name,
           cops_or_dash(a$os_hostname,
             cops_or_dash(a$canonical_hostname,
               cops_or_dash(a$fqdn, cops_or_dash(a$slurm_name, id)))))
    label <- tryCatch(cops_agent_status_label(a), error = function(e) NULL)
    if (is.null(label)) {           # helper failure — keep last known state
      if (!is.null(prev[[id]])) state[[id]] <- prev[[id]]
      next
    }
    cur <- switch(label,
      Offline = "offline",
      Stale = "stale",
      Retired =, `No Agent` =, `Enrollment Pending` = "",
      "ok")
    if (!nzchar(cur)) next          # excluded label — never tracked
    state[[id]] <- list(state = cur, host = name)
    p <- prev[[id]]
    p_state <- if (is.list(p)) cops_or_dash(p$state, "")
      else cops_or_dash(p, "")
    if (!nzchar(p_state)) {
      # Baseline seed — never alert on first observation.  An "ok" seed still
      # attempts recovery so an orphaned OPEN incident closes cleanly.
      if (identical(cur, "ok")) {
        rec <- tryCatch(cops_notify_event_recovery(
          cops_notify_event_fingerprint("AGENT", "AGENT_OFFLINE", name),
          paste0(name, " agent heartbeat resumed"), con),
          error = function(e) cops_swallow_log("notify event recovery", e))
        if (!is.null(rec)) {
          rec$asset_id <- id; rec$agent_id <- cops_or_dash(a$agent_id, "")
          rec$agent_last_seen <- cops_or_dash(a$last_seen, "")
          rec$agent_offline_sec <- thresholds$offline_sec
          rec$profile <- cops_or_dash(a$profile, "")
          events <- c(events, list(rec))
        }
      }
      next
    }
    if (identical(p_state, cur)) next
    # A rename moves the fingerprint: the incident tracked under the old
    # hostname closes so the same asset cannot carry two open incidents.
    p_host <- cops_or_dash(if (is.list(p)) p$host else "", "")
    if (nzchar(p_host) && !identical(tolower(p_host), tolower(name))) {
      tryCatch(cops_notify_resolve_event(
        cops_notify_event_fingerprint("AGENT", "AGENT_OFFLINE", p_host), con),
        error = function(e) cops_swallow_log("notify resolve rename", e))
    }
    if (identical(cur, "offline") && under_maintenance(name)) {
      # Freeze the tracked state while maintenance covers the node: the alert
      # stays armed so a heartbeat that never resumes still fires the
      # ok -> offline edge once the window closes.
      state[[id]] <- p
      next
    }
    if (identical(cur, "offline")) {
      seen_time <- cops_registry_time(a$last_seen)
      age_secs <- if (is.na(seen_time)) NA_real_
        else as.numeric(difftime(Sys.time(), seen_time, units = "secs"))
      ev <- cops_notify_event(
        event_type = "AGENT_OFFLINE", category = "AGENT",
        severity = "WARNING", status = "OPEN",
        summary = paste0(name, " agent is offline"),
        details = sprintf(
          "Agent heartbeat is %s — beyond the %ds offline threshold.",
          if (is.na(age_secs)) "unavailable"
            else paste0(cops_notify_duration_text(age_secs), " old"),
          thresholds$offline_sec),
        hostname = name, cluster = cops_or_dash(a$cluster, ""),
        rack = cops_or_dash(a$rack, ""),
        current_value = "offline", previous_value = p_state,
        recommendation = paste(
          "Check the node and the cops-agent service —",
          "registry heartbeats stopped."),
        metadata = list(condition = "agent_offline", asset_id = id,
                        agent_id = cops_or_dash(a$agent_id, ""),
                        profile = cops_or_dash(a$profile, ""),
                        last_heartbeat = cops_or_dash(a$last_seen, ""),
                        offline_threshold_sec = thresholds$offline_sec))
      ev$component <- "agent"
      ev$asset_id <- id
      ev$agent_id <- cops_or_dash(a$agent_id, "")
      ev$agent_last_seen <- cops_or_dash(a$last_seen, "")
      ev$agent_offline_sec <- thresholds$offline_sec
      ev$profile <- cops_or_dash(a$profile, "")
      events <- c(events, list(ev))
    } else if (identical(cur, "ok")) {
      rec <- tryCatch(cops_notify_event_recovery(
        cops_notify_event_fingerprint("AGENT", "AGENT_OFFLINE", name),
        paste0(name, " agent heartbeat resumed"), con),
        error = function(e) cops_swallow_log("notify event recovery", e))
      if (!is.null(rec)) {
        rec$asset_id <- id; rec$agent_id <- cops_or_dash(a$agent_id, "")
        rec$agent_last_seen <- cops_or_dash(a$last_seen, "")
        rec$agent_offline_sec <- thresholds$offline_sec
        rec$profile <- cops_or_dash(a$profile, "")
        events <- c(events, list(rec))
      }
    }
    # cur == "stale": record only — the next transition decides.
  }
  # Tracked assets that became excluded or vanished: drop the state and
  # silently resolve an open incident (no mail — decommissioned never alerts).
  for (id in setdiff(names(prev), names(state))) {
    host <- cops_or_dash(if (is.list(prev[[id]])) prev[[id]]$host else "", "")
    if (!nzchar(host)) next
    tryCatch(cops_notify_resolve_event(
      cops_notify_event_fingerprint("AGENT", "AGENT_OFFLINE", host), con),
      error = function(e) cops_swallow_log("notify resolve drop", e))
  }
  list(events = events, state = state)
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

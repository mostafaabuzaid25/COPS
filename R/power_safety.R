# =============================================================================
# power_safety.R — fail-closed policy for all state-changing BMC operations
# =============================================================================

cops_power_denied <- function(reason, message, node = "", evidence_id = "") {
  list(allowed = FALSE, reason = reason, message = message,
       node = node, evidence_id = evidence_id)
}

cops_power_timestamp <- function(value) {
  if (is.null(value) || length(value) != 1L) return(NA_real_)
  value <- as.character(value)[1L]
  if (!nzchar(value)) return(NA_real_)
  parsed <- suppressWarnings(as.POSIXct(value, tz = "UTC",
    tryFormats = c("%Y-%m-%dT%H:%M:%OSZ", "%Y-%m-%dT%H:%M:%OS%z",
                   "%Y-%m-%d %H:%M:%OS %Z", "%Y-%m-%d %H:%M:%OS")))
  as.numeric(parsed)
}

cops_power_evidence_id <- function(node) {
  slurm <- if (is.list(node$slurm)) node$slurm else list()
  source <- if (is.list(node$sources$slurm)) node$sources$slurm else list()
  fields <- list(
    hostname = cops_or_dash(node$hostname, cops_or_dash(node$node, "")),
    source_state = cops_or_dash(slurm$source_state, cops_or_dash(source$state, "")),
    status = cops_or_dash(slurm$status, ""),
    state = cops_or_dash(slurm$state, ""),
    state_base = cops_or_dash(slurm$state_base, ""),
    active_jobs = slurm$active_jobs,
    safe_for_maintenance = identical(slurm$safe_for_maintenance, TRUE),
    collected_at = cops_or_dash(slurm$collected_at, cops_or_dash(source$collected_at, ""))
  )
  paste0("pwr_", digest::digest(fields, algo = "sha256", serialize = TRUE))
}

#' Evaluate the maintenance evidence attached to one current node record.
#'
#' Compute-node power is permitted only after Slurm reports an explicit,
#' completed drain with zero jobs and fresh successful source evidence.
#' Configured scheduler/control-plane hosts are deliberately denied: they do
#' not have equivalent independent maintenance evidence in COPS.
cops_power_interlock <- function(node, now = as.numeric(Sys.time()), max_age = NULL,
                                 oob = FALSE) {
  if (!is.list(node)) {
    return(cops_power_denied("missing_node", "Current node evidence is unavailable."))
  }
  hostname <- tolower(cops_or_dash(node$hostname, cops_or_dash(node$node, "")))
  if (!nzchar(hostname)) {
    return(cops_power_denied("missing_identity", "Current node identity is unavailable."))
  }
  evidence_id <- cops_power_evidence_id(node)
  if (isTRUE(tryCatch(cops_is_head_node(hostname), error = function(e) FALSE))) {
    return(cops_power_denied(
      "control_plane_node",
      "COPS does not power configured scheduler or login hosts; use the approved out-of-band maintenance procedure.",
      hostname, evidence_id))
  }

  slurm <- if (is.list(node$slurm)) node$slurm else list()
  source <- if (is.list(node$sources$slurm)) node$sources$slurm else list()
  source_states <- tolower(c(
    cops_or_dash(slurm$source_state, ""),
    cops_or_dash(source$state, "")
  ))
  source_states <- source_states[nzchar(source_states)]
  status <- tolower(cops_or_dash(slurm$status, ""))
  trusted <- length(source_states) > 0L &&
    all(source_states == "collected") && status %in% c("ok", "collected")

  collected_at <- cops_or_dash(slurm$collected_at, cops_or_dash(source$collected_at, ""))
  observed <- cops_power_timestamp(collected_at)
  now <- as.numeric(now)
  if (is.null(max_age)) {
    max_age <- if (exists("cops_source_max_age", mode = "function"))
      tryCatch(cops_source_max_age("slurm"), error = function(e) 120) else 120
  }
  max_age <- suppressWarnings(as.numeric(max_age))
  if (!is.finite(max_age) || max_age < 1) max_age <- 120
  age <- now - observed
  fresh <- is.finite(observed) && is.finite(age) && age >= -30 && age <= max_age

  jobs <- suppressWarnings(as.numeric(slurm$active_jobs))
  jobs_ok <- length(jobs) == 1L && is.finite(jobs) && jobs == 0 && jobs == floor(jobs)
  jobs_clear <- jobs_ok && length(node$jobs) == 0L
  maint_ok <- identical(slurm$safe_for_maintenance, TRUE)

  state_values <- c(slurm$state, slurm$state_base, unlist(slurm$state_flags, use.names = FALSE),
                    source$data$state_raw, source$data$node_state)
  state_text <- toupper(paste(as.character(state_values), collapse = "+"))
  drain_ok <- nzchar(state_text) && !grepl("DRAINING", state_text, fixed = TRUE) &&
    grepl("(^|[+,_[:space:]-])DRAIN(ED)?($|[+,_[:space:]-])", state_text, perl = TRUE)
  dead_ok <- grepl(
    "(^|[+,_[:space:]-])(DOWN|NOT_RESPONDING|NOTRESPONDING|NO_RESPOND|DEAD|FAIL|FAILED|UNREACH|UNKNOWN|POWERED_DOWN|POWER_DOWN)($|[+,_[:space:]-])",
    state_text, perl = TRUE)

  # Dead-node recovery: when the scheduler itself is unreachable its evidence
  # ages out and pure fail-closed locks power forever on a node that only
  # needs a cycle.  A stale LAST-GOOD report remains authority only when it
  # is self-confirming: DRAIN (sticky — no new allocations can land), a
  # DOWN/NOT_RESPONDING-family state (the node cannot run jobs), zero jobs,
  # and safe_for_maintenance.  Evidence that never collected, or whose last
  # report shows a node alive enough to hold work, stays locked.  The
  # recovery horizon bounds that authority (≈4 weeks at the 600s window).
  recovery <- FALSE
  if (!trusted || !fresh) {
    recovery_max_age <- max(max_age * 48, 86400 * 7)
    last_good <- status %in% c("ok", "collected") &&
      is.finite(observed) && is.finite(age) && age >= -30 &&
      age <= recovery_max_age
    if (last_good && jobs_clear && maint_ok && drain_ok && dead_ok) {
      recovery <- TRUE
    } else if (!trusted) {
      return(cops_power_denied(
        "scheduler_untrusted",
        "Power is locked because successful current Slurm evidence is unavailable.",
        hostname, evidence_id))
    } else {
      return(cops_power_denied(
        "scheduler_stale",
        "Power is locked because Slurm maintenance evidence is missing, stale, or has an invalid timestamp.",
        hostname, evidence_id))
    }
  }

  if (!jobs_ok) {
    return(cops_power_denied(
      "jobs_not_zero",
      "Power is locked until Slurm reports exactly zero active jobs.",
      hostname, evidence_id))
  }
  if (length(node$jobs) > 0L) {
    return(cops_power_denied(
      "contradictory_jobs",
      "Power is locked because scheduler job records contradict the zero-job summary.",
      hostname, evidence_id))
  }
  if (!maint_ok) {
    return(cops_power_denied(
      "maintenance_not_safe",
      "Power is locked because Slurm has not marked the node safe for maintenance.",
      hostname, evidence_id))
  }

  if (!drain_ok) {
    return(cops_power_denied(
      "not_drained",
      "Power is locked until the node reaches an explicit DRAINED state.",
      hostname, evidence_id))
  }

  # Transport check.  Production plane: the chassis power command is an
  # OOB control operation — `ipmipower` over remote IPMI 2.0 LAN to the
  # bound BMC (oob = TRUE), gated on a verified BMC endpoint + bound
  # credential + enabled provider (metadata-only — NEVER probes the BMC).
  # The non-OOB branch is the legacy pre-migration agent path, retained
  # only for shadow/disabled collection mode; it requires the agent up.
  # Every other interlock (fresh Slurm evidence, DRAINED, zero jobs, not
  # a control-plane node) applies identically to both planes.
  ssh <- if (is.list(node$ssh)) node$ssh else list()
  agent_up <- isTRUE(ssh$reachable) ||
    tolower(cops_or_dash(ssh$status, "")) %in% c("reachable", "collected", "partial")
  if (!isTRUE(oob) && !agent_up) {
    return(cops_power_denied(
      "agent_offline",
      "Power is unavailable: the Target Agent is offline and no out-of-band FreeIPMI path was selected for this action.",
      hostname, evidence_id))
  }
  if (isTRUE(oob)) {
    oob_ok <- exists("cops_oob_transport_available", mode = "function") &&
      isTRUE(tryCatch(cops_oob_transport_available(hostname),
                     error = function(e) FALSE))
    if (!oob_ok) {
      return(cops_power_denied(
        "oob_not_configured",
        "OOB power is unavailable: no verified BMC endpoint or credential is bound to this asset, or the FreeIPMI provider is disabled.",
        hostname, evidence_id))
    }
  }

  if (isTRUE(recovery)) {
    list(allowed = TRUE, reason = "dead_node_recovery",
         message = paste0(
           "Scheduler evidence is stale or unreachable; the last-good report shows ",
           "DRAINED with zero jobs and the node down/not responding. ",
           "Power unlocked for dead-node recovery."),
         node = hostname, evidence_id = evidence_id, observed_at = collected_at,
         age_seconds = age, recovery = TRUE)
  } else {
    list(allowed = TRUE, reason = "maintenance_verified",
         message = "Fresh Slurm evidence confirms DRAINED with zero active jobs.",
         node = hostname, evidence_id = evidence_id, observed_at = collected_at,
         age_seconds = age)
  }
}

#' Resolve and validate one node exclusively from the live collector snapshot.
cops_power_live_decision <- function(node, now = as.numeric(Sys.time()), max_age = NULL,
                                     oob = FALSE) {
  clean <- tryCatch(cops_validate_node(node), error = function(e) NULL)
  if (is.null(clean)) return(cops_power_denied("invalid_node", "Invalid node name."))
  if (isTRUE(cops_cache_time_machine_active())) {
    return(cops_power_denied(
      "time_machine_active",
      "Power is locked while Time Machine is active. Return to LIVE and re-open the action.", clean))
  }
  data <- cops_cache_read_live()
  if (is.null(data) || !is.list(data$nodes)) {
    return(cops_power_denied("live_snapshot_missing", "The live collector snapshot is unavailable.", clean))
  }
  key <- cops_resolve_node(clean, data$nodes)
  if (is.null(key)) {
    return(cops_power_denied("untrusted_node", "Node is not present in the current trusted inventory.", clean))
  }
  decision <- cops_power_interlock(data$nodes[[key]], now = now, max_age = max_age,
                                   oob = oob)
  decision$node <- key
  decision
}

cops_power_confirmation_create <- function(node, cmd, actor = "", now = as.numeric(Sys.time()),
                                           oob = FALSE) {
  if (!cmd %in% c("on", "off", "reset", "cycle")) {
    return(cops_power_denied("invalid_command", "Invalid power command.", node))
  }
  decision <- cops_power_live_decision(node, now = now, oob = oob)
  if (!isTRUE(decision$allowed)) return(decision)
  list(allowed = TRUE, type = "power", cmd = cmd, node = decision$node,
       evidence_id = decision$evidence_id, requested_at = as.numeric(now),
       requested_by = actor, oob = isTRUE(oob),
       nonce = sodium::bin2hex(openssl::rand_bytes(32)))
}

cops_power_confirmation_validate <- function(action, current_node = NULL,
                                             actor = "", now = as.numeric(Sys.time()),
                                             max_age = 60) {
  if (!is.list(action) || !identical(action$type, "power") ||
      !action$cmd %in% c("on", "off", "reset", "cycle") ||
      !is.character(action$nonce) || length(action$nonce) != 1L ||
      !grepl("^[a-f0-9]{64}$", action$nonce) ||
      !identical(as.character(action$requested_by), as.character(actor))) {
    return(cops_power_denied("invalid_confirmation", "Power confirmation is invalid or no longer belongs to this session."))
  }
  age <- as.numeric(now) - suppressWarnings(as.numeric(action$requested_at))
  if (!is.finite(age) || age < 0 || age > max_age) {
    return(cops_power_denied("confirmation_expired", "Power confirmation expired; request the action again.", action$node))
  }
  if (!is.null(current_node) && !identical(as.character(current_node), as.character(action$node))) {
    return(cops_power_denied("target_changed", "Selected node changed after the power request; action cancelled.", action$node))
  }
  decision <- cops_power_live_decision(action$node, now = now,
                                       oob = isTRUE(action$oob))
  if (!isTRUE(decision$allowed)) return(decision)
  if (!identical(decision$evidence_id, action$evidence_id)) {
    return(cops_power_denied("evidence_changed", "Maintenance evidence changed; review the live state and request power again.", action$node,
                             decision$evidence_id))
  }
  decision
}

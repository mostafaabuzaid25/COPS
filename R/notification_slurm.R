# R/notification_slurm.R — deterministic Slurm node-state classification
#
# The collector reports a display label ("IDLE+DRAIN", "DRAINED$",
# "MIXED-") plus, when available, structured state_base/state_flags.
# This module parses the label token-wise (never by substring) and maps
# a state transition to one condition so the diff engine can decide
# between an incident, an activity record, or no event at all.

COPS_SLURM_BASE_STATES <- c(
  "ALLOCATED", "COMPLETING", "DOWN", "DRAINED", "DRAINING",
  "ERROR", "FAIL", "FAILING", "FUTURE", "IDLE", "MIXED", "PLANNED",
  "RESERVED", "UNKNOWN"
)

# sinfo suffix symbols: * not responding, ~ powered off, # powering up,
# % powering down, ! pending power down, $ maintenance reservation,
# @ pending reboot.
COPS_SLURM_SYMBOL_FLAGS <- c(
  "*" = "NOT_RESPONDING",
  "~" = "POWERED_DOWN",
  "#" = "POWERING_UP",
  "%" = "POWERING_DOWN",
  "!" = "POWER_DOWN",
  "$" = "MAINTENANCE",
  "@" = "REBOOT_REQUESTED"
)

cops_notify_slurm_policy <- function() {
  cops_notify_config_refresh()
  COPS_NOTIFICATION_CFG$slurm %||% COPS_NOTIFICATION_DEFAULTS$slurm
}

#' Parse a raw Slurm state label into a canonical (base, flags, label).
#' `flags` may be a character vector of flag tokens or the node's whole
#' `slurm` list — structured state_base/state_flags then take precedence
#' over the display label, and reason metadata is carried through for
#' the classifier.  Never substring-matches.
cops_notify_slurm_parse <- function(raw, flags = NULL) {
  extra <- list()
  flag_vec <- character()
  structured_base <- ""
  if (is.list(flags)) {
    structured_base <- cops_or_dash(flags$state_base, "")
    flag_vec <- as.character(flags$state_flags %||% character())
    extra$reason_set_by <- cops_or_dash(flags$reason_set_by, "")
    extra$reason_set_at <- cops_or_dash(flags$reason_set_at, "")
    extra$safe_for_maintenance <- isTRUE(flags$safe_for_maintenance)
  } else if (!is.null(flags)) {
    flag_vec <- as.character(flags)
  }

  raw_txt <- trimws(toupper(cops_or_dash(raw, "")))
  base <- NULL
  local_flags <- character()
  if (nzchar(structured_base)) {
    base <- toupper(trimws(as.character(structured_base)[1]))
    if (!base %in% COPS_SLURM_BASE_STATES) base <- "UNKNOWN"
  } else if (!nzchar(raw_txt) || raw_txt %in% c("MISSING", "NOT_CONFIGURED", "UNKNOWN")) {
    base <- "UNKNOWN"
  } else {
    tokens <- trimws(strsplit(raw_txt, "+", fixed = TRUE)[[1]])
    tokens <- tokens[nzchar(tokens)]
    first <- if (length(tokens)) tokens[1] else ""
    if (identical(first, "MIXED-")) {
      # Collector shorthand for a partially-planned node.
      base <- "MIXED"
      local_flags <- "PLANNED"
    } else {
      syms <- character()
      repeat {
        if (!nzchar(first)) break
        last <- substr(first, nchar(first), nchar(first))
        if (!(last %in% names(COPS_SLURM_SYMBOL_FLAGS))) break
        syms <- c(unname(COPS_SLURM_SYMBOL_FLAGS[[last]]), syms)
        first <- substr(first, 1L, nchar(first) - 1L)
      }
      base <- if (nzchar(first) && first %in% COPS_SLURM_BASE_STATES) first else "UNKNOWN"
      if (identical(first, "MIXED-")) local_flags <- "PLANNED"
      local_flags <- c(syms, local_flags)
    }
    if (length(tokens) > 1L) local_flags <- c(local_flags, tokens[-1])
  }

  fl <- toupper(trimws(c(local_flags, flag_vec)))
  fl <- sort(unique(fl[nzchar(fl)]))
  label <- paste(c(base, fl), collapse = "+")
  c(list(raw = cops_or_dash(raw, ""), base = base, flags = fl, label = label), extra)
}

#' Classify a parsed state into a notification condition.  Deterministic
#' first-match ordering; the caller decides what to do with `incident`.
cops_notify_slurm_classify <- function(parsed, reason = "",
                                      policy = cops_notify_slurm_policy()) {
  flags <- parsed$flags %||% character()
  base <- cops_or_dash(parsed$base, "UNKNOWN")
  reason <- cops_or_dash(reason, "")
  result <- function(condition, severity, incident, tone, event_type,
                     summary_verb, recommendation) {
    list(condition = condition, severity = severity, incident = incident,
         tone = tone, event_type = event_type, summary_verb = summary_verb,
         recommendation = recommendation)
  }
  incident_ev <- "SLURM_NODE_STATE"
  activity_ev <- "SLURM_NODE_ACTIVITY"

  # Maintenance context: an explicit flag, an operator reason matching the
  # configured patterns, or a fully-drained node flagged safe by the
  # collector with an operator-set reason.
  maintenance_ctx <- "MAINTENANCE" %in% flags
  if (!maintenance_ctx && nzchar(reason)) {
    patterns <- as.character(unlist(policy$maintenance_reason_patterns %||% character(),
      use.names = FALSE))
    patterns <- patterns[nzchar(patterns)]
    maintenance_ctx <- length(patterns) > 0L && any(vapply(patterns,
      function(p) isTRUE(grepl(p, reason, ignore.case = TRUE)), logical(1)))
  }
  if (!maintenance_ctx && isTRUE(parsed$safe_for_maintenance) &&
      nzchar(cops_or_dash(parsed$reason_set_by, ""))) {
    maintenance_ctx <- TRUE
  }

  # 1. Unreadable state: never opens or recovers an incident.
  if (identical(base, "UNKNOWN") || "INVALID_REG" %in% flags) {
    return(result("data_quality", "WARNING", FALSE, "data_quality", incident_ev,
      "state unreadable",
      "Inspect the collection path; the Slurm state could not be classified."))
  }
  # 2. Not responding to slurmctld (with a live base state).
  if ("NOT_RESPONDING" %in% flags && !identical(base, "DOWN")) {
    return(result("unresponsive", "WARNING", TRUE, "warning", incident_ev,
      "not responding",
      "Node is not responding to slurmctld; check slurmd, network, and node health."))
  }
  # 3. Hard failure.
  if (base %in% c("DOWN", "FAIL")) {
    if (maintenance_ctx) {
      return(result("maintenance", "INFO", TRUE, "maintenance", incident_ev,
        "entered maintenance drain",
        "Scheduled maintenance in progress; no action required."))
    }
    return(result("down", "CRITICAL", TRUE, "critical", incident_ev,
      "is down",
      "Investigate the down reason before returning the node to service."))
  }
  # 4. Failing.
  if (base %in% c("FAILING", "ERROR")) {
    return(result("failing", "HIGH", TRUE, "high", incident_ev,
      "is failing",
      "Check the Slurm reason, SEL log, and node health; the node is failing."))
  }
  # 5. Drain states.
  if (base %in% c("DRAINING", "DRAINED") || "DRAIN" %in% flags) {
    if (maintenance_ctx) {
      return(result("maintenance", "INFO", TRUE, "maintenance", incident_ev,
        "entered maintenance drain",
        "Scheduled maintenance in progress; no action required."))
    }
    return(result("drain", "WARNING", TRUE, "warning", incident_ev,
      "drained",
      "Review the drain reason, then resume the node when clear."))
  }
  # 6. Power transitions (power-saving, boot, reboot).
  if (any(c("POWERED_DOWN", "POWERING_DOWN", "POWER_DOWN", "POWERING_UP",
            "REBOOT_REQUESTED", "REBOOT_ISSUED") %in% flags) ||
      identical(base, "FUTURE")) {
    return(result("power_activity", "INFO", FALSE, "info", activity_ev,
      "power state changed to",
      "Power transition in progress; monitor until the node settles."))
  }
  # 7. Planned allocation (backfill).
  if ("PLANNED" %in% flags || identical(base, "PLANNED")) {
    return(result("planned", "INFO", FALSE, "info", activity_ev,
      "entered planned allocation",
      "Planned allocation change; no action required."))
  }
  # 8. Reservation.
  if ("RESERVED" %in% flags || identical(base, "RESERVED")) {
    if ("MAINTENANCE" %in% flags || maintenance_ctx) {
      return(result("maintenance", "INFO", FALSE, "maintenance", activity_ev,
        "reserved for maintenance",
        "Maintenance reservation active; no action required."))
    }
    return(result("reserved", "INFO", FALSE, "info", activity_ev,
      "reserved",
      "Node is reserved; no action required."))
  }
  # 9. Healthy bases with no incident flags.
  if (base %in% c("IDLE", "ALLOCATED", "MIXED", "COMPLETING") &&
      !"DRAIN" %in% flags) {
    # Only the explicit flag counts here: a reason string left over from a
    # cleared drain must never stop a healthy node from recovering.
    if ("MAINTENANCE" %in% flags) {
      return(result("maintenance", "INFO", FALSE, "maintenance", activity_ev,
        "reserved for maintenance",
        "Maintenance reservation active; no action required."))
    }
    return(result("healthy", "INFO", FALSE, "recovered", incident_ev,
      "back to",
      "No action required."))
  }
  # Unrecognized combination: record nothing, touch no incident.
  result("data_quality", "WARNING", FALSE, "data_quality", incident_ev,
    "state unreadable",
    "Inspect the collection path; the Slurm state could not be classified.")
}

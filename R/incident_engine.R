# R/incident_engine.R — deterministic persistent infrastructure incident state

cops_incident_time <- function(value) {
  parsed <- cops_notify_parse_time(value)
  if (is.na(parsed)) as.POSIXct(NA) else parsed
}

cops_incident_observation <- function(rule, hostname, node, data, registry,
                                      now = Sys.time()) {
  condition_type <- cops_or_dash(rule$condition_type, "metric_threshold")
  if (identical(condition_type, "service_availability")) {
    node_state <- cops_service_node_collection_state(node)
    if (!identical(node_state, "COLLECTABLE")) {
      return(list(available = FALSE, status = node_state, value = node_state,
        raw = node_state, unit = "", suppressed = TRUE,
        reason = "Dependent service check suppressed by node availability"))
    }
    service <- cops_or_dash(rule$service_name, "")
    snapshot <- data$meta$service_status %||% list()
    generated <- cops_incident_time(snapshot$generated_at)
    age <- as.numeric(difftime(now, generated, units = "secs"))
    if (is.na(generated) || age < -60 || age > COPS_SERVICE_STATUS_MAX_AGE_SECONDS) {
      return(list(available = FALSE, status = "COLLECTION_STALE", value = "COLLECTION_STALE",
        raw = "COLLECTION_STALE", unit = "", suppressed = TRUE,
        reason = "Watched-service snapshot is stale"))
    }
    record <- snapshot$nodes[[hostname]][[service]] %||% NULL
    if (is.null(record)) {
      return(list(available = FALSE, status = "UNKNOWN", value = "UNKNOWN",
        raw = "UNKNOWN", unit = "", suppressed = FALSE,
        reason = "Service status was not collected"))
    }
    normalized <- toupper(cops_or_dash(record$normalized_state, "UNKNOWN"))
    collection_status <- toupper(cops_or_dash(record$collection_status, "UNKNOWN"))
    available <- identical(collection_status, "COLLECTED") &&
      !normalized %in% c("UNKNOWN", "NODE_UNREACHABLE", "COLLECTION_STALE")
    list(available = available, status = normalized, value = normalized, raw = normalized,
      unit = "", suppressed = normalized %in% c("NODE_UNREACHABLE", "COLLECTION_STALE"),
      reason = if (available) "" else paste("Service state", normalized), record = record)
  } else {
    metric <- cops_rule_extract_metric(node, rule$metric, data$nodes, data$meta, registry)
    ok <- !is.null(metric) && identical(cops_or_dash(metric$status, "unknown"), "ok") &&
      length(metric$value) == 1L && !is.na(metric$value)
    list(available = ok, status = if (ok) "COLLECTED" else toupper(cops_or_dash(metric$status, "UNKNOWN")),
      value = metric$value, raw = metric$raw, unit = metric$unit,
      suppressed = FALSE, reason = if (ok) "" else "Metric telemetry unavailable")
  }
}

cops_incident_condition_met <- function(rule, observation) {
  if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")) {
    return(!identical(toupper(cops_or_dash(observation$value, "UNKNOWN")),
                      toupper(cops_or_dash(rule$service_expected_state, "RUNNING"))))
  }
  isTRUE(cops_rule_eval_condition(observation$value, rule$operator,
                                  rule$threshold, rule$threshold2))
}

cops_incident_recovery_met <- function(rule, observation) {
  if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")) {
    return(identical(toupper(cops_or_dash(observation$value, "UNKNOWN")),
                     toupper(cops_or_dash(rule$service_expected_state, "RUNNING"))))
  }
  if (isTRUE(as.integer(rule$recovery_enabled %||% 0L) == 1L) &&
      nzchar(cops_or_dash(rule$recovery_threshold, ""))) {
    return(isTRUE(cops_rule_eval_condition(observation$value,
      cops_or_dash(rule$recovery_operator, "<"), rule$recovery_threshold)))
  }
  !cops_incident_condition_met(rule, observation)
}

# Read-only preview used by the administrator UI. It evaluates current cached
# evidence without writing state, transitions, incidents, events, or outbox.
cops_rule_preview_current <- function(rule, data, con = NULL, now = Sys.time()) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  nodes <- data$nodes %||% list()
  registry <- data$meta$metric_registry %||% cops_metric_registry(data)
  observed_hosts <- NULL
  if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability") &&
      identical(cops_or_dash(rule$service_expectation, "selected_scope"), "observed")) {
    observed_hosts <- cops_service_catalog_coverage(rule, data, con)$hosts
  }
  excluded <- cops_rule_scope_exclusions(nodes)
  rows <- lapply(names(nodes), function(hostname) {
    if (hostname %in% excluded) return(NULL)
    node <- nodes[[hostname]]
    if (!cops_rule_node_in_scope(node, rule, nodes)) return(NULL)
    if (!is.null(observed_hosts) && !(hostname %in% observed_hosts)) return(NULL)
    observation <- cops_incident_observation(rule, hostname, node, data, registry, now)
    result <- if (isTRUE(observation$suppressed)) "SUPPRESSED" else if (!isTRUE(observation$available)) {
      "UNKNOWN"
    } else if (cops_incident_condition_met(rule, observation)) "WOULD TRIGGER" else "HEALTHY"
    data.frame(Hostname = hostname, Observed = cops_or_dash(observation$raw, "UNKNOWN"),
      Result = result, Detail = cops_or_dash(observation$reason, "Current cached observation"),
      stringsAsFactors = FALSE)
  })
  rows <- Filter(Negate(is.null), rows)
  if (!length(rows)) return(data.frame(Hostname = character(), Observed = character(),
    Result = character(), Detail = character(), stringsAsFactors = FALSE))
  do.call(rbind, rows)
}

cops_incident_upsert <- function(incident_id, rule, hostname, state, now,
                                 con, metadata = list()) {
  now_text <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "INSERT INTO notification_incidents (
       incident_id, rule_id, hostname, condition_type, state, opened_at,
       last_seen, resolved_at, notification_count, recovery_count,
       escalation_count, metadata
     ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
     ON CONFLICT(incident_id) DO UPDATE SET state=excluded.state,
       last_seen=excluded.last_seen,
       resolved_at=coalesce(excluded.resolved_at, notification_incidents.resolved_at),
       metadata=excluded.metadata",
    params = list(incident_id, rule$rule_id, hostname,
      cops_or_dash(rule$condition_type, "metric_threshold"), state, now_text,
      now_text, if (state == "RESOLVED") now_text else NA_character_, 0L, 0L, 0L,
      as.character(jsonlite::toJSON(metadata, auto_unbox = TRUE, null = "null"))))
  invisible(incident_id)
}

cops_incident_transition <- function(rule, hostname, node, observation,
                                     transition, incident_id, now, con,
                                     notify = TRUE, recipient_group = NULL) {
  cops_rule_transition_add(rule, hostname, node, transition,
    observation$raw, observation$unit, incident_id, FALSE, now, con,
    notify = notify, notification_kind = transition,
    recipient_group = recipient_group)
}

cops_incident_missing <- function(rule, hostname, node, observation, state,
                                  fingerprint, now, con) {
  now_text <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  if (isTRUE(observation$suppressed)) {
    cops_rule_set_state(rule$rule_id, hostname, list(
      lifecycle_state = "SUPPRESSED", suppressed_reason = observation$reason,
      pending_since = NULL, recovering_since = NULL,
      triggered_at = if (isTRUE(as.integer(state$active %||% 0L) == 1L)) state$triggered_at else NULL,
      last_value = observation$raw, last_evaluated = now_text,
      last_observed_state = observation$status, fingerprint = fingerprint), con)
    return(invisible("SUPPRESSED"))
  }
  policy <- cops_or_dash(rule$missing_data_policy, "mark_unknown")
  if (identical(policy, "ignore")) {
    cops_rule_set_state(rule$rule_id, hostname, list(last_evaluated = now_text,
      pending_since = NULL, recovering_since = NULL,
      triggered_at = if (isTRUE(as.integer(state$active %||% 0L) == 1L)) state$triggered_at else NULL,
      last_observed_state = observation$status, fingerprint = fingerprint), con)
    return(invisible("IGNORED"))
  }
  missing_since <- if (!is.null(state)) cops_incident_time(state$missing_since) else as.POSIXct(NA)
  if (is.na(missing_since)) missing_since <- now
  already_unknown <- !is.null(state) && identical(cops_or_dash(state$lifecycle_state, ""), "UNKNOWN")
  incident_id <- if (!is.null(state)) cops_or_dash(state$active_incident_id, "") else ""
  notify <- policy %in% c("warning", "data_quality_incident") && !already_unknown
  if (!nzchar(incident_id)) incident_id <- cops_rule_transition_id("INC")
  if (notify) {
    cops_incident_upsert(incident_id, rule, hostname, "UNKNOWN", now, con,
      list(reason = observation$reason, data_quality = TRUE))
    cops_incident_transition(rule, hostname, node, observation, "UNKNOWN",
      incident_id, now, con, notify = TRUE)
  }
  cops_rule_set_state(rule$rule_id, hostname, list(
    lifecycle_state = "UNKNOWN", missing_since = format(missing_since, "%Y-%m-%dT%H:%M:%S%z"),
    pending_since = NULL, recovering_since = NULL,
    triggered_at = if (isTRUE(as.integer(state$active %||% 0L) == 1L)) state$triggered_at else NULL,
    suppressed_reason = NULL, last_value = observation$raw,
    last_evaluated = now_text, last_observed_state = observation$status,
    fingerprint = fingerprint,
    active_incident_id = if (notify || nzchar(cops_or_dash(state$active_incident_id, ""))) incident_id else NULL), con)
  invisible("UNKNOWN")
}

cops_incident_evaluate_rule <- function(rule, data, con = NULL, now = Sys.time()) {
  if (!isTRUE(as.integer(rule$enabled) == 1L)) return(invisible(NULL))
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  nodes <- data$nodes %||% list()
  registry <- data$meta$metric_registry %||% cops_metric_registry(data)
  now_text <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  observed_hosts <- NULL
  if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability") &&
      identical(cops_or_dash(rule$service_expectation, "selected_scope"), "observed")) {
    observed_hosts <- cops_service_catalog_coverage(rule, data, con)$hosts
  }

  excluded <- cops_rule_scope_exclusions(nodes)
  for (hostname in names(nodes)) {
    if (hostname %in% excluded) next
    node <- nodes[[hostname]]
    if (!cops_rule_node_in_scope(node, rule, nodes)) next
    if (!is.null(observed_hosts) && !(hostname %in% observed_hosts)) next
    fingerprint <- cops_rule_fingerprint(rule, hostname)
    state <- cops_rule_get_state(rule$rule_id, hostname, con)
    if (!is.null(state) && !identical(cops_or_dash(state$fingerprint, ""), fingerprint)) state <- NULL
    observation <- cops_incident_observation(rule, hostname, node, data, registry, now)
    if (!isTRUE(observation$available)) {
      cops_incident_missing(rule, hostname, node, observation, state, fingerprint, now, con)
      next
    }

    # A verified observation resolves a data-quality-only incident without
    # manufacturing a service recovery notification.
    if (!is.null(state) && cops_or_dash(state$lifecycle_state, "") %in% c("UNKNOWN", "SUPPRESSED") &&
        !isTRUE(as.integer(state$active %||% 0L) == 1L)) {
      dq_incident <- cops_or_dash(state$active_incident_id, "")
      if (nzchar(dq_incident)) cops_incident_upsert(dq_incident, rule, hostname, "RESOLVED", now, con)
      state <- NULL
    }

    active <- !is.null(state) && isTRUE(as.integer(state$active %||% 0L) == 1L)
    condition_met <- cops_incident_condition_met(rule, observation)
    if (condition_met) {
      pending_since <- if (!is.null(state)) cops_incident_time(state$pending_since %||% state$triggered_at) else as.POSIXct(NA)
      if (is.na(pending_since)) pending_since <- now
      if (!active) {
        recovered_at <- if (!is.null(state)) cops_incident_time(state$recovered_at) else as.POSIXct(NA)
        cooldown <- as.numeric(rule$cooldown_seconds %||% 0L)
        cooldown_done <- is.na(recovered_at) || as.numeric(difftime(now, recovered_at, units = "secs")) >= cooldown
        qualified <- as.numeric(difftime(now, pending_since, units = "secs")) >=
          as.numeric(rule$duration %||% 0L)
        if (qualified && cooldown_done) {
          incident_id <- cops_rule_transition_id("INC")
          notify <- isTRUE(as.integer(rule$notify_on_trigger %||% 1L) == 1L)
          cops_incident_upsert(incident_id, rule, hostname, "FIRING", now, con,
            list(service = cops_or_dash(rule$service_name, ""), value = observation$raw))
          cops_incident_transition(rule, hostname, node, observation, "TRIGGERED",
            incident_id, now, con, notify = notify)
          cops_rule_set_state(rule$rule_id, hostname, list(
            triggered_at = format(pending_since, "%Y-%m-%dT%H:%M:%S%z"),
            pending_since = format(pending_since, "%Y-%m-%dT%H:%M:%S%z"),
            recovering_since = NULL, recovered_at = NULL, active = TRUE,
            active_incident_id = incident_id, lifecycle_state = "FIRING",
            last_notification_at = if (notify) now_text else NULL,
            repeat_count = 0L, escalated_at = NULL, suppressed_reason = NULL,
            missing_since = NULL, last_value = observation$raw,
            last_observed_state = observation$status, last_evaluated = now_text,
            fingerprint = fingerprint, severity = rule$severity), con)
          next
        }
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = format(pending_since, "%Y-%m-%dT%H:%M:%S%z"),
          pending_since = format(pending_since, "%Y-%m-%dT%H:%M:%S%z"),
          recovering_since = NULL, lifecycle_state = "PENDING", active = FALSE,
          suppressed_reason = NULL, missing_since = NULL, last_value = observation$raw,
          last_observed_state = observation$status, last_evaluated = now_text,
          fingerprint = fingerprint, severity = rule$severity), con)
        next
      }

      incident_id <- cops_or_dash(state$active_incident_id, "")
      cops_incident_upsert(incident_id, rule, hostname, "FIRING", now, con,
        list(service = cops_or_dash(rule$service_name, ""), value = observation$raw))
      last_notice <- cops_incident_time(state$last_notification_at)
      repeat_seconds <- as.numeric(rule$repeat_interval %||% 0L)
      if (repeat_seconds > 0L && (is.na(last_notice) ||
          as.numeric(difftime(now, last_notice, units = "secs")) >= repeat_seconds)) {
        cops_incident_transition(rule, hostname, node, observation, "REPEAT",
          incident_id, now, con, notify = TRUE)
        state$last_notification_at <- now_text
        state$repeat_count <- as.integer(state$repeat_count %||% 0L) + 1L
      }
      escalation_after <- as.numeric(rule$escalation_after_seconds %||% 0L)
      opened <- cops_incident_time(state$pending_since %||% state$triggered_at)
      should_escalate <- escalation_after > 0L && is.na(cops_incident_time(state$escalated_at)) &&
        !is.na(opened) && as.numeric(difftime(now, opened, units = "secs")) >= escalation_after
      if (should_escalate) {
        escalation_group <- cops_or_dash(rule$escalation_recipient_group, "")
        cops_incident_transition(rule, hostname, node, observation, "ESCALATED",
          incident_id, now, con, notify = nzchar(escalation_group),
          recipient_group = escalation_group)
        state$escalated_at <- now_text
      }
      cops_rule_set_state(rule$rule_id, hostname, list(
        lifecycle_state = "FIRING", recovering_since = NULL,
        last_notification_at = state$last_notification_at,
        repeat_count = state$repeat_count, escalated_at = state$escalated_at,
        suppressed_reason = NULL, missing_since = NULL, last_value = observation$raw,
        last_observed_state = observation$status, last_evaluated = now_text,
        fingerprint = fingerprint, severity = rule$severity), con)
      next
    }

    if (active) {
      if (!cops_incident_recovery_met(rule, observation)) {
        cops_rule_set_state(rule$rule_id, hostname, list(
          lifecycle_state = "FIRING", recovering_since = NULL,
          suppressed_reason = NULL, missing_since = NULL,
          last_value = observation$raw, last_observed_state = observation$status,
          last_evaluated = now_text, fingerprint = fingerprint), con)
        next
      }
      recovering_since <- cops_incident_time(state$recovering_since)
      if (is.na(recovering_since)) recovering_since <- now
      qualified <- as.numeric(difftime(now, recovering_since, units = "secs")) >=
        as.numeric(rule$recovery_duration %||% 0L)
      if (!qualified) {
        cops_rule_set_state(rule$rule_id, hostname, list(
          lifecycle_state = "RECOVERING",
          suppressed_reason = NULL, missing_since = NULL,
          recovering_since = format(recovering_since, "%Y-%m-%dT%H:%M:%S%z"),
          last_value = observation$raw, last_observed_state = observation$status,
          last_evaluated = now_text, fingerprint = fingerprint), con)
        next
      }
      incident_id <- cops_or_dash(state$active_incident_id, cops_rule_transition_id("INC"))
      notify <- isTRUE(as.integer(rule$notify_on_recovery %||% 1L) == 1L)
      cops_incident_transition(rule, hostname, node, observation, "RECOVERED",
        incident_id, now, con, notify = notify)
      cops_incident_upsert(incident_id, rule, hostname, "RESOLVED", now, con,
        list(service = cops_or_dash(rule$service_name, ""), value = observation$raw))
      cops_rule_set_state(rule$rule_id, hostname, list(
        triggered_at = NULL, pending_since = NULL, recovering_since = NULL,
        recovered_at = now_text, active = FALSE, active_incident_id = NULL,
        lifecycle_state = "RESOLVED", last_notification_at = NULL,
        repeat_count = 0L, escalated_at = NULL, suppressed_reason = NULL,
        missing_since = NULL, last_value = observation$raw,
        last_observed_state = observation$status, last_evaluated = now_text,
        fingerprint = fingerprint, severity = rule$severity), con)
    } else {
      cops_rule_set_state(rule$rule_id, hostname, list(
        triggered_at = NULL, pending_since = NULL, recovering_since = NULL,
        active = FALSE, active_incident_id = NULL, lifecycle_state = "NORMAL",
        suppressed_reason = NULL, missing_since = NULL, last_value = observation$raw,
        last_observed_state = observation$status, last_evaluated = now_text,
        fingerprint = fingerprint, severity = rule$severity), con)
    }
  }
  invisible(NULL)
}

# =============================================================================
# rule_engine.R — Advanced Rule-Based Notification Creator
#
# Extends the existing COPS notification system with user-defined rules
# evaluated against the cached snapshot.  Uses the same outbox, delivery,
# audit, and event tables as the rest of the notification pipeline.
# =============================================================================

if (!exists("cops_safe_or", mode = "function")) {
  .utils_path <- "R/utils.R"
  if (!file.exists(.utils_path)) {
    .app_dir <- Sys.getenv("COPS_APP_DIR", "/opt/COPS")
    .utils_path <- file.path(.app_dir, "R", "utils.R")
  }
  source(.utils_path)
}

# -----------------------------------------------------------------------------
# Rule CRUD
# -----------------------------------------------------------------------------

cops_rule_id_new <- function() {
  paste0("RULE", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
         paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
}

cops_rule_definition_signature <- function(rule) {
  fields <- c("condition_type", "metric", "service_name", "service_expected_state",
    "service_expectation", "operator", "threshold", "threshold2", "duration",
    "scope_type", "scope_value", "recovery_enabled", "recovery_operator",
    "recovery_threshold", "recovery_duration", "cooldown_seconds",
    "notification_mode", "notify_on_trigger", "notify_on_recovery",
    "repeat_interval", "batch_window_seconds", "aggregation_mode", "group_by",
    "missing_data_policy", "escalation_after_seconds", "escalation_recipient_group")
  values <- vapply(fields, function(field) cops_or_dash(rule[[field]], ""), "")
  digest::digest(paste(values, collapse = "|"), "sha1", serialize = FALSE)
}

# Rule names are system-owned. They are a stable rendering of metric, scope,
# and condition, so the table and email subject can never drift from what the
# worker actually evaluates.
cops_rule_name_is_generated <- function(rule, metrics = COPS_RULE_METRICS) {
  name <- cops_or_dash(rule$name, "")
  identical(name, cops_rule_suggested_name(rule, metrics))
}

#' List all non-deleted rules.
cops_rules_list <- function(con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  DBI::dbGetQuery(con,
    "SELECT * FROM notification_rules WHERE deleted_at IS NULL ORDER BY name")
}

#' Get a single rule.
cops_rule_get <- function(rule_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  row <- DBI::dbGetQuery(con,
    "SELECT * FROM notification_rules WHERE rule_id = ? AND deleted_at IS NULL",
    params = list(rule_id))
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}

cops_rule_cleanup <- function(rule_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  # Cancel any open events for this rule so they cannot generate
  # further alert or recovery notifications.
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "UPDATE notification_rule_events SET status = 'CANCELLED', resolved_at = ?
     WHERE rule_id = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now, rule_id))

  # Remove any queued (pending or retry) alert/recovery outbox messages
  # associated with this rule, even if the event was already resolved.
  DBI::dbExecute(con,
    "DELETE FROM outbox WHERE template IN ('rule_alert','rule_recovery')
       AND status IN ('PENDING','RETRY')
       AND event_id IN (SELECT event_id FROM notification_rule_events WHERE rule_id = ?)",
    params = list(rule_id))

  # Clear per-node state so a disabled rule cannot cause a flood of
  # recovery messages if it is later re-enabled.
  DBI::dbExecute(con,
    "DELETE FROM notification_rule_state WHERE rule_id = ?",
    params = list(rule_id))

  DBI::dbExecute(con,
    "UPDATE notification_rule_transitions SET status = 'CANCELLED'
     WHERE rule_id = ? AND status = 'PENDING'",
    params = list(rule_id))

  DBI::dbExecute(con,
    "UPDATE notification_incidents SET state='SILENCED', last_seen=?,
       resolved_at=coalesce(resolved_at, ?)
     WHERE rule_id=? AND state NOT IN ('RESOLVED','SILENCED')",
    params = list(now, now, rule_id))

  invisible(NULL)
}

cops_rule_apply_notification_policy <- function(rule) {
  mode <- cops_or_dash(rule$notification_mode, "incident")
  if (mode %in% c("trigger_once", "trigger_recovery", "repeat", "escalate", "digest")) {
    rule$notify_on_trigger <- TRUE
  }
  if (identical(mode, "trigger_once")) rule$notify_on_recovery <- FALSE
  if (mode %in% c("trigger_recovery", "repeat", "escalate", "digest")) {
    rule$notify_on_recovery <- TRUE
  }
  if (!identical(mode, "repeat")) rule$repeat_interval <- 0L
  if (!identical(mode, "escalate")) {
    rule$escalation_after_seconds <- 0L
    rule$escalation_recipient_group <- ""
  }
  rule
}

#' Upsert a rule.
cops_rule_save <- function(rule, con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  rule <- cops_rule_apply_notification_policy(rule)
  rule$name <- cops_rule_suggested_name(rule)
  v <- cops_rule_validate(rule, con)
  if (!isTRUE(v)) stop(v)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  if (is.null(rule$rule_id) || !nzchar(rule$rule_id)) {
    rule$rule_id <- cops_rule_id_new()
    rule$created_at <- now
    rule$created_by <- actor
  } else {
    existing <- cops_rule_get(rule$rule_id, con)
    if (is.null(existing)) stop("Rule not found: ", rule$rule_id)
    rule$created_at <- existing$created_at
    rule$created_by <- existing$created_by
    # If the rule is being switched off, stop all in-flight notifications.
    if (isTRUE(as.integer(existing$enabled) == 1) && !isTRUE(as.integer(rule$enabled) == 1)) {
      cops_rule_cleanup(rule$rule_id, con)
    } else if (!identical(cops_rule_definition_signature(existing),
                          cops_rule_definition_signature(rule))) {
      # A material condition edit starts a clean lifecycle. Keeping old active
      # incidents would otherwise create false recoveries or duplicate alerts.
      cops_rule_cleanup(rule$rule_id, con)
    }
  }
  rule$updated_at <- now
  rule$updated_by <- actor

  rule$condition_type <- cops_or_dash(rule$condition_type, "metric_threshold")
  rule$service_expected_state <- cops_or_dash(rule$service_expected_state, "RUNNING")
  rule$service_expectation <- cops_or_dash(rule$service_expectation, "selected_scope")
  rule$notification_mode <- cops_or_dash(rule$notification_mode, "incident")
  rule$aggregation_mode <- cops_or_dash(rule$aggregation_mode,
    if (as.integer(rule$batch_window_seconds %||% 0) > 0) "window" else "immediate")
  rule$group_by <- cops_or_dash(rule$group_by, "rule")
  rule$missing_data_policy <- cops_or_dash(rule$missing_data_policy, "mark_unknown")
  rule$schema_version <- as.integer(rule$schema_version %||% 2L)

  cols <- c("rule_id", "name", "description", "enabled", "is_builtin",
            "metric", "metric_source", "operator", "threshold", "threshold2",
            "duration", "scope_type", "scope_value", "severity", "notification_type",
            "recipient_group", "subject_template", "body_template",
            "recovery_enabled", "recovery_operator", "recovery_threshold",
            "recovery_subject_template", "recovery_body_template",
            "cooldown_seconds", "repeat_interval", "schedule",
            "batch_window_seconds",
            "condition_type", "service_name", "service_expected_state",
            "service_expectation", "recovery_duration", "notify_on_trigger",
            "notify_on_recovery", "notification_mode", "aggregation_mode",
            "group_by", "missing_data_policy", "escalation_after_seconds",
            "escalation_recipient_group", "schema_version",
            "logical_type", "conditions",
            "created_at", "created_by", "updated_at", "updated_by",
            "last_triggered", "trigger_count", "deleted_at")
  for (col in cols) if (is.null(rule[[col]])) rule[[col]] <- NA_character_
  rule$enabled <- as.integer(isTRUE(as.logical(rule$enabled) == TRUE))
  rule$is_builtin <- as.integer(isTRUE(as.logical(rule$is_builtin) == TRUE))
  rule$recovery_enabled <- as.integer(isTRUE(as.logical(rule$recovery_enabled) == TRUE))
  rule$notify_on_trigger <- as.integer(isTRUE(as.logical(rule$notify_on_trigger %||% TRUE) == TRUE))
  rule$notify_on_recovery <- as.integer(isTRUE(as.logical(rule$notify_on_recovery %||% TRUE) == TRUE))
  rule$duration <- as.integer(suppressWarnings(as.numeric(rule$duration %||% 0)))
  rule$recovery_duration <- as.integer(suppressWarnings(as.numeric(rule$recovery_duration %||% 0)))
  rule$cooldown_seconds <- as.integer(suppressWarnings(as.numeric(rule$cooldown_seconds %||% 0)))
  rule$repeat_interval <- as.integer(suppressWarnings(as.numeric(rule$repeat_interval %||% 0)))
  rule$batch_window_seconds <- as.integer(suppressWarnings(as.numeric(rule$batch_window_seconds %||% 0)))
  rule$escalation_after_seconds <- as.integer(suppressWarnings(as.numeric(rule$escalation_after_seconds %||% 0)))
  rule$trigger_count <- as.integer(suppressWarnings(as.numeric(rule$trigger_count %||% 0)))

  sql <- sprintf("INSERT OR REPLACE INTO notification_rules (%s) VALUES (%s)",
    paste(cols, collapse = ","), paste(rep("?", length(cols)), collapse = ","))
  DBI::dbExecute(con, sql, params = lapply(cols, function(column) cops_na_text(rule[[column]])))

  cops_rule_get(rule$rule_id, con)
}

#' Soft-delete a rule.
cops_rule_delete <- function(rule_id, con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  # Stop any queued/outstanding notifications for this rule before deleting.
  cops_rule_cleanup(rule_id, con)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  DBI::dbExecute(con,
    "UPDATE notification_rules SET deleted_at = ?, updated_at = ?, updated_by = ? WHERE rule_id = ?",
    params = list(now, now, actor, rule_id))
}

#' Duplicate a rule.
cops_rule_duplicate <- function(rule_id, con = NULL, actor = "system") {
  r <- cops_rule_get(rule_id, con)
  if (is.null(r)) stop("Rule not found: ", rule_id)
  r$rule_id <- NULL
  # A duplicate has the same derived name until its condition changes. Keep it
  # disabled so it cannot double-send while an administrator edits it via API.
  r$enabled <- FALSE
  r$trigger_count <- 0
  r$last_triggered <- NA_character_
  cops_rule_save(r, con, actor)
}

#' Import a rule from a list.
cops_rule_import <- function(rule, con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  # Version-1 exports predate incident policies. Preserve their historical
  # five-minute aggregate/keepalive semantics instead of silently changing
  # notification timing during import.
  if (is.null(rule$schema_version) || as.integer(rule$schema_version %||% 1L) < 2L) {
    rule$schema_version <- 1L
    rule$condition_type <- cops_or_dash(rule$condition_type, "metric_threshold")
    rule$notification_mode <- "legacy_digest"
    rule$aggregation_mode <- "window"
    rule$batch_window_seconds <- as.integer(rule$batch_window_seconds %||% 300L)
    rule$notify_on_trigger <- 1L
    rule$notify_on_recovery <- 1L
    rule$group_by <- cops_or_dash(rule$group_by, "rule")
    rule$missing_data_policy <- cops_or_dash(rule$missing_data_policy, "ignore")
  }
  rule$rule_id <- NULL
  rule$trigger_count <- 0
  rule$last_triggered <- NA_character_
  rule$name <- cops_rule_suggested_name(rule)

  # Re-importing the same executable definition updates it. Names are derived
  # display values and are not identifiers.
  existing <- tryCatch(cops_rules_list(con), error = function(e) NULL)
  if (!is.null(existing) && nrow(existing) > 0) {
    signature <- cops_rule_definition_signature(rule)
    matches <- vapply(seq_len(nrow(existing)), function(i) {
      identical(cops_rule_definition_signature(as.list(existing[i, , drop = FALSE])), signature)
    }, logical(1))
    if (any(matches)) rule$rule_id <- existing$rule_id[which(matches)[1]]
  }

  cops_rule_save(rule, con, actor)
}

#' Export a rule to a list.
cops_rule_export <- function(rule_id, con = NULL) {
  r <- cops_rule_get(rule_id, con)
  if (is.null(r)) return(NULL)
  # Never export internal IDs or mutable counters.
  r$rule_id <- NULL
  r$created_at <- NULL
  r$created_by <- NULL
  r$updated_at <- NULL
  r$updated_by <- NULL
  r$last_triggered <- NULL
  r$trigger_count <- NULL
  r$deleted_at <- NULL
  as.list(r)
}

# -----------------------------------------------------------------------------
# Metric definitions and extraction
# -----------------------------------------------------------------------------

# Metric registry lives in R/metric_registry.R and is sourced before this file.

#' Determine whether a node matches the rule scope.
cops_rule_node_in_scope <- function(node, rule, nodes = NULL) {
  st <- cops_or_dash(rule$scope_type, "all")
  sv <- cops_or_dash(rule$scope_value, "")

  if (!nzchar(st) || identical(st, "all") || identical(st, "all_infrastructure")) return(TRUE)
  if (identical(st, "node") && nzchar(sv)) return(tolower(as.character(node$node)) == tolower(sv))
  if (identical(st, "nodes")) {
    targets <- tolower(trimws(strsplit(sv, ",", fixed = TRUE)[[1]]))
    return(tolower(as.character(node$node)) %in% targets)
  }
  if (identical(st, "cluster")) return(tolower(as.character(node$cluster)) == tolower(sv))
  if (identical(st, "clusters")) {
    targets <- tolower(trimws(strsplit(sv, ",", fixed = TRUE)[[1]]))
    return(tolower(as.character(node$cluster)) %in% targets)
  }
  if (identical(st, "rack")) return(tolower(as.character(node$rack)) == tolower(sv))
  if (st %in% c("node_type", "node_profile", "profile"))
    return(tolower(as.character(node$profile %||% node$type)) == tolower(sv))
  if (identical(st, "has_gpu")) return(isTRUE(node$has_gpu))
  if (identical(st, "cpu_nodes"))
    return(tolower(as.character(node$profile %||% node$type)) == "cpu")
  if (identical(st, "gpu_nodes"))
    return(tolower(as.character(node$profile %||% node$type)) == "gpu")
  FALSE
}

#' Snapshot hostnames the central asset-scope contract removes from rule
#' evaluation (every registry asset claiming the name is retired/merged).
#' Resolved once per evaluation — never per node — and fail-open so a
#' registry outage can never silently disable alerting.
cops_rule_scope_exclusions <- function(nodes) {
  excluded <- if (exists("cops_alert_excluded_names", mode = "function"))
    cops_alert_excluded_names() else character(0)
  if (!length(excluded) || !length(nodes)) return(character(0))
  hit <- vapply(names(nodes), function(nm) {
    tolower(nm) %in% excluded ||
      tolower(cops_or_dash(nodes[[nm]]$node, "")) %in% excluded
  }, logical(1))
  names(nodes)[hit]
}

#' Describe whether a rule can be evaluated against the current snapshot.
#' This is the contract between collection and notifications: an enabled rule
#' may never fail silently because a metric path or scope matches zero nodes.
cops_rule_metric_health <- function(rule, data, reg = NULL) {
  nodes <- data$nodes %||% list()
  meta <- data$meta %||% list()
  if (is.null(reg)) reg <- meta$metric_registry %||% cops_metric_registry(data)
  def <- cops_rule_metric_def(cops_or_dash(rule$metric, ""), reg)
  if (is.null(def)) {
    return(list(status = "INVALID_METRIC", valid = FALSE, scope_count = 0L,
      metric_count = 0L, detail = paste0("Metric is not registered: ", cops_or_dash(rule$metric, ""))))
  }

  excluded <- cops_rule_scope_exclusions(nodes)
  scoped <- setdiff(names(nodes)[vapply(nodes, function(node) {
    isTRUE(cops_rule_node_in_scope(node, rule, nodes))
  }, logical(1))], excluded)
  if (length(scoped) == 0) {
    return(list(status = "NO_SCOPE", valid = FALSE, scope_count = 0L,
      metric_count = 0L, detail = "The selected scope matches zero nodes."))
  }

  # Explicit stale-source accounting: a value sourced from a stale/failed
  # collection is reported by its source state, not lumped into "missing".
  res <- lapply(scoped, function(hostname)
    cops_rule_extract_metric(nodes[[hostname]], rule$metric, nodes, meta, reg))
  collected <- vapply(res, function(value) {
    !is.null(value) && length(value$value) == 1L && !is.na(value$value) &&
      identical(cops_or_dash(value$status, "ok"), "ok")
  }, logical(1))
  stale_n <- sum(vapply(res, function(value)
    cops_or_dash(value$status, "") %in% c("stale", "stuck", "expired",
                                          "stale_waiter"), logical(1)))
  metric_count <- sum(collected)
  stale_detail <- if (stale_n > 0)
    paste0(" ", stale_n, " skipped: source stale.") else ""
  if (metric_count == 0L) {
    return(list(status = "NO_DATA", valid = FALSE, scope_count = length(scoped),
      metric_count = 0L,
      detail = paste0("Metric ", rule$metric, " is not collected on any of the ",
                      length(scoped), " scoped nodes.", stale_detail)))
  }
  status <- if (metric_count == length(scoped)) "OK" else "PARTIAL"
  detail <- if (identical(status, "OK")) {
    paste0("Metric collected on all ", metric_count, " scoped nodes.", stale_detail)
  } else {
    paste0("Metric collected on ", metric_count, " of ", length(scoped),
           " scoped nodes.", stale_detail)
  }
  list(status = status, valid = TRUE, scope_count = length(scoped),
       metric_count = metric_count, detail = detail)
}

cops_rule_store_health <- function(rule_id, health, con) {
  DBI::dbExecute(con,
    "UPDATE notification_rules SET last_evaluated = ?, evaluation_status = ?,
       evaluation_detail = ?, scope_count = ?, metric_count = ? WHERE rule_id = ?",
    params = list(format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"), health$status,
      health$detail, as.integer(health$scope_count), as.integer(health$metric_count), rule_id))
}

# -----------------------------------------------------------------------------
# Condition evaluation
# -----------------------------------------------------------------------------

cops_rule_eval_condition <- function(value, operator, threshold, threshold2 = NULL) {
  if (is.na(value) && !operator %in% c("equals", "does_not_equal")) return(FALSE)

  num <- suppressWarnings(as.numeric(value))
  thr <- suppressWarnings(as.numeric(threshold))

  switch(operator,
    ">"  = !is.na(num) && !is.na(thr) && num > thr,
    ">=" = !is.na(num) && !is.na(thr) && num >= thr,
    "<"  = !is.na(num) && !is.na(thr) && num < thr,
    "<=" = !is.na(num) && !is.na(thr) && num <= thr,
    "="  = !is.na(num) && !is.na(thr) && num == thr,
    "==" = !is.na(num) && !is.na(thr) && num == thr,
    "!=" = !is.na(num) && !is.na(thr) && num != thr,
    "between" = {
      thr2 <- suppressWarnings(as.numeric(threshold2))
      !is.na(num) && !is.na(thr) && !is.na(thr2) && num >= thr && num <= thr2
    },
    "outside" = {
      thr2 <- suppressWarnings(as.numeric(threshold2))
      !is.na(num) && !is.na(thr) && !is.na(thr2) && (num < thr || num > thr2)
    },
    "equals" = identical(as.character(value), as.character(threshold)),
    "does_not_equal" = !identical(as.character(value), as.character(threshold)),
    "contains" = grepl(as.character(threshold), as.character(value), fixed = TRUE),
    "does_not_contain" = !grepl(as.character(threshold), as.character(value), fixed = TRUE),
    "becomes_unavailable" = !is.na(value) && !identical(as.character(value), "reachable") && !identical(as.character(value), "ok"),
    "remains_unavailable" = !is.na(value) && !identical(as.character(value), "reachable") && !identical(as.character(value), "ok"),
    "recovers" = identical(as.character(value), "reachable") || identical(as.character(value), "ok"),
    "changes_to" = identical(as.character(value), as.character(threshold)),
    "changes_from" = identical(as.character(value), as.character(threshold)),
    FALSE)
}

# -----------------------------------------------------------------------------
# Rule evaluation against the snapshot
# -----------------------------------------------------------------------------

cops_rule_eval <- function(rule, data, con = NULL) {
  if (!isTRUE(as.integer(rule$enabled) == 1)) return(invisible(NULL))

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  nodes <- if (is.null(data$nodes)) list() else data$nodes
  meta <- if (is.null(data$meta)) list() else data$meta
  test_mode <- isTRUE(meta$test_mode)
  reg <- if (is.null(meta$metric_registry)) cops_metric_registry(data) else meta$metric_registry
  now <- Sys.time()
  now_str <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  open_before <- DBI::dbGetQuery(con,
    "SELECT count(*) AS n FROM notification_rule_events
     WHERE rule_id = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(rule$rule_id, as.integer(isTRUE(rule$test_mode))))$n[1] > 0

  excluded <- cops_rule_scope_exclusions(nodes)
  for (hostname in names(nodes)) {
    if (hostname %in% excluded) next
    node <- nodes[[hostname]]
    if (!cops_rule_node_in_scope(node, rule, nodes)) next

    m <- cops_rule_extract_metric(node, rule$metric, nodes, meta, reg)
    if (!identical(cops_or_dash(m$status, "unknown"), "ok")) next
    val <- m$value
    raw <- m$raw
    unit <- m$unit

    triggered <- cops_rule_eval_condition(val, rule$operator, rule$threshold, rule$threshold2)
    if (is.na(triggered)) triggered <- FALSE

    fingerprint <- cops_rule_fingerprint(rule, hostname)
    state <- cops_rule_get_state(rule$rule_id, hostname, con)
    if (!is.null(state) && !identical(as.character(state$fingerprint), fingerprint)) {
      # Rule condition changed since this state was recorded. Reset state so
      # old triggered_at values do not cause false recoveries.
      state <- NULL
    }

    # Track first trigger time for duration.
    if (triggered) {
      if (is.null(state) || !nzchar(as.character(state$triggered_at))) {
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = now_str, last_value = raw, last_evaluated = now_str,
          fingerprint = fingerprint, severity = rule$severity), con)
        if (as.numeric(rule$duration %||% 0) > 0) {
          next  # need duration to pass before firing
        }
        state <- list(triggered_at = now_str, last_value = raw, last_evaluated = now_str,
                      fingerprint = fingerprint, severity = rule$severity)
      }

      triggered_at <- cops_notify_parse_time(state$triggered_at)
      if (is.na(triggered_at)) triggered_at <- now
      dur_sec <- as.numeric(rule$duration %||% 0)
      elapsed <- as.numeric(difftime(now, triggered_at, units = "secs"))

      if (dur_sec > 0 && elapsed < dur_sec) {
        # Still within the required duration; update last value.
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = as.character(state$triggered_at),
          last_value = raw, last_evaluated = now_str,
          fingerprint = fingerprint, severity = rule$severity), con)
        next
      }

      # Firing the rule.
      cops_rule_set_state(rule$rule_id, hostname, list(
        triggered_at = as.character(state$triggered_at),
        last_value = raw, last_evaluated = now_str,
        fingerprint = fingerprint, severity = rule$severity), con)

      # Create event.
      cops_rule_create_event(rule, node, hostname, val, raw, unit, fingerprint, now_str, test_mode, con)

    } else {
      # Not triggered — check recovery.
      if (!is.null(state) && nzchar(as.character(state$triggered_at)) && open_before) {
        rec_enabled <- isTRUE(as.integer(rule$recovery_enabled) == 1)
        if (rec_enabled && !nzchar(as.character(rule$recovery_threshold))) {
          # Default recovery: condition is no longer true.
          cops_rule_resolve(rule$rule_id, hostname, now_str, con)
        } else if (rec_enabled && nzchar(as.character(rule$recovery_threshold))) {
          rec_met <- cops_rule_eval_condition(val, rule$recovery_operator %||% "<", rule$recovery_threshold)
          if (rec_met) cops_rule_resolve(rule$rule_id, hostname, now_str, con)
        }
      }
      cops_rule_set_state(rule$rule_id, hostname, list(
        triggered_at = NULL,
        last_value = raw, last_evaluated = now_str,
        fingerprint = fingerprint, severity = rule$severity), con)
    }
  }

  invisible(NULL)
}

cops_rule_grouped_table <- function(rows, title, rule) {
  if (length(rows) == 0) return("")
  df <- data.frame(
    Hostname = vapply(rows, function(x) as.character(x$hostname), ""),
    Value    = vapply(rows, function(x) paste0(as.character(x$raw), " ", as.character(x$unit)), ""),
    Threshold= vapply(rows, function(x) paste0(as.character(cops_or_dash(rule$threshold, "")), " ", as.character(x$unit)), ""),
    Cluster  = vapply(rows, function(x) as.character(cops_or_dash(x$node$cluster, "-")), ""),
    Rack     = vapply(rows, function(x) as.character(cops_or_dash(x$node$rack, "-")), ""),
    stringsAsFactors = FALSE
  )
  cols <- names(df)
  widths <- pmax(nchar(cols), vapply(df, function(x) max(nchar(as.character(x))), integer(1)))
  fmt <- paste(sprintf("%%-%ds", widths), collapse = " | ")
  sep <- paste(rep("-", sum(widths) + 3 * (length(cols) - 1)), collapse = "")
  header <- do.call(sprintf, c(list(fmt), as.list(cols)))
  subsep <- paste(vapply(widths, function(w) paste(rep("-", w), collapse = ""), ""), collapse = "-+-")
  lines <- c(title, "", header, subsep,
             sapply(seq_len(nrow(df)), function(i) do.call(sprintf, c(list(fmt), as.list(df[i, ])))))
  paste(lines, collapse = "\n")
}

cops_rule_send_grouped_alert <- function(rule, nodes, now_str, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  test_mode <- isTRUE(rule$test_mode)
  n <- length(nodes)
  severity <- cops_or_dash(rule$severity, "CRITICAL")
  subject <- paste0("[COPS][", severity, "] ", n, " node", if (n > 1) "s" else "", ": ", rule$name)
  unit <- if (length(nodes) > 0) nodes[[1]]$unit else ""
  threshold_str <- paste0(cops_or_dash(rule$threshold, ""), " ", unit)
  current_value <- as.character(max(suppressWarnings(as.numeric(sapply(nodes, `[[`, "raw"))), na.rm = TRUE))

  body <- paste(c(
    paste0("Rule '", rule$name, "' is triggered on ", n, " node", if (n > 1) "s" else "", "."),
    "",
    paste0("Metric:    ", cops_or_dash(rule$metric, "-")),
    paste0("Operator:  ", cops_or_dash(rule$operator, "-")),
    paste0("Threshold: ", threshold_str),
    "",
    cops_rule_grouped_table(nodes, "Triggered nodes", rule)
  ), collapse = "\n")

  event_id <- paste0("EVR", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
                     paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
  DBI::dbExecute(con,
    "INSERT INTO notification_rule_events (
      event_id, rule_id, hostname, event_type, severity, status, summary, details,
      current_value, previous_value, threshold, triggered_at, resolved_at, last_seen, occurrence_count, test_mode, metadata
    ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
    params = list(
      event_id, rule$rule_id, "", cops_na_text(rule$metric),
      cops_na_text(rule$severity), "OPEN",
      cops_na_text(subject), cops_na_text(body),
      cops_na_text(current_value), "", cops_na_text(rule$threshold),
      now_str, cops_na_text(NA), now_str, 1L, if (test_mode) 1L else 0L, ""))

  if (!test_mode) DBI::dbExecute(con,
    "UPDATE notification_rules SET last_triggered = ?, trigger_count = trigger_count + 1 WHERE rule_id = ?",
    params = list(now_str, rule$rule_id))

  if (test_mode) {
    recipients <- cops_notify_test_recipient()
    template <- "rule_test"
  } else {
    recipients <- cops_rule_recipients(rule)
    template <- "rule_alert"
  }
  for (recipient in recipients) {
    recipient <- cops_sanitize_recipient(recipient)
    if (!nzchar(recipient)) next
    cops_notify_queue(recipient, template, subject, body, event_id = event_id,
                      test_mode = test_mode, con = con)
  }
  invisible(NULL)
}

cops_rule_send_grouped_recovery <- function(rule, nodes, now_str, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  n <- length(nodes)
  subject <- paste0("[COPS][RECOVERED] ", n, " node", if (n > 1) "s" else "", ": ", rule$name)

  # Close any open rule-level event before recording recovery.
  DBI::dbExecute(con,
    "UPDATE notification_rule_events SET status = 'RECOVERED', resolved_at = ?
     WHERE rule_id = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now_str, rule$rule_id, 0L))

  body <- paste(c(
    paste0("Rule '", rule$name, "' has recovered on ", n, " node", if (n > 1) "s" else "", "."),
    "",
    paste0("Metric: ", cops_or_dash(rule$metric, "-")),
    "",
    cops_rule_grouped_table(nodes, "Recovered nodes", rule)
  ), collapse = "\n")

  event_id <- paste0("EVR", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
                     paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
  DBI::dbExecute(con,
    "INSERT INTO notification_rule_events (
      event_id, rule_id, hostname, event_type, severity, status, summary, details,
      current_value, previous_value, threshold, triggered_at, resolved_at, last_seen, occurrence_count, test_mode, metadata
    ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
    params = list(
      event_id, rule$rule_id, "", cops_na_text(rule$metric),
      cops_na_text(rule$severity), "RECOVERED",
      cops_na_text(subject), cops_na_text(body),
      "", "", cops_na_text(rule$threshold),
      now_str, now_str, now_str, 1L, 0L, ""))

  recipients <- cops_rule_recipients(rule)
  for (recipient in recipients) {
    recipient <- cops_sanitize_recipient(recipient)
    if (!nzchar(recipient)) next
    cops_notify_queue(recipient, "rule_recovery", subject, body,
                      event_id = event_id, con = con)
  }
  invisible(NULL)
}

cops_rules_evaluate_grouped <- function(rule, data, con = NULL) {
  if (!isTRUE(as.integer(rule$enabled) == 1)) return(invisible(NULL))

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  nodes <- if (is.null(data$nodes)) list() else data$nodes
  meta <- if (is.null(data$meta)) list() else data$meta
  reg <- if (is.null(meta$metric_registry)) cops_metric_registry(data) else meta$metric_registry
  now <- Sys.time()
  now_str <- format(now, "%Y-%m-%dT%H:%M:%S%z")
  open_before <- DBI::dbGetQuery(con,
    "SELECT count(*) AS n FROM notification_rule_events
     WHERE rule_id = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(rule$rule_id, as.integer(isTRUE(rule$test_mode))))$n[1] > 0

  triggered_nodes <- list()
  recovered_nodes <- list()
  evaluated_nodes <- 0L

  excluded <- cops_rule_scope_exclusions(nodes)
  for (hostname in names(nodes)) {
    if (hostname %in% excluded) next
    node <- nodes[[hostname]]
    if (!cops_rule_node_in_scope(node, rule, nodes)) next

    m <- cops_rule_extract_metric(node, rule$metric, nodes, meta, reg)
    if (is.null(m)) next
    if (!identical(cops_or_dash(m$status, "unknown"), "ok")) next
    val <- m$value
    raw <- m$raw
    unit <- m$unit
    if (is.na(val)) next
    evaluated_nodes <- evaluated_nodes + 1L

    triggered <- cops_rule_eval_condition(val, rule$operator, rule$threshold, rule$threshold2)
    if (is.na(triggered)) triggered <- FALSE

    fingerprint <- cops_rule_fingerprint(rule, hostname)
    state <- cops_rule_get_state(rule$rule_id, hostname, con)
    if (!is.null(state) && !identical(as.character(state$fingerprint), fingerprint)) {
      state <- NULL
    }

    if (triggered) {
      if (is.null(state) || !nzchar(as.character(state$triggered_at))) {
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = now_str, last_value = raw, last_evaluated = now_str,
          fingerprint = fingerprint, severity = rule$severity), con)
        if (as.numeric(rule$duration %||% 0) > 0) {
          next
        }
        state <- list(triggered_at = now_str, last_value = raw, last_evaluated = now_str,
                      fingerprint = fingerprint, severity = rule$severity)
      }

      triggered_at <- cops_notify_parse_time(state$triggered_at)
      if (is.na(triggered_at)) triggered_at <- now
      dur_sec <- as.numeric(rule$duration %||% 0)
      elapsed <- as.numeric(difftime(now, triggered_at, units = "secs"))
      if (dur_sec > 0 && elapsed < dur_sec) {
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = as.character(state$triggered_at),
          last_value = raw, last_evaluated = now_str,
          fingerprint = fingerprint, severity = rule$severity), con)
        next
      }

      cops_rule_set_state(rule$rule_id, hostname, list(
        triggered_at = as.character(state$triggered_at),
        last_value = raw, last_evaluated = now_str,
        fingerprint = fingerprint, severity = rule$severity), con)

      triggered_nodes[[length(triggered_nodes) + 1]] <- list(
        hostname = hostname, node = node, val = val, raw = raw, unit = unit)
    } else {
      if (!is.null(state) && nzchar(as.character(state$triggered_at)) && open_before) {
        rec_enabled <- isTRUE(as.integer(rule$recovery_enabled) == 1)
        rec_met <- if (rec_enabled && nzchar(as.character(rule$recovery_threshold))) {
          cops_rule_eval_condition(val, rule$recovery_operator %||% "<", rule$recovery_threshold)
        } else if (rec_enabled) {
          TRUE
        } else {
          FALSE
        }
        if (rec_met) {
          recovered_nodes[[length(recovered_nodes) + 1]] <- list(
            hostname = hostname, node = node, val = val, raw = raw, unit = unit)
          cops_rule_set_state(rule$rule_id, hostname, list(
            triggered_at = NULL, recovered_at = now_str, last_value = raw,
            last_evaluated = now_str, fingerprint = fingerprint, severity = rule$severity), con)
        } else if (rec_enabled) {
          cops_rule_set_state(rule$rule_id, hostname, list(
            triggered_at = as.character(state$triggered_at),
            last_value = raw, last_evaluated = now_str,
            fingerprint = fingerprint, severity = rule$severity), con)
        } else {
          # A false sample resets the persistence window. Without this, a
          # five-minute rule could accumulate unrelated true samples across
          # hours and fire immediately after a later brief spike.
          cops_rule_set_state(rule$rule_id, hostname, list(
            triggered_at = NULL, recovered_at = now_str, last_value = raw,
            last_evaluated = now_str, fingerprint = fingerprint,
            severity = rule$severity), con)
        }
      } else {
        # No open incident means this was only a pending persistence window;
        # any false evaluation must restart that window from zero.
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = NULL, last_value = raw, last_evaluated = now_str,
          fingerprint = fingerprint, severity = rule$severity), con)
      }
    }
  }

  # Open or update the single grouped alert event for this rule.
  if (length(triggered_nodes) > 0) {
    existing <- DBI::dbGetQuery(con,
      "SELECT event_id, status, occurrence_count FROM notification_rule_events
       WHERE rule_id = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
      params = list(rule$rule_id, 0L))
    if (nrow(existing) == 0) {
      # Cooldown: do not open a new alert until the configured number of
      # seconds has passed since the last trigger of this rule.
      cooldown <- as.numeric(rule$cooldown_seconds %||% 0)
      can_alert <- TRUE
      if (cooldown > 0 && !is.na(rule$last_triggered) && nzchar(as.character(rule$last_triggered))) {
        last <- cops_notify_parse_time(rule$last_triggered)
        if (is.na(last)) last <- now - cooldown - 1
        if (as.numeric(difftime(now, last, units = "secs")) < cooldown) {
          can_alert <- FALSE
        }
      }
      if (can_alert) {
        cops_rule_send_grouped_alert(rule, triggered_nodes, now_str, con)
      }
    } else {
      DBI::dbExecute(con,
        "UPDATE notification_rule_events SET last_seen = ?, current_value = ?,
           occurrence_count = occurrence_count + 1
         WHERE rule_id = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
        params = list(now_str, cops_na_text(rule$threshold), rule$rule_id, 0L))
    }
  }

  # Send a grouped recovery only when there are no remaining triggered nodes
  # and an open event exists for the rule.
  if (length(recovered_nodes) > 0 && length(triggered_nodes) == 0) {
    existing_open <- DBI::dbGetQuery(con,
      "SELECT event_id FROM notification_rule_events
       WHERE rule_id = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
      params = list(rule$rule_id, 0L))
    if (nrow(existing_open) > 0 && isTRUE(as.integer(rule$recovery_enabled) == 1)) {
      cops_rule_send_grouped_recovery(rule, recovered_nodes, now_str, con)
    }
  }

  # Recovery email is optional, but event lifecycle recovery is not. Close a
  # rule-level event silently once all evaluated nodes are healthy so a future
  # incident can alert again after its configured cooldown.
  if (evaluated_nodes > 0 && length(triggered_nodes) == 0 &&
      !isTRUE(as.integer(rule$recovery_enabled) == 1)) {
    DBI::dbExecute(con,
      "UPDATE notification_rule_events SET status = 'RECOVERED', resolved_at = ?
       WHERE rule_id = ? AND test_mode = 0 AND status IN ('OPEN','ACKNOWLEDGED')",
      params = list(now_str, rule$rule_id))
  }

  invisible(NULL)
}

# -----------------------------------------------------------------------------
# Optional incident transition aggregation
# -----------------------------------------------------------------------------

cops_rule_transition_id <- function(prefix) {
  paste0(prefix, format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
         paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
}

cops_rule_transition_add <- function(rule, hostname, node, transition, value,
                                     unit, incident_id, test_mode = FALSE,
                                     now = Sys.time(), con = NULL,
                                     notify = TRUE, notification_kind = NULL,
                                     recipient_group = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  transition_id <- cops_rule_transition_id("TRN")
  DBI::dbExecute(con,
    "INSERT INTO notification_rule_transitions (
       transition_id, incident_id, rule_id, hostname, transition,
       observed_at, observed_epoch, current_value, unit, cluster, rack,
       test_mode, status, notify, notification_kind, recipient_group
     ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
    params = list(
      transition_id, incident_id, rule$rule_id, hostname, transition,
      format(now, "%Y-%m-%dT%H:%M:%S%z"), as.integer(as.numeric(now)),
      cops_na_text(value), cops_na_text(unit),
      cops_na_text(node$cluster), cops_na_text(node$rack),
      as.integer(isTRUE(test_mode)), "PENDING", as.integer(isTRUE(notify)),
      cops_na_text(notification_kind %||% transition), cops_na_text(recipient_group)))
  transition_id
}

#' Evaluate one rule and collect only node state transitions. Email is handled
#' separately by cops_rules_flush_batches() at fixed wall-clock boundaries.
cops_rules_collect_grouped <- function(rule, data, con = NULL) {
  if (!isTRUE(as.integer(rule$enabled) == 1)) return(invisible(NULL))
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  nodes <- data$nodes %||% list()
  meta <- data$meta %||% list()
  test_mode <- isTRUE(meta$test_mode) || isTRUE(rule$test_mode)
  reg <- meta$metric_registry %||% cops_metric_registry(data)
  now <- Sys.time()
  now_str <- format(now, "%Y-%m-%dT%H:%M:%S%z")

  for (hostname in names(nodes)) {
    node <- nodes[[hostname]]
    if (!cops_rule_node_in_scope(node, rule, nodes)) next
    metric <- cops_rule_extract_metric(node, rule$metric, nodes, meta, reg)
    if (is.null(metric) || is.na(metric$value) ||
        !identical(cops_or_dash(metric$status, "unknown"), "ok")) next

    fingerprint <- cops_rule_fingerprint(rule, hostname)
    state <- cops_rule_get_state(rule$rule_id, hostname, con)
    if (!is.null(state) && !identical(as.character(state$fingerprint), fingerprint)) state <- NULL
    active <- !is.null(state) && isTRUE(as.integer(state$active %||% 0) == 1L)
    triggered <- cops_rule_eval_condition(metric$value, rule$operator,
                                          rule$threshold, rule$threshold2)
    if (is.na(triggered)) triggered <- FALSE

    if (triggered) {
      condition_since <- if (!is.null(state)) cops_notify_parse_time(state$triggered_at) else as.POSIXct(NA)
      if (is.na(condition_since)) condition_since <- now
      recovered_at <- if (!is.null(state)) cops_notify_parse_time(state$recovered_at) else as.POSIXct(NA)
      cooldown_done <- is.na(recovered_at) ||
        as.numeric(difftime(now, recovered_at, units = "secs")) >=
          as.numeric(rule$cooldown_seconds %||% 0)
      if (!active && cooldown_done &&
          as.numeric(difftime(now, condition_since, units = "secs")) >=
            as.numeric(rule$duration %||% 0)) {
        incident_id <- cops_rule_transition_id("INC")
        cops_rule_transition_add(rule, hostname, node, "TRIGGERED", metric$raw,
                                 metric$unit, incident_id, test_mode, now, con)
        active <- TRUE
      } else {
        incident_id <- if (active) cops_or_dash(state$active_incident_id, "") else ""
      }

      # If the condition stays active across a batch window, record a kept-alive
      # transition so that the next completed window sends a follow-up email.
      if (active && nzchar(incident_id) && !is.null(state) && nzchar(state$last_evaluated)) {
        window <- as.integer(rule$batch_window_seconds %||% 300L)
        if (window > 0L) {
          last_eval <- cops_notify_parse_time(state$last_evaluated)
          if (!is.na(last_eval) &&
              floor(as.numeric(now) / window) > floor(as.numeric(last_eval) / window)) {
            cops_rule_transition_add(rule, hostname, node, "TRIGGERED", metric$raw,
                                     metric$unit, incident_id, test_mode, now, con)
          }
        }
      }

      cops_rule_set_state(rule$rule_id, hostname, list(
        triggered_at = format(condition_since, "%Y-%m-%dT%H:%M:%S%z"),
        recovered_at = NULL, last_value = metric$raw, last_evaluated = now_str,
        fingerprint = fingerprint, severity = rule$severity, active = active,
        active_incident_id = incident_id), con)
    } else if (active) {
      # A custom recovery threshold provides hysteresis. Otherwise the node is
      # recovered as soon as the trigger condition becomes false.
      recovery_met <- if (isTRUE(as.integer(rule$recovery_enabled %||% 0) == 1L) &&
                                 nzchar(cops_or_dash(rule$recovery_threshold, ""))) {
        isTRUE(cops_rule_eval_condition(metric$value,
          rule$recovery_operator %||% "<", rule$recovery_threshold))
      } else TRUE
      if (recovery_met) {
        incident_id <- cops_or_dash(state$active_incident_id, "")
        if (!nzchar(incident_id)) incident_id <- cops_rule_transition_id("INC")
        cops_rule_transition_add(rule, hostname, node, "RECOVERED", metric$raw,
                                 metric$unit, incident_id, test_mode, now, con)
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = NULL, recovered_at = now_str, last_value = metric$raw,
          last_evaluated = now_str, fingerprint = fingerprint,
          severity = rule$severity, active = FALSE,
          active_incident_id = NULL), con)
      } else {
        cops_rule_set_state(rule$rule_id, hostname, list(
          triggered_at = state$triggered_at, recovered_at = NULL,
          last_value = metric$raw, last_evaluated = now_str,
          fingerprint = fingerprint, severity = rule$severity, active = TRUE,
          active_incident_id = state$active_incident_id), con)
      }
    } else {
      # False samples reset a not-yet-qualified persistence window.
      cops_rule_set_state(rule$rule_id, hostname, list(
        triggered_at = NULL,
        recovered_at = if (!is.null(state)) state$recovered_at else NULL,
        last_value = metric$raw,
        last_evaluated = now_str, fingerprint = fingerprint,
        severity = rule$severity, active = FALSE,
        active_incident_id = NULL), con)
    }
  }
  invisible(NULL)
}

cops_rule_batch_rows <- function(transitions) {
  display_time <- function(x) {
    parsed <- cops_notify_parse_time(x)
    if (is.na(parsed)) return("-")
    display_tz <- Sys.timezone()
    if (is.na(display_tz) || !nzchar(display_tz)) display_tz <- "UTC"
    format(parsed, "%b %d, %Y %I:%M:%S %p %Z", tz = display_tz)
  }
  incidents <- unique(transitions$incident_id)
  rows <- lapply(incidents, function(id) {
    x <- transitions[transitions$incident_id == id, , drop = FALSE]
    trigger <- x[x$transition == "TRIGGERED", , drop = FALSE]
    recovery <- x[x$transition == "RECOVERED", , drop = FALSE]
    latest <- x[which.max(x$observed_epoch), , drop = FALSE]
    state <- if (nrow(recovery)) "RECOVERED" else switch(latest$transition[1],
      REPEAT = "FIRING", ESCALATED = "ESCALATED", UNKNOWN = "UNKNOWN", "TRIGGERED")
    data.frame(
      Hostname = latest$hostname[1],
      Value = paste(trimws(paste(cops_or_dash(latest$current_value[1], "-"),
                                 cops_or_dash(latest$unit[1], "")))),
      Cluster = cops_or_dash(latest$cluster[1], "-"),
      Rack = cops_or_dash(latest$rack[1], "-"),
      `Triggered at` = if (nrow(trigger)) display_time(trigger$observed_at[1]) else display_time(latest$observed_at[1]),
      `Recovered at` = if (nrow(recovery)) display_time(recovery$observed_at[nrow(recovery)]) else "-",
      State = state,
      stringsAsFactors = FALSE, check.names = FALSE)
  })
  result <- do.call(rbind, rows)
  result[order(result$State != "TRIGGERED", result$Hostname), , drop = FALSE]
}

cops_rule_batch_table_html <- function(rows, rule, start_text, end_text,
                                       triggered_count = sum(rows$State == "TRIGGERED"),
                                       recovered_count = sum(rows$State == "RECOVERED")) {
  esc <- function(x) cops_escape_html(cops_or_dash(x, "-"))
  # Outlook and several webmail preview panes ignore media queries. Add an
  # explicit break opportunity after common status separators so long values
  # such as NOT_INSTALLED cannot paint over the adjacent Cluster column.
  breakable_html <- function(x) {
    gsub("([_/:.-])", "\\1&#8203;", esc(x), perl = TRUE)
  }
  time_html <- function(x) {
    value <- cops_or_dash(x, "-")
    if (identical(value, "-")) return("-")
    date <- sub("^(.+ [0-9]{4}) ([0-9]{2}:.+)$", "\\1", value)
    clock <- sub("^(.+ [0-9]{4}) ([0-9]{2}:.+)$", "\\2", value)
    if (identical(date, value)) return(esc(value))
    paste0(esc(date), "<br><span style=\"color:#64748b\">", esc(clock), "</span>")
  }
  state_color <- function(state) if (identical(state, "RECOVERED")) "#15803d" else "#b91c1c"
  state_bg <- function(state) if (identical(state, "RECOVERED")) "#dcfce7" else "#fee2e2"
  severity_color <- switch(toupper(cops_or_dash(rule$severity, "ALERT")),
    CRITICAL = "#dc2626", HIGH = "#ea580c", WARNING = "#d97706",
    SECURITY = "#7c3aed", MAINTENANCE = "#0284c7", "#2563eb")
  condition_name <- cops_rule_suggested_name(rule)
  rule_description <- cops_or_dash(rule$description, "")
  if (!nzchar(trimws(rule_description))) {
    rule_description <- cops_rule_suggested_description(rule)
  }
  rule_description_html <- gsub("\n", "<br>", esc(rule_description), fixed = TRUE)
  custom_rule_caption <- if (!identical(cops_or_dash(rule$name, ""), condition_name)) {
    paste0("<div style=\"margin-top:6px;font-size:11px;color:#cbd5e1\">Rule name: ",
           esc(rule$name), "</div>")
  } else ""
  row_html <- vapply(seq_len(nrow(rows)), function(i) {
    x <- rows[i, , drop = FALSE]
    bg <- if (i %% 2L == 0L) "#f8fafc" else "#ffffff"
    cells <- c(
      paste0("<td data-label=\"Hostname\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;font-weight:700;color:#0f172a;overflow-wrap:anywhere\"><span class=\"cops-cell-value\">", esc(x$Hostname), "</span></td>"),
      paste0("<td data-label=\"Value\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;color:#0f172a;white-space:normal;overflow-wrap:anywhere;word-break:break-word\"><span class=\"cops-cell-value\" style=\"display:block;max-width:100%;white-space:normal;overflow-wrap:anywhere;word-break:break-word\">", breakable_html(x$Value), "</span></td>"),
      paste0("<td data-label=\"Cluster\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;color:#334155;white-space:normal;overflow-wrap:anywhere;word-break:break-word\"><span class=\"cops-cell-value\" style=\"display:block;max-width:100%;white-space:normal;overflow-wrap:anywhere;word-break:break-word\">", breakable_html(x$Cluster), "</span></td>"),
      paste0("<td data-label=\"Rack\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;color:#334155;overflow-wrap:anywhere\"><span class=\"cops-cell-value\">", esc(x$Rack), "</span></td>"),
      paste0("<td data-label=\"Triggered at\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;color:#334155;font-size:10px;line-height:1.4\"><span class=\"cops-cell-value\">", time_html(x$`Triggered at`), "</span></td>"),
      paste0("<td data-label=\"Recovered at\" style=\"padding:9px 6px;border-bottom:1px solid #e2e8f0;color:#334155;font-size:10px;line-height:1.4\"><span class=\"cops-cell-value\">", time_html(x$`Recovered at`), "</span></td>"),
      paste0("<td data-label=\"State\" style=\"padding:9px 5px;border-bottom:1px solid #e2e8f0;white-space:nowrap\"><span class=\"cops-cell-value\" style=\"display:inline-block;padding:3px 5px;border-radius:999px;background:", state_bg(x$State), ";color:", state_color(x$State), ";font-size:9px;font-weight:700;letter-spacing:.02em\">", esc(x$State), "</span></td>")
    )
    paste0("<tr style=\"background:", bg, "\">", paste(cells, collapse = ""), "</tr>")
  }, "")
  scope <- paste0(cops_or_dash(rule$scope_type, "all"),
    if (nzchar(cops_or_dash(rule$scope_value, ""))) paste0(" (", rule$scope_value, ")") else "")
  content <- paste0(
    "<div style=\"background:#0f172a;padding:20px 24px;border-left:5px solid ", severity_color, "\"><div style=\"font-size:12px;font-weight:600;line-height:1.5;color:#93c5fd\">", rule_description_html, "</div><div style=\"margin-top:9px;font-size:21px;font-weight:700;color:#ffffff\">", esc(condition_name), "</div>", custom_rule_caption, "</div>",
    "<div style=\"padding:20px 24px\"><table class=\"cops-summary\" role=\"presentation\" style=\"width:100%;border-collapse:collapse;margin-bottom:18px\"><tr>",
    "<td style=\"padding:10px 12px;background:#f8fafc;border:1px solid #e2e8f0\"><div style=\"font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:.08em\">Scope</div><div style=\"margin-top:4px;font-weight:700\">", esc(scope), "</div></td>",
    "<td style=\"padding:10px 12px;background:#f8fafc;border:1px solid #e2e8f0\"><div style=\"font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:.08em\">Window</div><div style=\"margin-top:4px;font-weight:700\">", esc(start_text), " &ndash; ", esc(end_text), "</div></td>",
    "<td style=\"padding:10px 12px;background:#fff7ed;border:1px solid #fed7aa\"><div style=\"font-size:10px;color:#9a3412;text-transform:uppercase;letter-spacing:.08em\">Triggered</div><div style=\"margin-top:4px;font-size:20px;font-weight:700;color:#c2410c\">", triggered_count, "</div></td>",
    "<td style=\"padding:10px 12px;background:#f0fdf4;border:1px solid #bbf7d0\"><div style=\"font-size:10px;color:#166534;text-transform:uppercase;letter-spacing:.08em\">Recovered</div><div style=\"margin-top:4px;font-size:20px;font-weight:700;color:#15803d\">", recovered_count, "</div></td></tr></table>",
    "<div style=\"overflow-x:auto\"><table class=\"cops-table\" role=\"table\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" style=\"width:100%;table-layout:fixed;border-collapse:separate;border-spacing:0;border:1px solid #cbd5e1;border-radius:8px;overflow:hidden;font-size:12px\"><thead><tr style=\"background:#e2e8f0\">",
    paste0("<th width=\"", c("14%", "15%", "12%", "8%", "18%", "18%", "15%"), "\" style=\"padding:8px 6px;text-align:left;font-size:9px;text-transform:uppercase;color:#475569;white-space:normal;overflow-wrap:anywhere;word-break:break-word\">", c("Hostname", "Value", "Cluster", "Rack", "Triggered at", "Recovered at", "State"), "</th>", collapse = ""),
    "</tr></thead><tbody>", paste(row_html, collapse = ""), "</tbody></table></div>",
    "<div style=\"margin-top:16px;font-size:11px;color:#64748b\">Only nodes that triggered or recovered during this batch are shown. Times use the COPS server timezone.</div>",
    "</div>")
  preheader <- paste0(condition_name, ": ", triggered_count,
                      " triggered, ", recovered_count, " recovered")
  if (exists("cops_email_html_wrap", mode = "function")) {
    return(cops_email_html_wrap(content, max_width = 960L, preheader = preheader))
  }
  paste0("<!doctype html><html><body style=\"margin:0;background:#edf2f7;font-family:Arial,Helvetica,sans-serif\">",
         "<div style=\"max-width:960px;margin:24px auto;background:#fff;border:1px solid #dbe3ee\">",
         content, "</div></body></html>")
}

cops_rule_batch_table_text <- function(rows) {
  widths <- pmax(nchar(names(rows)), vapply(rows, function(x) max(nchar(as.character(x))), integer(1)))
  fmt <- paste(sprintf("%%-%ds", widths), collapse = " | ")
  header <- do.call(sprintf, c(list(fmt), as.list(names(rows))))
  separator <- paste(vapply(widths, function(w) paste(rep("-", w), collapse = ""), ""), collapse = "-+-")
  values <- vapply(seq_len(nrow(rows)), function(i) {
    do.call(sprintf, c(list(fmt), as.list(rows[i, , drop = FALSE])))
  }, "")
  paste(c(header, separator, values), collapse = "\n")
}

#' Stable partition key for infrastructure notification grouping.
cops_rule_transition_group_key <- function(rule, transition) {
  group_by <- cops_or_dash(rule$group_by, "rule")
  value <- switch(group_by,
    node = cops_or_dash(transition$hostname, "unassigned"),
    cluster = cops_or_dash(transition$cluster, "unassigned"),
    rack = cops_or_dash(transition$rack, "unassigned"),
    rule = "rule", scope = "scope", "rule")
  paste(group_by, value, cops_or_dash(transition$recipient_group, "default"), sep = "|")
}

#' Send each due incident-notification aggregation. A recovery joins its
#' original incident so both timestamps remain visible, while repeats retain
#' the same incident id and only create another delivery record.
cops_rules_flush_batches <- function(con = NULL, rule_id = NULL,
                                     test_mode = FALSE, force = FALSE,
                                     now = Sys.time(), transition_ids = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  rules <- cops_rules_list(con)
  if (!is.null(rule_id)) rules <- rules[rules$rule_id == rule_id, , drop = FALSE]
  results <- list()

  for (i in seq_len(nrow(rules))) {
    rule <- as.list(rules[i, , drop = FALSE])
    window <- suppressWarnings(as.integer(rule$batch_window_seconds %||% 0L))
    if (is.na(window) || window < 0L) window <- 0L
    if (identical(cops_or_dash(rule$notification_mode, "legacy_digest"), "legacy_digest")) {
      window <- max(60L, window)
    }
    pending <- DBI::dbGetQuery(con,
      "SELECT * FROM notification_rule_transitions
       WHERE rule_id = ? AND test_mode = ? AND status = 'PENDING'
       ORDER BY observed_epoch, hostname",
      params = list(rule$rule_id, as.integer(isTRUE(test_mode))))
    if (!is.null(transition_ids)) {
      pending <- pending[pending$transition_id %in% transition_ids, , drop = FALSE]
    }
    if (nrow(pending) == 0) next
    pending$window_start <- if (window == 0L) min(pending$observed_epoch) else
      floor(pending$observed_epoch / window) * window
    due_starts <- if (window == 0L) unique(pending$window_start) else unique(pending$window_start[
      isTRUE(force) | (pending$window_start + window <= as.integer(as.numeric(now)))])
    for (start in due_starts) {
      due <- pending[pending$window_start == start, , drop = FALSE]
      if (!nrow(due)) next
      due$group_key <- vapply(seq_len(nrow(due)), function(index) {
        cops_rule_transition_group_key(rule, as.list(due[index, , drop = FALSE]))
      }, "")
      for (group_key in unique(due$group_key)) {
        selected_all <- due[due$group_key == group_key, , drop = FALSE]
        selected <- selected_all[as.integer(selected_all$notify %||% 1L) == 1L, , drop = FALSE]
        end <- if (window == 0L) as.integer(as.numeric(now)) + 1L else start + window
        # Non-notifying lifecycle transitions remain auditable but never enter
        # the outbox.
        if (!nrow(selected)) {
          placeholders <- paste(rep("?", nrow(selected_all)), collapse = ",")
          DBI::dbExecute(con, paste0(
            "UPDATE notification_rule_transitions SET status='RECORDED' WHERE transition_id IN (",
            placeholders, ")"), params = as.list(selected_all$transition_id))
          next
        }
        all_transitions <- DBI::dbGetQuery(con,
          "SELECT * FROM notification_rule_transitions
           WHERE rule_id = ? AND test_mode = ? ORDER BY observed_epoch",
          params = list(rule$rule_id, as.integer(isTRUE(test_mode))))
        incident_transitions <- all_transitions[
          all_transitions$incident_id %in% selected$incident_id &
            all_transitions$observed_epoch < end, , drop = FALSE]
        rows <- cops_rule_batch_rows(incident_transitions)
        display_tz <- Sys.timezone()
        if (is.na(display_tz) || !nzchar(display_tz)) display_tz <- "UTC"
        start_text <- format(as.POSIXct(start, origin = "1970-01-01", tz = display_tz),
                             "%b %d, %Y %I:%M %p %Z", tz = display_tz)
        end_text <- if (window == 0L) "Immediate" else format(
          as.POSIXct(end, origin = "1970-01-01", tz = display_tz),
          "%b %d, %Y %I:%M %p %Z", tz = display_tz)
        triggered_count <- sum(selected$transition == "TRIGGERED")
        recovered_count <- sum(selected$transition == "RECOVERED")
        repeat_count <- sum(selected$transition == "REPEAT")
        escalated_count <- sum(selected$transition == "ESCALATED")
        dev_tag <- cops_notify_dev_tag()
        condition_name <- cops_rule_suggested_name(rule)
        all_recovered <- recovered_count > 0L && recovered_count == nrow(selected)
        service_rule <- identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")
        subject_core <- if (service_rule && all_recovered) {
          paste0(rule$service_name, " - ", recovered_count, " node", if (recovered_count == 1L) "" else "s", " recovered")
        } else if (service_rule) {
          paste0(rule$service_name, " down - ", nrow(rows), " node", if (nrow(rows) == 1L) "" else "s")
        } else paste0(condition_name, " - ", triggered_count, " triggered, ", recovered_count, " recovered")
        status_tag <- if (all_recovered) "RECOVERED" else cops_or_dash(rule$severity, "ALERT")
        extra_tag <- if (escalated_count > 0L) "[ESCALATED]" else if (repeat_count > 0L) "[REPEAT]" else ""
        subject <- paste0(dev_tag, if (nzchar(dev_tag)) " " else "",
          if (isTRUE(test_mode)) "[COPS TEST] " else "",
          "[COPS][", status_tag, "]", extra_tag, " ", subject_core)
        body <- paste0("Rule: ", rule$name, "\nCondition: ", condition_name,
          "\nScope: ", cops_rule_scope_label(rule), "\nNotification window: ",
          start_text, if (window == 0L) "" else paste0(" through ", end_text), "\n\n",
          cops_rule_batch_table_text(rows))
        body_html <- cops_rule_batch_table_html(rows, rule, start_text, end_text,
          triggered_count = triggered_count, recovered_count = recovered_count)
        batch_key <- paste(rule$rule_id, start, group_key,
          digest::digest(paste(selected$transition_id, collapse = "|"), "sha1", serialize = FALSE),
          as.integer(isTRUE(test_mode)), sep = "|")
        event_id <- paste0("EVB-", substr(digest::digest(batch_key, "sha1", serialize = FALSE), 1, 32))
        event_status <- if (all_recovered) "RECOVERED" else "OPEN"
        DBI::dbExecute(con,
          "INSERT OR IGNORE INTO notification_rule_events (
            event_id, rule_id, hostname, event_type, severity, status, summary,
            details, current_value, previous_value, threshold, triggered_at,
            resolved_at, last_seen, occurrence_count, test_mode, metadata
          ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
          params = list(event_id, rule$rule_id, "", cops_or_dash(rule$condition_type, rule$metric),
            cops_or_dash(rule$severity, "ALERT"), event_status, subject, body,
            paste(rows$State, collapse = ","), "", cops_na_text(rule$threshold),
            format(now, "%Y-%m-%dT%H:%M:%S%z"),
            if (all_recovered) format(now, "%Y-%m-%dT%H:%M:%S%z") else NA_character_,
            format(now, "%Y-%m-%dT%H:%M:%S%z"), nrow(rows), as.integer(isTRUE(test_mode)),
            as.character(jsonlite::toJSON(list(window_start = start_text, window_end = end_text,
              triggered = triggered_count, recovered = recovered_count, repeats = repeat_count,
              escalated = escalated_count, group = group_key,
              incident_ids = unique(selected$incident_id)), auto_unbox = TRUE))))
        recipient_override <- unique(na.omit(selected$recipient_group))
        recipient_override <- recipient_override[nzchar(recipient_override)]
        recipients <- if (isTRUE(test_mode)) cops_notify_test_recipient()
          else if (length(recipient_override)) {
            override_rule <- rule
            override_rule$recipient_group <- recipient_override[1]
            cops_rule_recipients(override_rule)
          } else cops_rule_recipients(rule)
        message_ids <- character()
        for (recipient in recipients) {
          recipient <- cops_sanitize_recipient(recipient)
          if (!nzchar(recipient)) next
          message_ids <- c(message_ids, cops_notify_queue(recipient,
            if (isTRUE(test_mode)) "rule_test" else if (all_recovered) "rule_recovery" else "rule_alert",
            subject, body, body_html = body_html, event_id = event_id,
            test_mode = test_mode, dedupe_key = paste(batch_key, tolower(recipient), sep = "|"), con = con))
        }
        placeholders <- paste(rep("?", nrow(selected_all)), collapse = ",")
        DBI::dbExecute(con, paste0(
          "UPDATE notification_rule_transitions SET status='BATCHED', batch_id=? WHERE transition_id IN (",
          placeholders, ")"), params = c(list(event_id), as.list(selected_all$transition_id)))
        if (triggered_count > 0L && !isTRUE(test_mode)) DBI::dbExecute(con,
          "UPDATE notification_rules SET last_triggered=?, trigger_count=trigger_count+? WHERE rule_id=?",
          params = list(format(now, "%Y-%m-%dT%H:%M:%S%z"), triggered_count, rule$rule_id))
        if (length(unique(selected$incident_id))) {
          incident_placeholders <- paste(rep("?", length(unique(selected$incident_id))), collapse = ",")
          DBI::dbExecute(con, paste0("UPDATE notification_incidents SET notification_count=notification_count+1",
            ", recovery_count=recovery_count+", as.integer(recovered_count > 0L),
            ", escalation_count=escalation_count+", as.integer(escalated_count > 0L),
            " WHERE incident_id IN (", incident_placeholders, ")"),
            params = as.list(unique(selected$incident_id)))
        }
        results[[length(results) + 1L]] <- list(event_id = event_id,
          message_ids = message_ids, rows = rows, window_start = start, window_end = end)
      }
    }
  }
  invisible(results)
}

#' Evaluate all enabled rules against a snapshot.
cops_rules_evaluate <- function(data, con = NULL, now = Sys.time()) {
  if (!cops_notify_enabled()) {
    cops_notify_suppress_audit("RULES_EVAL_SUPPRESSED", reason = "notifications_disabled")
    return(invisible(NULL))
  }

  cops_rules_sync_generated_names(con)
  rules <- cops_rules_list(con)
  rules <- rules[rules$enabled == 1L, , drop = FALSE]
  if (nrow(rules) == 0) return(invisible(NULL))

  # Build the metric registry once per cycle, not per rule.
  if (is.null(data$meta)) data$meta <- list()
  data$meta$metric_registry <- cops_metric_registry(data)

  errors <- character(0)
  for (i in seq_len(nrow(rules))) {
    rule <- as.list(rules[i, , drop = FALSE])
    tryCatch({
      health <- if (identical(cops_or_dash(rule$condition_type, "metric_threshold"),
                              "service_availability")) {
        coverage <- cops_service_catalog_coverage(rule, data, con)
        list(status = if (coverage$observed_count == coverage$scope_count && coverage$scope_count > 0L) "OK"
          else if (coverage$observed_count > 0L) "PARTIAL" else "NO_DATA",
          valid = coverage$scope_count > 0L && coverage$observed_count > 0L,
          scope_count = coverage$scope_count, metric_count = coverage$observed_count,
          detail = coverage$detail)
      } else cops_rule_metric_health(rule, data, data$meta$metric_registry)
      cops_rule_store_health(rule$rule_id, health, con)
      if (!isTRUE(health$valid)) {
        errors <- c(errors, paste0("Rule ", rule$rule_id, ": ", health$detail))
      }
      # Missing telemetry is itself an input to the incident policy. Skipping
      # every node when the entire metric disappears would freeze active
      # incidents and let persistence timers cross gaps in evidence.
      if (isTRUE(health$valid) ||
          (!identical(cops_or_dash(rule$notification_mode, "legacy_digest"), "legacy_digest") &&
           isTRUE(health$scope_count > 0L))) {
        if (identical(cops_or_dash(rule$notification_mode, "legacy_digest"), "legacy_digest")) {
          cops_rules_collect_grouped(rule, data, con)
        } else {
          cops_incident_evaluate_rule(rule, data, con, now = now)
        }
      }
    }, error = function(e) {
      detail <- paste0("Rule ", rule$rule_id, " failed to evaluate: ", conditionMessage(e))
      errors <<- c(errors, detail)
      try(cops_rule_store_health(rule$rule_id, list(
        status = "ERROR", valid = FALSE, scope_count = 0L,
        metric_count = 0L, detail = detail), con), silent = TRUE)
      warning(detail)
    })
  }
  tryCatch(cops_rules_flush_batches(con = con, now = now), error = function(e) {
    detail <- paste0("Rule batch delivery failed: ", conditionMessage(e))
    errors <<- c(errors, detail)
    warning(detail)
  })
  invisible(errors)
}

# -----------------------------------------------------------------------------
# Rule state helpers
# -----------------------------------------------------------------------------

cops_rule_get_state <- function(rule_id, hostname, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  row <- DBI::dbGetQuery(con,
    "SELECT * FROM notification_rule_state WHERE rule_id = ? AND hostname = ?",
    params = list(rule_id, hostname))
  if (nrow(row) == 0) return(NULL)
  as.list(row[1, , drop = FALSE])
}

cops_rule_set_state <- function(rule_id, hostname, state, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  existing <- cops_rule_get_state(rule_id, hostname, con) %||% list()
  columns <- c("triggered_at", "recovered_at", "last_value", "last_evaluated",
    "fingerprint", "severity", "active", "active_incident_id",
    "lifecycle_state", "pending_since", "recovering_since",
    "last_notification_at", "repeat_count", "escalated_at",
    "suppressed_reason", "missing_since", "last_observed_state")
  values <- lapply(columns, function(column) {
    if (column %in% names(state)) state[[column]] else existing[[column]]
  })
  names(values) <- columns
  if (is.null(values$last_evaluated)) values$last_evaluated <- now
  if (is.null(values$lifecycle_state)) values$lifecycle_state <- "NORMAL"
  values$active <- as.integer(isTRUE(as.integer(values$active %||% 0L) == 1L))
  values$repeat_count <- as.integer(values$repeat_count %||% 0L)
  params <- c(list(rule_id, hostname), lapply(columns, function(column) cops_na_text(values[[column]])))
  DBI::dbExecute(con,
    paste0("INSERT OR REPLACE INTO notification_rule_state (rule_id,hostname,",
      paste(columns, collapse = ","), ") VALUES (",
      paste(rep("?", length(columns) + 2L), collapse = ","), ")"), params = params)
}

cops_rule_resolve <- function(rule_id, hostname, now_str, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  rule <- cops_rule_get(rule_id, con)
  state <- cops_rule_get_state(rule_id, hostname, con)
  if (is.null(rule) || is.null(state)) return(invisible(NULL))

  # Resolve any open rule event.
  DBI::dbExecute(con,
    "UPDATE notification_rule_events SET status = 'RECOVERED', resolved_at = ?
     WHERE rule_id = ? AND hostname = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(now_str, rule_id, hostname))

  # Queue recovery message if enabled.
  if (isTRUE(as.integer(rule$recovery_enabled) == 1)) {
    cops_rule_queue_recovery(rule, hostname, state, con)
  }

  # Clear state.
  cops_rule_set_state(rule_id, hostname, list(
    triggered_at = NULL, recovered_at = now_str, last_value = state$last_value,
    last_evaluated = now_str, fingerprint = state$fingerprint, severity = rule$severity), con)
}

# -----------------------------------------------------------------------------
# Event creation and queuing
# -----------------------------------------------------------------------------

cops_rule_fingerprint <- function(rule, hostname) {
  # Include the rule condition in the fingerprint so that changes to the
  # threshold, operator, metric, scope, etc. invalidate stale state and
  # prevent a flood of false recoveries when a rule is re-enabled or edited.
  parts <- c(
    rule$rule_id, hostname,
    cops_or_dash(rule$condition_type, "metric_threshold"),
    cops_or_dash(rule$metric, ""),
    cops_or_dash(rule$service_name, ""),
    cops_or_dash(rule$service_expected_state, ""),
    cops_or_dash(rule$service_expectation, ""),
    cops_or_dash(rule$operator, ""),
    cops_or_dash(rule$threshold, ""),
    cops_or_dash(rule$threshold2, ""),
    cops_or_dash(rule$scope_type, ""),
    cops_or_dash(rule$scope_value, ""),
    cops_or_dash(rule$duration, ""),
    cops_or_dash(rule$severity, ""),
    cops_or_dash(rule$recovery_enabled, ""),
    cops_or_dash(rule$recovery_operator, ""),
    cops_or_dash(rule$recovery_threshold, ""),
    cops_or_dash(rule$recovery_duration, ""),
    cops_or_dash(rule$missing_data_policy, "")
  )
  digest::digest(paste(parts, collapse = "|"), "sha1", serialize = FALSE)
}

cops_rule_create_event <- function(rule, node, hostname, val, raw, unit, fingerprint, now_str, test_mode = FALSE, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  # Deduplicate: if an open event already exists for this rule/host and
  # test/production mode, just update.  Test events must never suppress
  # production events.
  test_mode_i <- as.integer(isTRUE(test_mode))
  existing <- DBI::dbGetQuery(con,
    "SELECT event_id, status, occurrence_count FROM notification_rule_events
     WHERE rule_id = ? AND hostname = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
    params = list(rule$rule_id, hostname, test_mode_i))

  if (nrow(existing) > 0) {
    DBI::dbExecute(con,
      "UPDATE notification_rule_events SET last_seen = ?, current_value = ?,
         occurrence_count = occurrence_count + 1
       WHERE rule_id = ? AND hostname = ? AND test_mode = ? AND status IN ('OPEN','ACKNOWLEDGED')",
      params = list(now_str, cops_na_text(raw), rule$rule_id, hostname, test_mode_i))
    return(invisible(NULL))
  }

  event_id <- paste0("EVR", format(Sys.time(), "%Y%m%d%H%M%OS3"), "-",
                     paste0(sample(c(letters, 0:9), 8, TRUE), collapse = ""))
  summary <- cops_rule_render_text(rule$subject_template, rule, node, hostname, val, raw, unit, "")
  details <- cops_rule_render_text(rule$body_template, rule, node, hostname, val, raw, unit, "", escape = FALSE)

  DBI::dbExecute(con,
    "INSERT INTO notification_rule_events (
      event_id, rule_id, hostname, event_type, severity, status, summary, details,
      current_value, previous_value, threshold, triggered_at, last_seen, occurrence_count, test_mode, metadata
    ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
    params = list(
      event_id, rule$rule_id, hostname, cops_na_text(rule$metric),
      cops_na_text(rule$severity), "OPEN",
      cops_na_text(summary), cops_na_text(details),
      cops_na_text(raw), "", cops_na_text(rule$threshold),
      now_str, now_str, 1L, as.integer(isTRUE(test_mode)), ""))

  # Update rule counter.
  DBI::dbExecute(con,
    "UPDATE notification_rules SET last_triggered = ?, trigger_count = trigger_count + 1 WHERE rule_id = ?",
    params = list(now_str, rule$rule_id))

  # Queue to outbox.
  cops_rule_queue_email(rule, hostname, val, raw, unit, summary, details, event_id, test_mode, con)
}

cops_rule_queue_email <- function(rule, hostname, val, raw, unit, subject, body, event_id = NULL, test_mode = FALSE, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  if (isTRUE(test_mode)) {
    # Test messages are always sent to the authorized test recipient,
    # never to the rule's production recipients.
    recipients <- cops_notify_test_recipient()
  } else {
    recipients <- cops_rule_recipients(rule)
  }
  for (recipient in recipients) {
    recipient <- cops_sanitize_recipient(recipient)
    if (!nzchar(recipient)) next
    cops_notify_queue(recipient, if(test_mode) "rule_test" else "rule_alert", subject, body,
                     event_id = event_id, test_mode = test_mode, con = con)
  }
}

cops_rule_queue_recovery <- function(rule, hostname, state, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  # Resolve the unit for the rule metric so recovery templates can use it.
  def <- cops_rule_metric_def(rule$metric)
  unit <- if (!is.null(def) && !is.null(def$unit)) def$unit else ""

  # Fetch a representative node for rendering.
  node <- list(hostname = hostname)
  subject <- if (nzchar(as.character(rule$recovery_subject_template %||% ""))) {
    cops_rule_render_text(rule$recovery_subject_template, rule, node, hostname, "", state$last_value, unit, "RECOVERED")
  } else {
    paste0("[COPS][RECOVERED] ", hostname, " - ", rule$name)
  }
  body <- if (nzchar(as.character(rule$recovery_body_template %||% ""))) {
    cops_rule_render_text(rule$recovery_body_template, rule, node, hostname, "", state$last_value, unit, "RECOVERED", escape = FALSE)
  } else {
    paste0("Rule '", rule$name, "' recovered on ", hostname, ".")
  }

  recipients <- cops_rule_recipients(rule)
  for (recipient in recipients) {
    recipient <- cops_sanitize_recipient(recipient)
    if (!nzchar(recipient)) next
    cops_notify_queue(recipient, "rule_recovery", subject, body, con = con)
  }
}

cops_rule_validate <- function(rule, con = NULL) {
  errors <- character(0)

  if (is.null(rule) || !is.list(rule)) return("Invalid rule object")

  name <- trimws(cops_or_dash(rule$name, ""))
  if (!nzchar(name)) errors <- c(errors, "Rule name is required")
  if (nchar(name) > 200) errors <- c(errors, "Rule name must be 200 characters or fewer")

  condition_type <- cops_or_dash(rule$condition_type, "metric_threshold")
  if (!(condition_type %in% c("metric_threshold", "service_availability"))) {
    errors <- c(errors, paste0("Condition type is not valid: ", condition_type))
  }
  metric <- cops_or_dash(rule$metric, "")
  if (identical(condition_type, "metric_threshold") && !nzchar(metric)) {
    errors <- c(errors, "Metric is required")
  }
  snapshot <- if (exists("cops_cache_read_full", mode = "function")) {
    tryCatch(cops_cache_read_full(), error = function(e) NULL)
  } else NULL
  if (is.null(snapshot) && exists("cops_cache_read", mode = "function")) {
    # Fixture/tests may stub only cops_cache_read — honour that seam.
    snapshot <- tryCatch(cops_cache_read(), error = function(e) NULL)
  }
  registry <- if (!is.null(snapshot) && !is.null(snapshot$nodes)) {
    tryCatch(cops_metric_registry(snapshot), error = function(e) COPS_RULE_METRICS)
  } else COPS_RULE_METRICS
  if (identical(condition_type, "metric_threshold") && nzchar(metric) &&
      is.null(cops_rule_metric_def(metric, registry))) {
    errors <- c(errors, paste0("Metric is not registered: ", metric))
  }

  op <- cops_or_dash(rule$operator, "")
  if (!nzchar(op)) errors <- c(errors, "Operator is required")
  if (identical(condition_type, "service_availability")) {
    service <- cops_or_dash(rule$service_name, "")
    if (!cops_service_name_valid(service)) {
      errors <- c(errors, "Select a valid discovered .service unit")
    }
    if (!(op %in% c("not_running"))) {
      errors <- c(errors, "Service Availability currently supports 'Service is not running'")
    }
    if (!identical(toupper(cops_or_dash(rule$service_expected_state, "RUNNING")), "RUNNING")) {
      errors <- c(errors, "Service expected state must be RUNNING")
    }
    if (!(cops_or_dash(rule$service_expectation, "selected_scope") %in%
          c("selected_scope", "observed"))) {
      errors <- c(errors, "Service expectation must use the selected scope or previously observed nodes")
    }
  } else if (!is.null(cops_rule_metric_def(metric, registry))) {
    definition <- cops_rule_metric_def(metric, registry)
    data_type <- cops_or_dash(definition$data_type, "numeric")
    numeric_ops <- c(">", ">=", "<", "<=", "=", "==", "!=", "between", "outside")
    state_ops <- c("equals", "does_not_equal", "changes_to", "changes_from")
    if (metric %in% c("ssh_status", "bmc_status")) {
      state_ops <- c(state_ops, "becomes_unavailable", "remains_unavailable", "recovers")
    }
    allowed <- if (identical(data_type, "state")) state_ops else numeric_ops
    if (nzchar(op) && !(op %in% allowed)) {
      errors <- c(errors, paste0("Operator '", op, "' is not valid for ",
        cops_or_dash(definition$label, metric)))
    }
  }

  needs_threshold <- identical(condition_type, "metric_threshold") &&
    !op %in% c("becomes_unavailable", "remains_unavailable", "recovers")
  threshold <- cops_or_dash(rule$threshold, "")
  if (needs_threshold) {
    if (!nzchar(threshold)) {
      errors <- c(errors, "Threshold is required for this operator")
    } else if (!op %in% c("equals", "does_not_equal", "contains", "does_not_contain",
                           "changes_to", "changes_from") &&
               is.na(suppressWarnings(as.numeric(threshold)))) {
      errors <- c(errors, "Threshold must be numeric for this operator")
    }
  }

  if (op %in% c("between", "outside")) {
    t2 <- cops_or_dash(rule$threshold2, "")
    if (!nzchar(t2) || is.na(suppressWarnings(as.numeric(t2)))) {
      errors <- c(errors, "Threshold 2 is required for the selected operator")
    }
  }

  st <- cops_or_dash(rule$scope_type, "all")
  # `profile`/`node_profile` are the canonical names; `node_type` is the
  # legacy compatibility key kept for existing rules.
  valid_scope_types <- c("all", "all_infrastructure", "node", "nodes",
                         "cluster", "clusters", "rack", "node_type",
                         "node_profile", "profile",
                         "has_gpu", "cpu_nodes", "gpu_nodes")
  if (!nzchar(st)) errors <- c(errors, "Scope type is required")
  if (nzchar(st) && !(st %in% valid_scope_types)) {
    errors <- c(errors, paste0("Scope type is not valid: ", st))
  }
  needs_scope <- st %in% c("node", "nodes", "cluster", "clusters", "rack",
                           "node_type", "node_profile", "profile")
  sv <- cops_or_dash(rule$scope_value, "")
  if (needs_scope && !nzchar(sv)) {
    errors <- c(errors, "Scope value is required for the selected scope")
  }

  severity <- cops_or_dash(rule$severity, "")
  if (!nzchar(severity)) errors <- c(errors, "Severity is required")

  rg <- cops_or_dash(rule$recipient_group, "")
  if (!nzchar(rg)) errors <- c(errors, "Recipient group is required")
  enabled <- isTRUE(as.logical(rule$enabled) == TRUE)
  if (enabled && nzchar(rg)) {
    group <- COPS_NOTIFICATION_CFG$groups[[rg]]
    if (is.null(group)) {
      errors <- c(errors, paste0("Recipient group does not exist: ", rg))
    } else if (!isTRUE(group$enabled)) {
      errors <- c(errors, paste0("Recipient group is disabled: ", rg))
    } else {
      addresses <- trimws(as.character(unlist(group$recipients %||% list())))
      addresses <- addresses[nzchar(addresses)]
      if (length(addresses) == 0 || !all(vapply(addresses, cops_email_valid, logical(1)))) {
        errors <- c(errors, paste0("Recipient group has no valid email addresses: ", rg))
      }
    }
  }

  dur <- suppressWarnings(as.integer(cops_or_dash(rule$duration, 0)))
  if (is.na(dur) || dur < 0) errors <- c(errors, "Duration must be a non-negative integer")

  cd <- suppressWarnings(as.integer(cops_or_dash(rule$cooldown_seconds, 0)))
  if (is.na(cd) || cd < 0) errors <- c(errors, "Cooldown must be a non-negative integer")

  recovery_duration <- suppressWarnings(as.integer(cops_or_dash(rule$recovery_duration, 0)))
  if (is.na(recovery_duration) || recovery_duration < 0) {
    errors <- c(errors, "Recovery persistence must be a non-negative integer")
  }
  repeat_interval <- suppressWarnings(as.integer(cops_or_dash(rule$repeat_interval, 0)))
  if (is.na(repeat_interval) || repeat_interval < 0) {
    errors <- c(errors, "Repeat interval must be a non-negative integer")
  }
  batch <- suppressWarnings(as.integer(cops_or_dash(rule$batch_window_seconds, 0)))
  if (is.na(batch) || batch < 0 || (batch > 0 && batch < 60)) {
    errors <- c(errors, "Aggregation window must be immediate or at least 60 seconds")
  }
  if (!(cops_or_dash(rule$notification_mode, "incident") %in%
        c("incident", "trigger_once", "trigger_recovery", "repeat", "escalate", "digest", "legacy_digest"))) {
    errors <- c(errors, "Notification behavior is not valid")
  }
  if (!(cops_or_dash(rule$group_by, "rule") %in% c("node", "rule", "cluster", "rack", "scope"))) {
    errors <- c(errors, "Notification grouping is not valid")
  }
  if (!(cops_or_dash(rule$missing_data_policy, "mark_unknown") %in%
        c("ignore", "mark_unknown", "warning", "data_quality_incident"))) {
    errors <- c(errors, "Missing telemetry policy is not valid")
  }
  mode <- cops_or_dash(rule$notification_mode, "incident")
  if (identical(mode, "repeat") && (!is.finite(repeat_interval) || repeat_interval < 60L)) {
    errors <- c(errors, "Repeat-while-active requires an interval of at least 60 seconds")
  }
  escalation_after <- suppressWarnings(as.integer(cops_or_dash(rule$escalation_after_seconds, 0)))
  escalation_group <- cops_or_dash(rule$escalation_recipient_group, "")
  if (identical(mode, "escalate")) {
    if (is.na(escalation_after) || escalation_after < 60L) {
      errors <- c(errors, "Escalation requires a delay of at least 60 seconds")
    }
    group <- COPS_NOTIFICATION_CFG$groups[[escalation_group]]
    if (!nzchar(escalation_group) || is.null(group) || !isTRUE(group$enabled)) {
      errors <- c(errors, "Escalation requires an enabled recipient group")
    }
  }

  if (enabled && !is.null(snapshot) && !is.null(snapshot$nodes) &&
      (identical(condition_type, "service_availability") ||
       !is.null(cops_rule_metric_def(metric, registry)))) {
    health <- if (identical(condition_type, "service_availability")) {
      coverage <- cops_service_catalog_coverage(rule, snapshot, con)
      list(valid = coverage$scope_count > 0L && coverage$observed_count > 0L,
           detail = coverage$detail)
    } else cops_rule_metric_health(rule, snapshot, registry)
    if (!isTRUE(health$valid)) errors <- c(errors, health$detail)
  }

  if (length(errors) > 0) return(paste(errors, collapse = "; "))
  invisible(TRUE)
}

cops_rule_recipients <- function(rule, validate = FALSE) {
  cfg <- COPS_NOTIFICATION_CFG
  group <- cops_or_dash(rule$recipient_group, "administrators")
  recipients <- character(0)
  if (!is.null(cfg$groups[[group]]) && isTRUE(cfg$groups[[group]]$enabled)) {
    recipients <- cfg$groups[[group]]$recipients
  }
  recipients <- unique(as.character(unlist(recipients)))
  recipients <- trimws(recipients)
  recipients <- recipients[nzchar(recipients)]

  if (validate) {
    valid <- if (length(recipients) > 0) vapply(recipients, cops_email_valid, logical(1)) else logical(0)
    invalid <- recipients[!valid]
    if (length(invalid) > 0) {
      warning("Invalid rule recipient address(es) for group '", group, "': ",
              paste(invalid, collapse = ", "))
    }
    return(list(recipients = recipients[valid], valid = valid, invalid = invalid))
  }

  recipients
}

# -----------------------------------------------------------------------------
# Template rendering
# -----------------------------------------------------------------------------

cops_rule_render_text <- function(template, rule, node, hostname, val, raw, unit, status = "", escape = TRUE) {
  if (is.null(template) || !nzchar(template)) return("")
  text <- template
  text <- gsub("\\{\\{rule_name\\}\\}", cops_or_dash(rule$name, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{severity\\}\\}", cops_or_dash(rule$severity, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{hostname\\}\\}", cops_or_dash(hostname, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{cluster\\}\\}", cops_or_dash(node$cluster, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{rack\\}\\}", cops_or_dash(node$rack, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{component\\}\\}", cops_or_dash(rule$metric, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{metric\\}\\}", cops_or_dash(rule$metric, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{current_value\\}\\}", cops_or_dash(raw, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{previous_value\\}\\}", "", text, fixed = FALSE)
  text <- gsub("\\{\\{threshold\\}\\}", cops_or_dash(rule$threshold, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{duration\\}\\}", cops_or_dash(rule$duration, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{timestamp\\}\\}", format(Sys.time(), "%Y-%m-%d %H:%M:%S"), text, fixed = FALSE)
  text <- gsub("\\{\\{event_id\\}\\}", cops_or_dash(status, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{recommendation\\}\\}", "", text, fixed = FALSE)
  text <- gsub("\\{\\{unit\\}\\}", cops_or_dash(unit, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{bmc_ip\\}\\}", cops_or_dash(node$bmc_ip, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{slurm_state\\}\\}", cops_or_dash(node$slurm$state, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{delta\\}\\}", "", text, fixed = FALSE)
  text <- gsub("\\{\\{window\\}\\}", "", text, fixed = FALSE)
  text <- gsub("\\{\\{status\\}\\}", cops_or_dash(status, ""), text, fixed = FALSE)
  text <- gsub("\\{\\{occurrence_count\\}\\}", "", text, fixed = FALSE)
  text <- gsub("\\{\\{first_seen\\}\\}", "", text, fixed = FALSE)
  text <- gsub("\\{\\{last_seen\\}\\}", "", text, fixed = FALSE)
  text <- gsub("\\{\\{resolved_at\\}\\}", "", text, fixed = FALSE)
  if (isTRUE(escape)) text <- cops_escape_subject(text)
  text
}

# -----------------------------------------------------------------------------
# Test rule
# -----------------------------------------------------------------------------

#' Create a synthetic event for a rule and send it through the real pipeline.
#' Returns the queued message id or NULL.
cops_rule_synthetic_node <- function(rule) {
  # Base synthetic node. Hostname, cluster, rack and type are chosen from the
  # rule scope so the node passes cops_rule_node_in_scope for the selected
  # scope type.
  st <- cops_or_dash(rule$scope_type, "all")
  sv <- cops_or_dash(rule$scope_value, "")
  first <- if (nzchar(sv)) trimws(strsplit(sv, ",", fixed = TRUE)[[1]])[1] else ""

  hostname <- "test-node"
  cluster  <- "pioneer"
  rack     <- "KH00"
  ntype    <- "CPU"
  has_gpu  <- FALSE

  if (nzchar(first)) {
    if (st %in% c("node", "nodes"))       hostname <- first
    if (st %in% c("cluster", "clusters")) cluster  <- first
    if (identical(st, "rack"))            rack     <- first
  }

  if (identical(st, "gpu_nodes") || identical(st, "has_gpu") ||
      (st %in% c("node_type", "node_profile", "profile") &&
       tolower(first) == "gpu")) {
    ntype   <- "GPU"
    has_gpu <- TRUE
  }
  if (st %in% c("node_type", "node_profile", "profile") &&
      tolower(first) == "cpu") {
    ntype <- "CPU"
    has_gpu <- FALSE
  }

  # Ensure the metric being tested has a sane container in the synthetic node
  # before we force a value.  This prevents per-component metrics from being
  # skipped because the container is missing.
  def <- cops_rule_metric_def(rule$metric)

  node <- list(
    node = hostname,
    hostname = hostname,
    cluster = cluster,
    rack = rack,
    bmc_ip = "10.0.0.1",
    type = ntype,
    has_gpu = has_gpu,
    ssh_status = "reachable",
    bmc = list(
      status = "reachable",
      cpu_temp_max_c = list(value = 70, unit = "C", status = "ok"),
      inlet_temp_c = list(value = 25, unit = "C", status = "ok"),
      power_w = list(value = 250, unit = "W", status = "ok"),
      power_state = "on"
    ),
    os = list(
      cpu_pct = 10, memory_pct = 10, load_1 = 0.5
    ),
    slurm = list(state = "IDLE"),
    power = "on"
  )

  # Force the metric to a value that satisfies the rule condition.
  thr <- suppressWarnings(as.numeric(rule$threshold))
  if (rule$operator %in% c("becomes_unavailable", "remains_unavailable")) {
    if (identical(rule$metric, "ssh_status")) node$ssh_status <- "unreachable"
    else if (identical(rule$metric, "bmc_status")) node$bmc$status <- "unreachable"
    else if (identical(rule$metric, "power_state")) node$power <- "off"
  } else if (rule$operator %in% c("equals", "changes_to")) {
    node <- cops_rule_set_metric(node, rule$metric, rule$threshold)
  } else if (rule$operator %in% c("contains")) {
    node <- cops_rule_set_metric(node, rule$metric, paste0("test-", rule$threshold))
  } else if (rule$operator %in% c("does_not_contain")) {
    node <- cops_rule_set_metric(node, rule$metric, "other-value")
  } else if (rule$operator %in% c("does_not_equal")) {
    node <- cops_rule_set_metric(node, rule$metric, paste0("not-", rule$threshold))
  } else if (rule$operator %in% c("recovers")) {
    if (identical(rule$metric, "ssh_status")) node$ssh_status <- "reachable"
    else if (identical(rule$metric, "bmc_status")) node$bmc$status <- "reachable"
  } else if (!is.na(thr)) {
    # Numeric operators: pick a value safely above/below the threshold.
    direction <- if (rule$operator %in% c(">", ">=", "between", "outside")) 1 else -1
    node <- cops_rule_set_metric(node, rule$metric, thr + 2 * direction)
    if (identical(rule$operator, "between")) {
      t2 <- suppressWarnings(as.numeric(rule$threshold2))
      if (!is.na(t2)) node <- cops_rule_set_metric(node, rule$metric, (thr + t2) / 2)
    }
  } else {
    # Fallback for any other string/state condition.
    node <- cops_rule_set_metric(node, rule$metric, rule$threshold)
  }

  node
}

#' Set a synthetic metric value at the appropriate snapshot path.
cops_rule_set_metric <- function(node, metric, value) {
  def <- cops_rule_metric_def(metric)
  if (is.null(def) || is.null(def$path)) return(node)

  path <- def$path
  n <- length(path)
  # Ensure parent containers exist so the final value can be assigned.
  for (i in seq_len(n - 1)) {
    if (is.null(node[[path[i]]])) node[[path[i]]] <- list()
  }

  # Build and evaluate an assignment expression so the root node is modified
  # in place: node[[p1]][[p2]]...[[pN]] <- as.character(value)
  expr <- quote(node)
  for (p in path) {
    expr <- substitute(e[[p]], list(e = expr, p = p))
  }
  val <- as.character(value)
  eval(bquote(.(expr) <- .(val)))
  node
}

#' Trigger a rule deliberately using a synthetic node that satisfies the
#' condition for a diagnostic email. This compatibility alias uses the same
#' restricted recipient and isolated synthetic state as the explicit test.
cops_rule_trigger <- function(rule_id, con = NULL) {
  cops_rule_test(rule_id, con = con)
}

cops_rule_test <- function(rule_id, con = NULL, test_recipient = cops_notify_test_recipient()) {
  # Preserve the argument for callers using the historical signature. The
  # configured diagnostic address is authoritative, including stale UI clients.
  test_recipient <- cops_notify_test_recipient()
  if (!cops_notify_enabled()) {
    cops_notify_audit_log("RULE_TEST_SUPPRESSED", reason = rule_id, result = "notifications_disabled")
    return(list(rule_id = rule_id, event_id = NA_character_, msg_id = NA_character_,
      recipient = test_recipient, subject = NA_character_, body = NA_character_,
      status = "NOTIFICATIONS_DISABLED", transport = NA_character_,
      error = "Notifications are disabled."))
  }

  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  rule <- cops_rule_get(rule_id, con)
  if (is.null(rule)) stop("Rule not found: ", rule_id)

  node <- cops_rule_synthetic_node(rule)
  service <- identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")
  node$node <- node$hostname <- if (service) "synthetic-service-test" else "synthetic-rule-test"
  observation <- if (service) list(raw = "FAILED", unit = "") else {
    cops_rule_extract_metric(node, rule$metric)
  }
  # The test exercises rendering and delivery even when a dynamic metric is
  # unavailable in a synthetic fixture. It never evaluates real node state.
  value <- cops_or_dash(observation$raw, cops_or_dash(rule$threshold, "Synthetic test"))
  batches <- cops_notify_with_savepoint(con, function() {
    transition_id <- cops_rule_transition_add(rule, node$hostname, node, "TRIGGERED",
      value, cops_or_dash(observation$unit, ""), cops_rule_transition_id("INC"),
      test_mode = TRUE, con = con)
    cops_rules_flush_batches(con, rule_id = rule$rule_id, test_mode = TRUE,
      force = TRUE, transition_ids = transition_id)
  })
  message_ids <- unique(unlist(lapply(batches, `[[`, "message_ids"), use.names = FALSE))
  message_ids <- message_ids[!is.na(message_ids) & nzchar(message_ids)]
  if (length(message_ids)) cops_notify_process_outbox(con = con, message_ids = message_ids)

  msg <- if (length(message_ids)) DBI::dbGetQuery(con,
    "SELECT message_id, event_id, recipient, subject, body_text, status, error_summary, transport
     FROM outbox WHERE message_id = ?", params = list(message_ids[1])) else data.frame()
  cops_notify_audit_log("RULE_TESTED", reason = rule$rule_id,
    result = if (nrow(msg)) msg$status[1] else "none")
  list(rule_id = rule_id,
    event_id = if (nrow(msg)) msg$event_id[1] else NA_character_,
    msg_id = if (nrow(msg)) msg$message_id[1] else NA_character_,
    recipient = if (nrow(msg)) msg$recipient[1] else test_recipient,
    subject = if (nrow(msg)) msg$subject[1] else NA_character_,
    body = if (nrow(msg)) msg$body_text[1] else NA_character_,
    status = if (nrow(msg)) msg$status[1] else "NO_MESSAGE",
    transport = if (nrow(msg)) msg$transport[1] else NA_character_,
    error = if (nrow(msg)) msg$error_summary[1] else NA_character_)
}

# -----------------------------------------------------------------------------
# JSON import/export
# -----------------------------------------------------------------------------

cops_rule_to_json <- function(rule_id, con = NULL) {
  r <- cops_rule_export(rule_id, con)
  if (is.null(r)) return(NULL)
  jsonlite::toJSON(r, pretty = TRUE, auto_unbox = TRUE, na = "null")
}

cops_rule_from_json <- function(text, con = NULL, actor = "system") {
  obj <- tryCatch(jsonlite::fromJSON(text, simplifyVector = FALSE), error = function(e) stop("Invalid JSON"))
  cops_rule_import(obj, con, actor)
}

# -----------------------------------------------------------------------------
# Default rule factory
# -----------------------------------------------------------------------------

cops_rule_default <- function(name = "New Rule", metric = "cpu_temp_max_c") {
  def <- cops_rule_metric_def(metric)
  unit <- if (!is.null(def)) def$unit else ""
  rule <- list(
    rule_id = NULL,
    name = name,
    description = "",
    enabled = FALSE,
    is_builtin = FALSE,
    schema_version = 2L,
    condition_type = "metric_threshold",
    metric = metric,
    metric_source = "",
    operator = ">=",
    threshold = "85",
    threshold2 = "",
    duration = 0,
    scope_type = "all",
    scope_value = "",
    severity = "CRITICAL",
    notification_type = "ALERT",
    recipient_group = "hardware",
    # Use plain ASCII text only (hyphen instead of em-dash, no degree sign)
    # to avoid Postfix SMTPUTF8 bounce on relays that do not advertise SMTPUTF8.
    subject_template = "[COPS][{{severity}}] {{hostname}} - {{metric}} {{current_value}} {{unit}}",
    body_template = paste0(
      "COPS detected a condition on {{hostname}}.\n\n",
      "Rule:      {{rule_name}}\n",
      "Severity:  {{severity}}\n",
      "Metric:    {{metric}}\n",
      "Value:     {{current_value}} {{unit}}\n",
      "Threshold: {{threshold}} {{unit}}\n",
      "Cluster:   {{cluster}}\n",
      "Rack:      {{rack}}\n",
      "Detected:  {{timestamp}}\n"),

    recovery_enabled = FALSE,
    recovery_operator = "<=",
    recovery_threshold = "",
    recovery_subject_template = "[COPS][RECOVERED] {{hostname}} - {{rule_name}}",
    recovery_body_template = paste0(
      "The condition that triggered rule '{{rule_name}}' has recovered on {{hostname}}.\n\n",
      "Metric:    {{metric}}\n",
      "Value:     {{current_value}} {{unit}}\n",
      "Threshold: {{threshold}} {{unit}}\n",
      "Cluster:   {{cluster}}\n",
      "Rack:      {{rack}}\n",
      "Recovered: {{timestamp}}\n"),
    recovery_duration = 0,
    notify_on_trigger = TRUE,
    notify_on_recovery = TRUE,
    notification_mode = "trigger_recovery",
    aggregation_mode = "window",
    group_by = "rule",
    missing_data_policy = "mark_unknown",
    service_name = "",
    service_expected_state = "RUNNING",
    service_expectation = "selected_scope",
    escalation_after_seconds = 0,
    escalation_recipient_group = "",
    cooldown_seconds = 0,
    repeat_interval = 0,
    batch_window_seconds = 300,
    schedule = "",
    logical_type = "basic",
    conditions = ""
  )
  rule$name <- cops_rule_suggested_name(rule)
  rule
}

#' Status helpers used by rule table and detail panel.
cops_rule_condition_status <- function(state, events) {
  if (!is.null(events) && nrow(events) > 0) {
    if (any(events$status == "OPEN")) return("Triggered")
    if (any(events$status == "RECOVERED")) return("Recovered")
  }
  if (!is.null(state) && !is.null(state$triggered_at) &&
      !is.na(state$triggered_at) && nzchar(as.character(state$triggered_at))) {
    return("Triggered")
  }
  "Healthy"
}

cops_rule_email_status <- function(outbox) {
  if (is.null(outbox) || nrow(outbox) == 0) return("Not Required")
  latest <- as.character(outbox$status[1])
  if (latest %in% c("PENDING", "RETRY")) return("Queued/Sending")
  if (latest == "SENT") return("Sent")
  if (latest == "SUPPRESSED") return("Suppressed")
  if (latest == "FAILED") return("Failed")
  latest
}

#' Unified rule status for table and detail panel.
cops_rule_status <- function(rule_id, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  events <- DBI::dbGetQuery(con,
    "SELECT event_id, status, current_value, triggered_at, resolved_at
     FROM notification_rule_events
     WHERE rule_id = ? AND test_mode = 0
     ORDER BY triggered_at DESC LIMIT 10",
    params = list(rule_id))

  state <- DBI::dbGetQuery(con,
    "SELECT
       coalesce(sum(CASE WHEN active = 1 THEN 1 ELSE 0 END),0) AS active_count,
       coalesce(sum(CASE WHEN active = 0 AND triggered_at IS NOT NULL AND triggered_at != '' THEN 1 ELSE 0 END),0) AS pending_count,
       max(last_evaluated) AS last_evaluated
     FROM notification_rule_state WHERE rule_id = ?",
    params = list(rule_id))
  state <- if (nrow(state) > 0) as.list(state[1, , drop = FALSE]) else NULL

  rule_health <- DBI::dbGetQuery(con,
    "SELECT evaluation_status, evaluation_detail, scope_count, metric_count,
       last_evaluated FROM notification_rules WHERE rule_id = ?",
    params = list(rule_id))
  rule_health <- if (nrow(rule_health) > 0) as.list(rule_health[1, , drop = FALSE]) else list()

  out <- DBI::dbGetQuery(con,
    "SELECT status FROM outbox
     WHERE template IN ('rule_alert','rule_test','rule_recovery')
       AND event_id IN (
         SELECT event_id FROM notification_rule_events WHERE rule_id = ?
       )
     ORDER BY created_at DESC LIMIT 1",
    params = list(rule_id))

  pending_batch <- DBI::dbGetQuery(con,
    "SELECT count(*) AS n FROM notification_rule_transitions
     WHERE rule_id = ? AND status = 'PENDING' AND test_mode = 0",
    params = list(rule_id))$n[1]

  active_count <- as.integer(state$active_count %||% 0)
  pending_count <- as.integer(state$pending_count %||% 0)
  cond_status <- if (active_count > 0) {
    paste0("Triggered (", active_count, " node", if (active_count == 1) "" else "s", ")")
  } else if (pending_count > 0) {
    paste0("Pending duration (", pending_count, " node", if (pending_count == 1) "" else "s", ")")
  } else "Healthy"
  list(
    cond_status = cond_status,
    email_status = if (pending_batch > 0) paste0("Batching (", pending_batch, " change",
      if (pending_batch == 1) "" else "s", ")") else cops_rule_email_status(out),
    evaluation_status = cops_or_dash(rule_health$evaluation_status, "NEVER"),
    evaluation_detail = cops_or_dash(rule_health$evaluation_detail, "Not evaluated yet."),
    scope_count = as.integer(rule_health$scope_count %||% 0),
    metric_count = as.integer(rule_health$metric_count %||% 0),
    last_evaluated = cops_or_dash(rule_health$last_evaluated, "Never")
  )
}

#' Bulk status for the rules table: one query per table, not one per rule.
cops_rules_status_bulk <- function(rule_ids, con = NULL) {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  if (length(rule_ids) == 0) {
    return(data.frame(
      rule_id = character(0), cond_status = character(0), email_status = character(0),
      evaluation_status = character(0), evaluation_detail = character(0),
      scope_count = integer(0), metric_count = integer(0), last_evaluated = character(0),
      stringsAsFactors = FALSE))
  }
  placeholders <- paste(rep("?", length(rule_ids)), collapse = ",")
  params <- as.list(rule_ids)

  state <- DBI::dbGetQuery(con,
    sprintf("SELECT rule_id,
      coalesce(sum(CASE WHEN active = 1 THEN 1 ELSE 0 END),0) AS active_count,
      coalesce(sum(CASE WHEN active = 0 AND triggered_at IS NOT NULL AND triggered_at != '' THEN 1 ELSE 0 END),0) AS pending_count
      FROM notification_rule_state WHERE rule_id IN (%s) GROUP BY rule_id", placeholders),
    params = params)

  health <- DBI::dbGetQuery(con,
    sprintf("SELECT rule_id, evaluation_status, evaluation_detail, scope_count, metric_count, last_evaluated
      FROM notification_rules WHERE rule_id IN (%s)", placeholders),
    params = params)

  pending <- DBI::dbGetQuery(con,
    sprintf("SELECT rule_id, count(*) AS n FROM notification_rule_transitions
      WHERE rule_id IN (%s) AND status = 'PENDING' AND test_mode = 0 GROUP BY rule_id", placeholders),
    params = params)

  out <- DBI::dbGetQuery(con,
    sprintf("SELECT e.rule_id, o.status, o.created_at FROM outbox o
      JOIN notification_rule_events e ON o.event_id = e.event_id
      WHERE e.rule_id IN (%s) AND o.template IN ('rule_alert','rule_test','rule_recovery')
        AND e.test_mode = 0 ORDER BY e.rule_id, o.created_at DESC", placeholders),
    params = params)

  result <- data.frame(
    rule_id = rule_ids,
    cond_status = "Healthy",
    email_status = "Not Required",
    evaluation_status = "NEVER",
    evaluation_detail = "Not evaluated yet.",
    scope_count = 0L,
    metric_count = 0L,
    last_evaluated = "Never",
    stringsAsFactors = FALSE
  )

  for (i in seq_len(nrow(result))) {
    id <- result$rule_id[i]
    s <- if (nrow(state) > 0) state[state$rule_id == id, , drop = FALSE] else NULL
    if (!is.null(s) && nrow(s) > 0) {
      ac <- as.integer(s$active_count[1])
      pc <- as.integer(s$pending_count[1])
      if (ac > 0) {
        result$cond_status[i] <- paste0("Triggered (", ac, " node", if (ac == 1) "" else "s", ")")
      } else if (pc > 0) {
        result$cond_status[i] <- paste0("Pending duration (", pc, " node", if (pc == 1) "" else "s", ")")
      }
    }
    h <- if (nrow(health) > 0) health[health$rule_id == id, , drop = FALSE] else NULL
    if (!is.null(h) && nrow(h) > 0) {
      result$evaluation_status[i] <- cops_or_dash(h$evaluation_status[1], "NEVER")
      result$evaluation_detail[i] <- cops_or_dash(h$evaluation_detail[1], "Not evaluated yet.")
      result$scope_count[i] <- as.integer(h$scope_count[1] %||% 0)
      result$metric_count[i] <- as.integer(h$metric_count[1] %||% 0)
      result$last_evaluated[i] <- cops_or_dash(h$last_evaluated[1], "Never")
    }
    p <- if (nrow(pending) > 0) pending$n[pending$rule_id == id] else integer(0)
    if (length(p) > 0 && p[1] > 0) {
      result$email_status[i] <- paste0("Batching (", p[1], " change", if (p[1] == 1) "" else "s", ")")
    } else {
      o <- if (nrow(out) > 0) out[out$rule_id == id, , drop = FALSE] else NULL
      if (!is.null(o) && nrow(o) > 0) {
        result$email_status[i] <- cops_rule_email_status(o)
      }
    }
  }
  result
}

#' Human-readable scope used by generated rule names.
cops_rule_scope_label <- function(rule) {
  scope_type <- cops_or_dash(rule$scope_type, "all")
  scope_value <- cops_or_dash(rule$scope_value, "")
  switch(scope_type,
    all = "All infrastructure",
    all_infrastructure = "All infrastructure",
    node = paste("Node", scope_value),
    nodes = paste("Nodes", scope_value),
    cluster = paste("Cluster", scope_value),
    clusters = paste("Clusters", scope_value),
    rack = paste("Rack", scope_value),
    node_type = paste("Profile", scope_value),
    node_profile = paste("Profile", scope_value),
    profile = paste("Profile", scope_value),
    cpu_nodes = "CPU nodes",
    gpu_nodes = "GPU nodes",
    has_gpu = "GPU-capable nodes",
    if (nzchar(scope_value)) paste(scope_type, scope_value) else scope_type
  )
}

# --- Context-aware scope selectors --------------------------------------------

#' TRUE when the scope type stores a multi-value comma-separated list.
cops_rule_scope_multi <- function(scope_type) {
  cops_or_dash(scope_type, "") %in% c("nodes", "clusters")
}

#' Join/split the stored scope_value contract (comma-separated, trimmed).
cops_rule_scope_value_join <- function(values) {
  v <- trimws(as.character(values %||% character(0)))
  v <- v[nzchar(v)]
  paste(v, collapse = ", ")
}

cops_rule_scope_value_split <- function(value) {
  v <- trimws(as.character(value %||% ""))
  if (!any(nzchar(v))) return(character(0))
  trimws(strsplit(v[1L], ",", fixed = TRUE)[[1L]])
}

#' Named choices for the scope selector, built from the live snapshot (plus
#' the registered cluster list).  Scope types without a value return
#' character(0).  `registry_fleet` is an injection seam for tests.
cops_rule_scope_choices <- function(scope_type, data,
                                    registry_fleet = NULL) {
  st <- cops_or_dash(scope_type, "")
  nodes <- data$nodes %||% list()
  node_field <- function(f) {
    vals <- vapply(nodes, function(n)
      cops_or_dash(as.character(n[[f]] %||% ""), ""), character(1))
    sort(unique(vals[nzchar(vals)]))
  }
  if (st %in% c("cluster", "clusters")) {
    vals <- node_field("cluster")
    reg <- tryCatch(
      if (exists("cops_load_clusters", mode = "function"))
        names(cops_load_clusters()$clusters %||% list()) else character(0),
      error = function(e) character(0))
    vals <- sort(unique(c(vals, reg[nzchar(reg %||% "")])))
    return(stats::setNames(vals, vals))
  }
  if (st %in% c("node", "nodes")) {
    vals <- names(nodes)
    if (length(vals) && exists("cops_natural_key", mode = "function"))
      vals <- vals[order(cops_natural_key(vals))]
    else vals <- sort(vals)
    labels <- vapply(vals, function(nm) {
      n <- nodes[[nm]]
      parts <- c(nm, cops_or_dash(n$profile %||% n$type, ""),
                 cops_or_dash(n$cluster, ""))
      parts <- parts[nzchar(parts)]
      paste(parts, collapse = " · ")
    }, character(1))
    return(stats::setNames(vals, labels))
  }
  if (identical(st, "rack")) {
    vals <- node_field("rack")
    return(stats::setNames(vals, vals))
  }
  if (st %in% c("node_type", "node_profile", "profile")) {
    keys <- COPS_PROFILE_KEYS
    labels <- vapply(keys, function(k)
      cops_or_dash(COPS_PROFILES[[k]]$label, k), character(1))
    return(stats::setNames(keys, labels))
  }
  character(0)
}

#' "Why did / didn't it fire" diagnostics for the rule detail panel.
#' Returns a list of bullet strings built from stored evidence only —
#' metric health, incident state, cooldown, recipients, feeds, last
#' evaluation/event/delivery, and the next expected cycle.
cops_rule_explain <- function(rule, data, con = NULL, now = Sys.time()) {
  bullets <- character(0)
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)

  enabled <- isTRUE(as.integer(rule$enabled) == 1)
  bullets <- c(bullets, if (enabled) "Rule is enabled."
    else "Rule is disabled — it is not evaluated.")

  global <- tryCatch(cops_notify_enabled(), error = function(e) FALSE)
  bullets <- c(bullets, if (global) "Notifications are globally enabled."
    else "Notifications are globally disabled — nothing is sent.")

  # Metric/service evidence coverage.
  service <- identical(cops_or_dash(rule$condition_type, "metric_threshold"),
                       "service_availability")
  health <- tryCatch(
    if (service) {
      coverage <- cops_service_catalog_coverage(rule, data %||% list(), con)
      list(status = if (coverage$observed_count == coverage$scope_count &&
                        coverage$scope_count > 0L) "OK"
        else if (coverage$observed_count > 0L) "PARTIAL" else "NO_DATA",
        valid = coverage$scope_count > 0L && coverage$observed_count > 0L,
        detail = coverage$detail)
    } else {
      reg <- tryCatch(cops_metric_registry(data), error = function(e) COPS_RULE_METRICS)
      cops_rule_metric_health(rule, data %||% list(), reg)
    }, error = function(e) list(status = "UNKNOWN", valid = FALSE,
                              detail = conditionMessage(e)))
  bullets <- c(bullets, sprintf("Evidence coverage: %s — %s",
    cops_or_dash(health$status, "UNKNOWN"), cops_or_dash(health$detail, "")))

  # Incident state rows for this rule.
  states <- tryCatch(DBI::dbGetQuery(con,
    "SELECT hostname, active, triggered_at, last_value, last_evaluated
     FROM notification_rule_state WHERE rule_id = ?",
    params = list(rule$rule_id)), error = function(e) NULL)
  n_scope <- suppressWarnings(as.integer(cops_or_dash(rule$scope_count, NA)))
  if (!is.null(states) && nrow(states)) {
    n_active <- sum(states$active == 1)
    bullets <- c(bullets, sprintf(
      "%d node(s) currently satisfy the condition; %d node(s) tracked in scope.",
      n_active, nrow(states)))
    duration <- suppressWarnings(as.integer(cops_or_dash(rule$duration, 0)))
    if (n_active > 0 && duration > 0) {
      ts <- suppressWarnings(cops_notify_parse_time(
        states$triggered_at[states$active == 1][1]))
      if (!is.na(ts)) {
        held <- as.numeric(difftime(now, ts, units = "secs"))
        bullets <- c(bullets, sprintf(
          "Longest-held condition has been true for %ds of the required %ds persistence window.",
          round(held), duration))
      }
    }
  } else {
    bullets <- c(bullets, if (!is.na(n_scope) && n_scope == 0)
      "Scope matched zero nodes in the last evaluation — the rule cannot fire."
    else "No per-node incident state recorded yet.")
  }

  # Cooldown remaining.
  cooldown <- suppressWarnings(as.integer(cops_or_dash(rule$cooldown_seconds, 0)))
  if (!is.na(cooldown) && cooldown > 0 &&
      nzchar(cops_or_dash(rule$last_triggered, ""))) {
    last <- cops_notify_parse_time(rule$last_triggered)
    if (!is.na(last)) {
      remaining <- cooldown - as.numeric(difftime(now, last, units = "secs"))
      if (remaining > 0) bullets <- c(bullets, sprintf(
        "Cooldown blocks a new alert for another %ds.", round(remaining)))
    }
  }

  # Recipient group.
  group <- cops_or_dash(rule$recipient_group, "administrators")
  g <- tryCatch(cops_notify_group(group), error = function(e) NULL)
  if (is.null(g)) {
    bullets <- c(bullets, sprintf("Recipient group '%s' is not defined.", group))
  } else if (!isTRUE(g$enabled)) {
    bullets <- c(bullets, sprintf(
      "Recipient group '%s' is disabled — no mail is queued.", group))
  } else {
    recips <- tryCatch(cops_rule_recipients(rule, validate = TRUE),
                       error = function(e) list(recipients = character(0)))
    bullets <- c(bullets, sprintf(
      "Recipient group '%s' is enabled with %d valid address(es).",
      group, length(recips$recipients)))
  }

  # Last evaluation / event / delivery.
  le <- cops_or_dash(rule$last_evaluated, "")
  bullets <- c(bullets, if (nzchar(le)) sprintf("Last evaluated: %s (%s).",
    le, cops_or_dash(rule$evaluation_status, ""))
    else "The rule has not been evaluated yet.")
  ev <- tryCatch(DBI::dbGetQuery(con,
    paste0("SELECT event_id, status, severity, triggered_at FROM notification_rule_events ",
           "WHERE rule_id = ? ORDER BY triggered_at DESC LIMIT 1"),
    params = list(rule$rule_id)), error = function(e) NULL)
  if (!is.null(ev) && nrow(ev)) {
    bullets <- c(bullets, sprintf("Last event: %s (%s, %s).",
      ev$event_id[1], ev$status[1], ev$triggered_at[1]))
    out <- tryCatch(DBI::dbGetQuery(con,
      paste0("SELECT status, error_summary, created_at FROM outbox ",
             "WHERE event_id = ? ORDER BY created_at DESC LIMIT 1"),
      params = list(ev$event_id[1])), error = function(e) NULL)
    if (!is.null(out) && nrow(out)) {
      st <- cops_or_dash(out$status[1], "")
      lab <- if (identical(st, "SENT")) "ACCEPTED (sendmail handoff)" else st
      extra <- cops_or_dash(out$error_summary[1], "")
      bullets <- c(bullets, sprintf("Last delivery: %s%s.",
        lab, if (nzchar(extra)) paste0(" — ", extra) else ""))
    }
  } else {
    bullets <- c(bullets, "No notification event has been recorded for this rule.")
  }
  bullets <- c(bullets, "Next evaluation: the next collection cycle.")
  bullets
}

#' Observed values for state metrics across the snapshot (used to populate
#' the threshold selector for data_type == "state" metrics).
cops_rule_state_values <- function(metric, data) {
  nodes <- data$nodes %||% list()
  if (!length(nodes)) return(character(0))
  meta <- data$meta %||% list()
  reg <- meta$metric_registry %||% cops_metric_registry(data)
  vals <- vapply(nodes, function(node) {
    m <- tryCatch(cops_rule_extract_metric(node, metric, nodes, meta, reg),
                  error = function(e) NULL)
    if (is.null(m) || !identical(m$status, "ok")) return("")
    cops_or_dash(as.character(m$raw %||% m$value), "")
  }, character(1))
  sort(unique(vals[nzchar(vals)]))
}

#' Human-readable condition used by generated rule names.
cops_rule_condition_label <- function(rule) {
  if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")) {
    return("not running")
  }
  operator <- cops_or_dash(rule$operator, "")
  threshold <- cops_or_dash(rule$threshold, "")
  threshold2 <- cops_or_dash(rule$threshold2, "")
  operator_label <- switch(operator,
    becomes_unavailable = "becomes unavailable",
    remains_unavailable = "remains unavailable",
    does_not_equal = "does not equal",
    does_not_contain = "does not contain",
    changes_to = "changes to",
    changes_from = "changes from",
    operator
  )
  if (operator %in% c("becomes_unavailable", "remains_unavailable", "recovers")) {
    return(operator_label)
  }
  if (operator %in% c("between", "outside") && nzchar(threshold2)) {
    return(paste(operator_label, threshold, "and", threshold2))
  }
  if (!nzchar(threshold)) threshold <- "?"
  paste(operator_label, threshold)
}

#' Build a stable rule name in metric -> scope -> condition order.
cops_rule_suggested_name <- function(rule, metrics = COPS_RULE_METRICS) {
  if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")) {
    name <- paste(cops_or_dash(rule$service_name, "Service"),
                  cops_rule_scope_label(rule), "not running", sep = " | ")
    return(substr(name, 1, 120))
  }
  metric <- cops_or_dash(rule$metric, "")
  def <- cops_rule_metric_def(metric, metrics)
  metric_label <- if (!is.null(def) && !is.null(def$label) && nzchar(def$label)) def$label else metric
  name <- paste(metric_label, cops_rule_scope_label(rule),
                cops_rule_condition_label(rule), sep = " | ")
  if (nchar(name) > 120) name <- substr(name, 1, 120)
  name
}

#' Human-readable rule description auto-fill text.
cops_rule_suggested_description <- function(rule, metrics = COPS_RULE_METRICS) {
  if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")) {
    service <- cops_or_dash(rule$service_name, "Selected service")
    scope <- cops_rule_scope_label(rule)
    duration <- max(0L, suppressWarnings(as.integer(rule$duration %||% 0L)))
    recovery <- max(0L, suppressWarnings(as.integer(rule$recovery_duration %||% 0L)))
    repeat_seconds <- max(0L, suppressWarnings(as.integer(rule$repeat_interval %||% 0L)))
    mode <- cops_or_dash(rule$notification_mode, "trigger_recovery")
    notification <- switch(mode,
      trigger_once = "Notifies once when triggered",
      trigger_recovery = "Notifies on trigger and verified recovery",
      "repeat" = paste0("Notifies on trigger/recovery and repeats while active every ",
                      round(repeat_seconds / 60), " minutes"),
      escalate = paste0("Notifies on trigger/recovery and escalates after ",
        round(as.numeric(rule$escalation_after_seconds %||% 0L) / 60),
        " minutes to ", cops_or_dash(rule$escalation_recipient_group, "the escalation group")),
      digest = "Aggregates trigger and recovery activity into a digest",
      legacy_digest = "Uses the migrated legacy aggregate behavior",
      "Uses the configured incident notification policy")
    return(paste0("Monitors ", service, " on ", scope,
      "; triggers after it is not running for ", duration,
      " seconds and resolves after verified RUNNING state persists for ", recovery,
      " seconds. ", notification, "."))
  }
  metric <- cops_or_dash(rule$metric, "")
  def <- cops_rule_metric_def(metric, metrics)
  metric_label <- if (!is.null(def) && !is.null(def$label) && nzchar(def$label)) def$label else metric
  cond <- cops_rule_condition_label(rule)
  scope <- cops_rule_scope_label(rule)
  duration <- suppressWarnings(as.integer(cops_or_dash(rule$duration, 0)))
  if (is.na(duration) || duration < 0) duration <- 0L
  batch <- suppressWarnings(as.integer(cops_or_dash(rule$batch_window_seconds, 0)))
  if (is.na(batch) || batch < 0) batch <- 0L
  severity <- cops_or_dash(rule$severity, "INFO")
  recipient <- cops_or_dash(rule$recipient_group, "hardware")

  time_phrase <- if (duration > 0L) paste(" for at least", duration, "seconds") else " immediately"
  aggregation_phrase <- if (batch == 0L) "immediately" else
    paste0("in ", round(batch / 60), "-minute aggregate windows")

  s1 <- paste0("This rule monitors ", metric_label, " across ", scope, ".")
  s2 <- paste0("It triggers when ", metric_label, " ", cond, time_phrase, ".")
  repeat_seconds <- suppressWarnings(as.integer(rule$repeat_interval %||% 0L))
  mode <- cops_or_dash(rule$notification_mode, "trigger_recovery")
  policy_phrase <- switch(mode,
    trigger_once = "once on trigger",
    trigger_recovery = "on trigger and verified recovery",
    "repeat" = paste0("on trigger/recovery and every ", round(repeat_seconds / 60),
                    " minutes while active"),
    escalate = paste0("on trigger/recovery with escalation after ",
      round(as.numeric(rule$escalation_after_seconds %||% 0L) / 60), " minutes"),
    digest = "as an activity digest", legacy_digest = "with migrated legacy behavior",
    "according to the configured incident policy")
  s3 <- paste0("Sends ", severity, " incident notifications ", policy_phrase, " ",
               aggregation_phrase, " to the ", recipient, " group.")
  desc <- paste(s1, s2, s3, sep = "\n")
  if (nchar(desc) > 360) desc <- paste0(substr(desc, 1, 357), "...")
  desc
}

#' Bring stored names into line with their executable definitions.
cops_rules_sync_generated_names <- function(con = NULL, actor = "system") {
  close_con <- is.null(con)
  con <- if (is.null(con)) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  rules <- cops_rules_list(con)
  if (nrow(rules) == 0) return(invisible(0L))
  changed <- 0L
  now <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")
  for (i in seq_len(nrow(rules))) {
    rule <- as.list(rules[i, , drop = FALSE])
    generated <- cops_rule_suggested_name(rule)
    if (!identical(cops_or_dash(rule$name, ""), generated)) {
      DBI::dbExecute(con,
        "UPDATE notification_rules SET name = ?, updated_at = ?, updated_by = ? WHERE rule_id = ?",
        params = list(generated, now, actor, rule$rule_id))
      changed <- changed + 1L
    }
  }
  invisible(changed)
}

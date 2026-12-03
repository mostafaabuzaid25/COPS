# =============================================================================
# issues_ui.R — data-center hardware issue aggregation and workspace UI
# =============================================================================

cops_issue_severity_vec <- function(value) {
  v <- tolower(trimws(as.character(value)))
  v[is.na(v) | !nzchar(v)] <- "info"
  v[v %in% c("informational", "information")] <- "info"
  v[!v %in% c("critical", "warning", "recovered", "info")] <- "other"
  v
}

COPS_ISSUE_SEVERITY_LABEL <- c(critical = "Critical", warning = "Warning",
                               recovered = "Recovered", info = "Info",
                               other = "Other")
COPS_ISSUE_SEVERITY_KIND <- c(critical = "bad", warning = "warn",
                              recovered = "good", info = "neutral",
                              other = "muted")

cops_issue_severity <- function(value) {
  cops_issue_severity_vec(value)[1L]
}

cops_issue_display_severity <- function(value) {
  unname(COPS_ISSUE_SEVERITY_LABEL[cops_issue_severity(value)])
}

cops_issue_kind <- function(value) {
  unname(COPS_ISSUE_SEVERITY_KIND[cops_issue_severity(value)])
}

#' Parse the machine-readable completion line emitted by bin/cops-sel-live.
cops_sel_live_result <- function(lines) {
  lines <- as.character(lines %||% character(0))
  result_line <- grep("^\\[cops-sel-live\\] RESULT ", lines, value = TRUE)
  if (!length(result_line)) return(NULL)
  tokens <- strsplit(sub("^\\[cops-sel-live\\] RESULT[[:space:]]+", "",
                         tail(result_line, 1L)), "[[:space:]]+")[[1L]]
  values <- list()
  for (token in tokens) {
    parts <- strsplit(token, "=", fixed = TRUE)[[1L]]
    if (length(parts) != 2L || !nzchar(parts[1L])) next
    value <- parts[2L]
    numeric_value <- suppressWarnings(as.integer(value))
    values[[parts[1L]]] <- if (!is.na(numeric_value)) numeric_value else value
  }
  values
}

#' SEL event timestamps arrive in producer-native shapes — FreeIPMI ipmi-sel
#' ("%b-%d-%Y %H:%M:%S"), ipmitool elist ("%m/%d/%Y %H:%M:%S"), or collector
#' ISO.  None sort lexicographically ("Dec-02" < "Nov-29" as strings), so
#' first/last grouping must order chronologically; unparseable stamps fall
#' back to string order rather than dropping evidence.
.cops_sel_event_time <- function(ts) {
  if (!nzchar(ts)) return(as.POSIXct(NA, tz = "UTC"))
  suppressWarnings(tryCatch(as.POSIXct(ts, tz = "UTC", tryFormats = c(
    "%Y-%m-%dT%H:%M:%OS", "%Y-%m-%d %H:%M:%OS",
    "%b-%d-%Y %H:%M:%S", "%m/%d/%Y %H:%M:%S",
    "%b %d %Y %H:%M:%S", "%m-%d-%Y %H:%M:%S")),
    error = function(e) as.POSIXct(NA, tz = "UTC")))
}

#' Collapse repeated SEL events by node, severity, sensor, and description.
#'
#' The returned summary keeps both raw occurrence counts and unique grouped
#' alert counts so operators can distinguish one repeating sensor from a broad
#' fleet problem.
cops_hardware_issues_summary <- function(data) {
  nodes <- if (is.list(data) && is.list(data$nodes)) data$nodes else list()
  grouped <- list()
  collected_at <- character(0)
  stale_nodes <- character(0)

  for (nm in names(nodes)) {
    node <- nodes[[nm]]
    sel <- node$sel
    if (is.null(sel)) next
    sel_status <- tolower(cops_or_dash(sel$status, "ok"))
    if (sel_status %in% c("clear_failed", "refresh_failed", "error", "failed", "stale")) {
      stale_nodes <- c(stale_nodes, nm)
    }
    stamp <- cops_or_dash(sel$collected_at, "")
    if (nzchar(stamp)) collected_at <- c(collected_at, stamp)
    events <- cops_sel_events(sel)
    if (!length(events)) next

    for (event in events) {
      if (!is.list(event)) next
      severity <- cops_issue_severity(event[["severity"]])
      timestamp <- cops_or_dash(event[["timestamp"]], "")
      sensor <- cops_or_dash(event[["sensor"]], "")
      description <- cops_or_dash(event[["description"]], "")

      # Clear/reset audit entries are expected consequences of the destructive
      # clear action and should not reappear as hardware faults.
      if (grepl("log[[:space:]]+area[[:space:]]+(reset|cleared)|sel[[:space:]]+(reset|cleared)",
                description, ignore.case = TRUE)) next

      key <- paste(nm, severity, sensor, description, sep = "\u0001")
      current <- grouped[[key]]
      if (is.null(current)) {
        ord <- .cops_sel_event_time(timestamp)
        grouped[[key]] <- list(
          node = nm,
          severity = severity,
          sensor = sensor,
          description = description,
          count = 1L,
          first_ts = timestamp,
          last_ts = timestamp,
          first_ord = ord,
          last_ord = ord
        )
      } else {
        current$count <- current$count + 1L
        if (nzchar(timestamp)) {
          ord <- .cops_sel_event_time(timestamp)
          earlier <- if (!nzchar(current$first_ts)) TRUE else {
            fo <- current$first_ord
            if (!is.na(ord) && !is.na(fo)) ord < fo else timestamp < current$first_ts
          }
          later <- if (!nzchar(current$last_ts)) TRUE else {
            lo <- current$last_ord
            if (!is.na(ord) && !is.na(lo)) ord > lo else timestamp > current$last_ts
          }
          if (earlier) { current$first_ts <- timestamp; current$first_ord <- ord }
          if (later)   { current$last_ts  <- timestamp; current$last_ord  <- ord }
        }
        grouped[[key]] <- current
      }
    }
  }

  severity_order <- c(critical = 1L, warning = 2L, recovered = 3L, info = 4L, other = 5L)
  records <- if (length(grouped)) {
    grouped <- lapply(grouped, function(record) {
      record$first_ord <- NULL; record$last_ord <- NULL; record
    })
    unname(grouped[order(
      vapply(grouped, function(record) severity_order[[record$severity]], integer(1)),
      -vapply(grouped, function(record) record$count, integer(1)),
      tolower(vapply(grouped, function(record) record$node, character(1)))
    )])
  } else list()

  levels <- names(severity_order)
  event_counts <- setNames(integer(length(levels)), levels)
  alert_counts <- setNames(integer(length(levels)), levels)
  if (length(records)) {
    for (record in records) {
      event_counts[[record$severity]] <- event_counts[[record$severity]] + record$count
      alert_counts[[record$severity]] <- alert_counts[[record$severity]] + 1L
    }
  }

  list(
    records = records,
    total_events = sum(event_counts),
    unique_alerts = length(records),
    affected_nodes = length(unique(vapply(records, function(record) record$node, character(1)))),
    event_counts = event_counts,
    alert_counts = alert_counts,
    stale_nodes = sort(unique(stale_nodes)),
    stale_node_count = length(unique(stale_nodes)),
    collected_at = if (length(collected_at)) sort(unique(collected_at), decreasing = TRUE)[1L] else ""
  )
}

cops_hardware_issue_kpi <- function(label, value, note, kind) {
  cops_ds_kpi(label, format(value, big.mark = ","), note, kind)
}

#' Agent-derived issue records in the same shape as SEL records.
#'
#' Reads the agent registry (fleet states) so
#' agent problems surface in the existing Issues workspace — never a second
#' alert center.  Returns list() when the registry is empty/unavailable.
cops_agent_issues <- function() {
  fleet <- tryCatch(cops_agent_fleet(), error = function(e) NULL)
  if (is.null(fleet) || !is.data.frame(fleet) || !nrow(fleet)) {
    return(list())
  }
  # Single scope contract: only assets that are current-inventory or have a
  # live agent may raise issues.  Registry-only ghosts (removed from
  # racks.csv, dead agent) and retired assets are silent.
  fleet <- cops_assets_scope(fleet)
  fleet <- fleet[fleet$scope_alertable, , drop = FALSE]
  if (!nrow(fleet)) return(list())
  records <- list()
  add <- function(node, severity, sensor, description, ts = "") {
    records[[length(records) + 1L]] <<- list(
      node = node, severity = severity, sensor = sensor,
      description = description, count = 1L,
      first_ts = cops_or_dash(ts, ""), last_ts = cops_or_dash(ts, ""))
  }
  for (i in seq_len(nrow(fleet))) {
    a <- as.list(fleet[i, , drop = FALSE])
    node <- cops_or_dash(a$inventory_name, cops_or_dash(a$asset_id, "?"))
    st <- cops_or_dash(a$state_label, "")
    seen <- cops_or_dash(a$last_seen, cops_or_dash(a$updated_at, ""))
    if (st == "Offline") {
      add(node, "critical", "agent", "Target Agent offline — no heartbeat", seen)
    } else if (st == "Stale") {
      add(node, "warning", "agent", "Target Agent stale — heartbeat overdue", seen)
    } else if (st == "Certificate Expiring") {
      add(node, "warning", "agent",
          sprintf("Agent certificate expiring (%s)",
                  cops_or_dash(a$certificate_expiry, "soon")), seen)
    } else if (st == "Update Failed") {
      add(node, "warning", "agent",
          sprintf("Agent update failed: %s",
                  cops_or_dash(a$last_update_result, "unknown")), seen)
    } else if (st == "Incompatible") {
      add(node, "warning", "agent",
          "Agent version incompatible with COPS schema", seen)
    }
  }
  records
}

#' Merge agent issue records into a hardware-issues summary.
cops_issues_merge_agent <- function(summary, agent_records) {
  if (!length(agent_records)) return(summary)
  summary$records <- c(summary$records, agent_records)
  severity_order <- c(critical = 1L, warning = 2L, recovered = 3L,
                      info = 4L, other = 5L)
  summary$records <- summary$records[order(
    vapply(summary$records, function(r) severity_order[[r$severity]],
           integer(1)),
    tolower(vapply(summary$records, function(r) r$node, character(1))))]
  for (r in agent_records) {
    sev <- r$severity
    summary$event_counts[[sev]] <- (summary$event_counts[[sev]] %||% 0L) + 1L
    summary$alert_counts[[sev]] <- (summary$alert_counts[[sev]] %||% 0L) + 1L
  }
  summary$total_events <- summary$total_events + length(agent_records)
  summary$unique_alerts <- length(summary$records)
  summary$affected_nodes <- length(unique(vapply(
    summary$records, function(r) r$node, character(1))))
  summary
}

cops_hardware_issue_row_ui <- function(record) {
  severity <- cops_issue_severity(record$severity)
  search_text <- paste(record$node, record$sensor, record$description, record$first_ts, record$last_ts)
  tags$tr(
    class = paste("cops-hardware-row", paste0("is-", severity)),
    `data-severity` = severity,
    `data-search` = tolower(search_text),
    tags$td(class = "cops-hardware-severity", cops_pill(cops_issue_display_severity(severity), cops_issue_kind(severity))),
    tags$td(class = "cops-hardware-time", cops_or_dash(record$first_ts, "—")),
    tags$td(class = "cops-hardware-time", if (record$count > 1L) cops_or_dash(record$last_ts, "—") else "—"),
    tags$td(class = "cops-hardware-node",
      tags$button(type = "button", class = "cops-hardware-node-link",
        onclick = sprintf("Shiny.setInputValue('node_click','%s',{priority:'event'});",
                          cops_js_string(record$node)),
        shiny::icon("server"), record$node)
    ),
    tags$td(class = "cops-hardware-sensor", cops_or_dash(record$sensor, "—")),
    tags$td(class = "cops-hardware-description", cops_or_dash(record$description, "—")),
    tags$td(class = "cops-hardware-repeat",
      span(class = if (record$count > 1L) "is-repeated" else NULL, format(record$count, big.mark = ",")))
  )
}

#' Vectorized row HTML for the hardware-issues table.
#'
#' Emits the same markup contract as `cops_hardware_issue_row_ui()`
#' (row classes, `data-severity`, `data-search`, `node_click` buttons)
#' without building an htmltools tag tree per row — the issues table can
#' carry hundreds of grouped records and this keeps render time flat.
cops_hardware_issue_rows_html <- function(records) {
  if (!length(records)) return(character(0))
  field <- function(name) vapply(records, function(r) cops_or_dash(r[[name]], ""), character(1))
  severity <- cops_issue_severity_vec(field("severity"))
  node <- field("node")
  sensor <- field("sensor")
  description <- field("description")
  first_ts <- field("first_ts")
  last_ts <- field("last_ts")
  count <- suppressWarnings(as.numeric(vapply(records, function(r) r$count %||% 1, numeric(1))))
  count[!is.finite(count)] <- 1
  dash <- "\u2014"
  search <- tolower(paste(node, sensor, description, first_ts, last_ts))
  onclick <- sprintf("Shiny.setInputValue('node_click','%s',{priority:'event'});",
                     cops_js_string(node))
  first_disp <- ifelse(nzchar(first_ts) & !is.na(first_ts), first_ts, dash)
  last_disp <- ifelse(count > 1 & nzchar(last_ts) & !is.na(last_ts), last_ts, dash)
  sensor_disp <- ifelse(nzchar(sensor) & !is.na(sensor), sensor, dash)
  desc_disp <- ifelse(nzchar(description) & !is.na(description), description, dash)
  icon <- '<i class="fas fa-server" role="presentation" aria-label="server icon"></i>'
  paste0(
    '<tr class="cops-hardware-row is-', severity, '" data-severity="',
    htmltools::htmlEscape(severity, attribute = TRUE), '" data-search="',
    htmltools::htmlEscape(search, attribute = TRUE), '">',
    '<td class="cops-hardware-severity">',
    cops_pill_html(unname(COPS_ISSUE_SEVERITY_LABEL[severity]),
                   unname(COPS_ISSUE_SEVERITY_KIND[severity])), '</td>',
    '<td class="cops-hardware-time">', htmltools::htmlEscape(first_disp), '</td>',
    '<td class="cops-hardware-time">', htmltools::htmlEscape(last_disp), '</td>',
    '<td class="cops-hardware-node"><button type="button" class="cops-hardware-node-link" onclick="',
    htmltools::htmlEscape(onclick, attribute = TRUE), '">', icon,
    htmltools::htmlEscape(node), '</button></td>',
    '<td class="cops-hardware-sensor">', htmltools::htmlEscape(sensor_disp), '</td>',
    '<td class="cops-hardware-description">', htmltools::htmlEscape(desc_disp), '</td>',
    '<td class="cops-hardware-repeat"><span',
    ifelse(count > 1, ' class="is-repeated"', ''), '>',
    format(count, big.mark = ",", scientific = FALSE), '</span></td>',
    '</tr>')
}

#' Render the complete Hardware Issues workspace while preserving action IDs.
cops_hardware_issues_ui <- function(summary) {
  summary <- summary %||% cops_hardware_issues_summary(NULL)
  event_counts <- summary$event_counts
  alert_counts <- summary$alert_counts
  records <- summary$records
  critical <- event_counts[["critical"]] %||% 0L
  warning <- event_counts[["warning"]] %||% 0L
  recovered <- event_counts[["recovered"]] %||% 0L
  info <- event_counts[["info"]] %||% 0L

  health_text <- if (critical > 0L) "Critical attention" else if (warning > 0L) "Warnings present" else "No active faults"
  health_kind <- if (critical > 0L) "bad" else if (warning > 0L) "warn" else "good"

  rows <- cops_hardware_issue_rows_html(records)
  table_ui <- if (!length(rows)) {
    div(class = "cops-hardware-empty",
      span(class = "cops-hardware-empty-icon", shiny::icon("check-circle")),
      div(tags$h4("No hardware events"),
          tags$p("The collected system event logs contain no hardware faults or informational entries."))
    )
  } else {
    tagList(
      div(class = "cops-hardware-table-meta",
        div(
          strong(sprintf("%s grouped alert%s", format(summary$unique_alerts, big.mark = ","), if (summary$unique_alerts == 1L) "" else "s")),
          span(sprintf("from %s raw event%s across %s node%s",
                       format(summary$total_events, big.mark = ","), if (summary$total_events == 1L) "" else "s",
                       format(summary$affected_nodes, big.mark = ","), if (summary$affected_nodes == 1L) "" else "s"))
        ),
        span(id = "cops_issues_visible_count", class = "cops-hardware-visible-count",
             sprintf("%s visible", format(summary$unique_alerts, big.mark = ",")))
      ),
      div(class = "cops-hardware-table-wrap",
        tags$table(id = "cops-issues-table", class = "cops-hardware-table",
          tags$thead(tags$tr(
            tags$th(class = "cops-hardware-severity", "Severity"),
            tags$th(class = "cops-hardware-time", "First detected"),
            tags$th(class = "cops-hardware-time", "Last detected"),
            tags$th(class = "cops-hardware-node", "Node"),
            tags$th(class = "cops-hardware-sensor", "Sensor"),
            tags$th(class = "cops-hardware-description", "Description"),
            tags$th(class = "cops-hardware-repeat", "Occurrences")
          )),
          tags$tbody(HTML(paste0(rows, collapse = "\n")))
        )
      ),
      div(id = "cops_issues_filter_empty", class = "cops-hardware-filter-empty", hidden = "hidden",
          shiny::icon("search"), "No alerts match the current filters.")
    )
  }

  div(class = "cops-hardware-workspace",
    cops_page_header("Hardware Issues",
      eyebrow = "Operations",
      icon_name = "exclamation-triangle",
      description = paste0("Review consolidated system event logs across ",
        "the fleet. Repeated sensor events are grouped into one ",
        "actionable record with their first and last timestamps."),
      meta = div(class = "cops-config-badges",
        cops_config_badge(health_text, if (critical > 0L) "exclamation-circle" else "shield-alt", health_kind),
        cops_config_badge(sprintf("%s affected nodes", format(summary$affected_nodes, big.mark = ",")), "server", "info"),
        if ((summary$stale_node_count %||% 0L) > 0L)
          cops_config_badge(sprintf("%s refresh failures", format(summary$stale_node_count, big.mark = ",")), "exclamation-circle", "warn")
        else NULL,
        cops_config_badge("Live SEL", "satellite-dish", "neutral"))),
    div(class = "cops-hardware-kpi-strip",
      cops_hardware_issue_kpi("Critical events", critical,
        sprintf("%s grouped alerts", format(alert_counts[["critical"]] %||% 0L, big.mark = ",")), if (critical > 0L) "bad" else "good"),
      cops_hardware_issue_kpi("Warning events", warning,
        sprintf("%s grouped alerts", format(alert_counts[["warning"]] %||% 0L, big.mark = ",")), if (warning > 0L) "warn" else "good"),
      cops_hardware_issue_kpi("Recovered", recovered,
        sprintf("%s grouped alerts", format(alert_counts[["recovered"]] %||% 0L, big.mark = ",")), "good"),
      cops_hardware_issue_kpi("Informational", info,
        sprintf("%s grouped alerts", format(alert_counts[["info"]] %||% 0L, big.mark = ",")), "info"),
      cops_hardware_issue_kpi("Affected nodes", summary$affected_nodes,
        sprintf("%s unique alerts", format(summary$unique_alerts, big.mark = ",")), "neutral")
    ),
    div(class = "cops-hardware-command-panel",
      div(class = "cops-hardware-command-copy",
        span(class = "cops-hardware-command-icon", shiny::icon("filter")),
        div(tags$h3("Filter and collect"), tags$p("Search the grouped event set or request a fresh live SEL collection."))
      ),
      div(class = "cops-hardware-filter-grid",
        div(class = "cops-hardware-field",
          tags$label(`for` = "cops_issues_search", "Search alerts"),
          tags$input(id = "cops_issues_search", type = "search", class = "form-control",
                     placeholder = "Node / sensor / description", oninput = "copsIssueFilterTable();")
        ),
        div(class = "cops-hardware-field",
          tags$label(`for` = "cops_issues_severity", "Severity"),
          tags$select(id = "cops_issues_severity", class = "form-control", onchange = "copsIssueFilterTable();",
            tags$option(value = "", "All severities"),
            tags$option(value = "critical", "Critical"),
            tags$option(value = "warning", "Warning"),
            tags$option(value = "recovered", "Recovered"),
            tags$option(value = "info", "Informational")
          )
        ),
        tags$button(type = "button", class = "btn btn-sm btn-default cops-hardware-reset",
                    onclick = "copsIssueResetFilters();", shiny::icon("undo"), " Reset")
      ),
      div(class = "cops-hardware-actions",
        uiOutput("issues_action_buttons")
      ),
      div(class = "cops-hardware-action-status", uiOutput("issues_action_status"))
    ),
    div(class = "cops-hardware-panel",
      div(class = "cops-hardware-panel-head",
        div(class = "cops-hardware-panel-title",
          span(class = "cops-hardware-panel-icon", shiny::icon("list-alt")),
          div(tags$h3("Consolidated event log"),
              tags$p("Critical and warning alerts are listed first; select a node to open its full hardware topology drawer."))
        ),
        if (nzchar(summary$collected_at)) div(class = "cops-hardware-collected",
          span("Latest SEL snapshot"), strong(summary$collected_at)) else NULL
      ),
      div(class = "cops-hardware-panel-body", table_ui)
    )
  )
}

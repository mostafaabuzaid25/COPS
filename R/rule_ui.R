# R/rule_ui.R — UI for the advanced Rule-Based Notification Creator

cops_rule_history_time <- function(value, include_date = TRUE) {
  value <- cops_or_dash(value, "")
  if (!nzchar(value) || identical(value, "Never")) return("Never")
  display_tz <- Sys.timezone()
  if (is.na(display_tz) || !nzchar(display_tz)) display_tz <- "UTC"
  parsed <- cops_notify_parse_time(value)
  if (is.na(parsed)) {
    # Base R does not support %Z while parsing. Batch metadata already uses the
    # server timezone, so remove its display abbreviation before conversion.
    parse_value <- sub(" [A-Z]{2,5}$", "", value)
    for (fmt in c("%b %d, %Y %I:%M %p", "%Y-%m-%d %H:%M:%S")) {
      parsed <- suppressWarnings(as.POSIXct(parse_value, format = fmt, tz = display_tz))
      if (!is.na(parsed)) break
    }
  }
  if (is.na(parsed)) return(value)
  result <- format(parsed,
    if (include_date) "%b %d, %Y %I:%M %p %Z" else "%I:%M %p %Z",
    tz = display_tz)
  sub("(^| )0([0-9]):", "\\1\\2:", result, perl = TRUE)
}

cops_rule_history_meta <- function(value) {
  value <- cops_or_dash(value, "")
  if (!nzchar(value)) return(list())
  tryCatch(jsonlite::fromJSON(value, simplifyVector = TRUE),
           error = function(e) list())
}

cops_rule_history_window <- function(meta, fallback) {
  start <- cops_or_dash(meta$window_start, "")
  end <- cops_or_dash(meta$window_end, "")
  if (!nzchar(start) || !nzchar(end)) return(cops_rule_history_time(fallback))
  start_text <- cops_rule_history_time(start)
  end_text <- cops_rule_history_time(end)
  start_date <- sub(" [0-9]{1,2}:[0-9]{2} [AP]M [A-Z]+$", "", start_text)
  end_date <- sub(" [0-9]{1,2}:[0-9]{2} [AP]M [A-Z]+$", "", end_text)
  if (identical(start_date, end_date)) {
    return(paste(start_text, "–", cops_rule_history_time(end, include_date = FALSE)))
  }
  paste(start_text, "–", end_text)
}

cops_rule_history_id <- function(value) {
  value <- cops_or_dash(value, "-")
  if (nchar(value) <= 18L) return(value)
  paste0(substr(value, 1L, 4L), "…", substr(value, nchar(value) - 7L, nchar(value)))
}

cops_rule_event_history <- function(events) {
  if (is.null(events) || nrow(events) == 0) return(data.frame())
  rows <- lapply(seq_len(nrow(events)), function(i) {
    event <- events[i, , drop = FALSE]
    meta <- cops_rule_history_meta(event$metadata[1])
    states <- trimws(strsplit(cops_or_dash(event$current_value[1], ""), ",", fixed = TRUE)[[1]])
    states <- states[nzchar(states)]
    triggered <- suppressWarnings(as.integer(meta$triggered %||% sum(states == "TRIGGERED")))
    recovered <- suppressWarnings(as.integer(meta$recovered %||% sum(states == "RECOVERED")))
    hosts <- suppressWarnings(as.integer(event$occurrence_count[1] %||% length(states)))
    if (is.na(triggered)) triggered <- 0L
    if (is.na(recovered)) recovered <- 0L
    if (is.na(hosts)) hosts <- max(1L, triggered + recovered)
    state <- switch(toupper(cops_or_dash(event$status[1], "-")),
      OPEN = "Active", RECOVERED = "Recovered", CANCELLED = "Cancelled",
      ACKNOWLEDGED = "Acknowledged", cops_or_dash(event$status[1], "-"))
    data.frame(
      `Batch ID` = cops_rule_history_id(event$event_id[1]),
      Window = cops_rule_history_window(meta, event$triggered_at[1]),
      Hosts = hosts,
      Triggered = triggered,
      Recovered = recovered,
      State = state,
      stringsAsFactors = FALSE, check.names = FALSE)
  })
  do.call(rbind, rows)
}

cops_rule_delivery_history <- function(outbox) {
  if (is.null(outbox) || nrow(outbox) == 0) return(data.frame())
  data.frame(
    `Message ID` = vapply(outbox$message_id, cops_rule_history_id, ""),
    `Sent at` = vapply(seq_len(nrow(outbox)), function(i) {
      sent <- cops_or_dash(outbox$sent_at[i], "")
      cops_rule_history_time(if (nzchar(sent)) sent else outbox$created_at[i])
    }, ""),
    Result = vapply(outbox$status, function(x) {
      value <- cops_or_dash(x, "-")
      if (identical(value, "-")) value else tools::toTitleCase(tolower(value))
    }, ""),
    Attempts = as.integer(outbox$attempt_count %||% 0L),
    Recipient = vapply(outbox$recipient, cops_or_dash, "", dash = "-"),
    Subject = vapply(outbox$subject, cops_or_dash, "", dash = "-"),
    Error = vapply(outbox$error_summary, cops_or_dash, "", dash = "-"),
    stringsAsFactors = FALSE, check.names = FALSE)
}

#' Rule list embedded inside Config > Notifications > Rules.
cops_rule_list_ui <- function() {
  tagList(
    h4("Notification Rules"),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header",
          "Custom Rules",
          div(class = "cops-ds-flex-row",
            actionButton("rule_create", "Create Rule", icon = icon("plus"),
                         class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-primary"),
            actionButton("rule_import", "Import Rule", icon = icon("file-import"),
                         class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline"),
            downloadButton("rule_export_all", "Export All",
                           class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline")
          )
      ),
      div(class = "cops-ds-card-body",
        p(class = "cops-muted", "Select a rule to view state, delivery history, and actions."),
        DT::dataTableOutput("rule_table"),
        hr(),
        uiOutput("rule_detail_panel")
      )
    ),
    br()
  )
}

#' Metric explorer embedded inside Config > Notifications > Metric Explorer.
cops_metric_explorer_ui <- function() {
  tagList(
    h4("Metric Explorer"),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Metric Explorer"),
      div(class = "cops-ds-card-body",
        p(class = "cops-muted", "Browse metrics currently exposed by the rule system."),
        textInput("metric_explorer_search", "Search metrics", value = "", width = "300px"),
        DT::dataTableOutput("metric_explorer_table")
      )
    ),
    br()
  )
}

#' Compatibility wrapper for callers that still need both rule panels.
cops_rule_manager_ui <- function() {
  tagList(cops_rule_list_ui(), cops_metric_explorer_ui())
}

#' Rule detail panel with status and actions.
cops_rule_detail_ui <- function(rule, cond_status, email_status, events, outbox, can_admin = TRUE) {
  if (is.null(rule)) {
    return(div(class = "cops-muted", "Select a rule from the table to see details."))
  }

  enabled <- isTRUE(as.integer(rule$enabled) == 1)
  last_ev <- cops_or_dash(rule$last_triggered, "Never")
  last_email <- if (nrow(outbox) > 0) outbox$sent_at[1] else "Never"
  if (!nzchar(last_email) || is.na(last_email)) last_email <- "Never"
  last_ev <- cops_rule_history_time(last_ev)
  last_email <- cops_rule_history_time(last_email)
  event_history <- cops_rule_event_history(events)
  delivery_history <- cops_rule_delivery_history(outbox)

  action_btn <- if (enabled) {
    actionButton("rule_toggle", "Disable Rule", icon = icon("pause"),
                 class = "cops-ds-btn cops-ds-btn-outline")
  } else {
    actionButton("rule_toggle", "Enable Rule", icon = icon("play"),
                 class = "cops-ds-btn cops-ds-btn-outline")
  }

  body <- if (can_admin) tagList(
    div(class = "cops-ds-flex-row",
      actionButton("rule_trigger", "Trigger Rule", icon = icon("bolt"),
                   class = "cops-ds-btn cops-ds-btn-primary"),
      actionButton("rule_edit", "Edit Rule", icon = icon("edit"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      action_btn,
      actionButton("rule_delete", "Delete Rule", icon = icon("trash"),
                   class = "cops-ds-btn cops-ds-btn-danger")
    ),
    br(),
    h5("Rule State"),
    cops_ds_dl(
      cops_ds_kv("Rule", rule$name),
      cops_ds_kv("Enabled", if (enabled) "Yes" else "No"),
      cops_ds_kv("Definition", cops_rule_suggested_name(rule)),
      cops_ds_kv("Runtime state", cond_status),
      cops_ds_kv("Email", email_status),
      cops_ds_kv("Evaluation health", cops_or_dash(rule$evaluation_status, "NEVER")),
      cops_ds_kv("Metric coverage", paste0(as.integer(rule$metric_count %||% 0), " / ", as.integer(rule$scope_count %||% 0), " scoped nodes")),
      cops_ds_kv("Health detail", cops_or_dash(rule$evaluation_detail, "Not evaluated yet.")),
      cops_ds_kv("Scope table interval", paste0(as.integer(rule$batch_window_seconds %||% 300) / 60, " minutes")),
      cops_ds_kv("Last triggered", last_ev),
      cops_ds_kv("Last email", last_email)
    ),
    h5("Recent Activity Batches"),
    if (nrow(event_history) == 0) {
      div(class = "cops-muted", "No activity batches yet.")
    } else {
      DT::datatable(event_history, rownames = FALSE, class = "compact stripe",
        extensions = "Responsive",
        options = list(dom = "t", responsive = TRUE, ordering = FALSE,
                       autoWidth = FALSE, pageLength = 5))
    },
    h5("Recent Email Deliveries"),
    if (nrow(delivery_history) == 0) {
      div(class = "cops-muted", "No deliveries yet.")
    } else {
      tagList(
        DT::datatable(delivery_history, rownames = FALSE, class = "compact stripe",
          extensions = "Responsive",
          options = list(dom = "t", responsive = TRUE, ordering = FALSE,
                         autoWidth = FALSE, pageLength = 5)),
        div(class = "cops-muted", style = "margin-top:6px",
            "Subjects are preserved exactly as originally sent for audit history.")
      )
    },
    h5("Trigger Result"),
    verbatimTextOutput("rule_trigger_result")
  ) else {
    div(class = "cops-muted", "You do not have permission to manage rules.")
  }

  div(class = "cops-ds-card compact",
    div(class = "cops-ds-card-header", "Rule Detail"),
    div(class = "cops-ds-card-body", body)
  )
}

#' Rule editor modal UI.
cops_rule_editor_modal <- function() {
  modalDialog(
    title = uiOutput("rule_editor_title"),
    size = "l",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Cancel"),
      actionButton("rule_save", "Save Rule", icon = icon("save"),
                   class = "cops-ds-btn cops-ds-btn-primary")
    ),
    div(class = "cops-ds-form",
      div(class = "cops-rule-name-block",
        div(class = "control-label", "Rule name"),
        uiOutput("rule_name_preview"),
        div(class = "cops-muted",
            "Generated automatically from metric, scope, and condition.")),
      div(class = "cops-rule-description-block",
        div(class = "control-label", "Description"),
        uiOutput("rule_description_preview"),
        div(class = "cops-muted",
            "Generated automatically when the metric or condition changes.")),
      checkboxInput("rule_enabled", "Enabled", value = FALSE),

      h5("Condition"),
      div(class = "cops-ds-form-row",
        selectInput("rule_metric", "Metric (data-center overview)",
                    choices = cops_rule_overview_metric_choices(), width = "340px",
                    selectize = FALSE),
        selectInput("rule_operator", "Operator",
                    choices = cops_rule_operator_choices("cpu_temp_max_c"), width = "180px"),
        textInput("rule_threshold", "Threshold", value = "", width = "120px"),
        conditionalPanel(
          condition = "input.rule_operator == 'between' || input.rule_operator == 'outside'",
          textInput("rule_threshold2", "Threshold 2", value = "", width = "120px")
        )
      ),
      div(class = "cops-muted",
          "This list contains the most useful availability, thermal, power, capacity, GPU, storage, and collection metrics. Use Metric Explorer for the full sensor catalog."),
      uiOutput("rule_metric_health"),

      div(class = "cops-ds-form-row",
        selectInput("rule_duration", "Condition must stay true for",
                    choices = c("Immediate" = "0", "30 seconds" = "30", "1 minute" = "60",
                                "5 minutes" = "300", "10 minutes" = "600", "15 minutes" = "900",
                                "30 minutes" = "1800", "1 hour" = "3600", "Custom" = "custom"),
                    width = "180px"),
        conditionalPanel(
          condition = "input.rule_duration == 'custom'",
          numericInput("rule_duration_custom", "Custom duration (seconds)", value = 300, min = 0, width = "180px")
        )
      ),
      div(class = "cops-ds-form-row",
        selectInput("rule_batch_window", "Send scope table every",
                    choices = c("1 minute" = "60", "5 minutes" = "300",
                                "10 minutes" = "600", "15 minutes" = "900",
                                "30 minutes" = "1800", "1 hour" = "3600",
                                "Custom" = "custom"),
                    selected = "300", width = "200px"),
        conditionalPanel(
          condition = "input.rule_batch_window == 'custom'",
          numericInput("rule_batch_window_custom", "Custom batch window (seconds)",
                       value = 300, min = 60, width = "220px")
        )
      ),
      div(class = "cops-muted",
          "All triggered and recovered nodes in this interval are combined into one scope table. A one-node result is still sent as a table."),

      h5("Scope"),
      div(class = "cops-ds-form-row",
        selectInput("rule_scope_type", "Scope",
                    choices = c("All infrastructure" = "all", "Specific cluster" = "cluster",
                                "Multiple clusters" = "clusters", "Specific node" = "node",
                                "Multiple nodes" = "nodes", "Rack" = "rack",
                                "Node type" = "node_type", "CPU nodes" = "cpu_nodes",
                                "GPU nodes" = "gpu_nodes", "Has GPU" = "has_gpu"),
                    width = "200px"),
        textInput("rule_scope_value", "Scope value", value = "", width = "300px",
                  placeholder = "e.g. pioneer, gput041, KH27")
      ),

      h5("Notification"),
      div(class = "cops-ds-form-row",
        selectInput("rule_severity", "Severity",
                    choices = c("INFO", "WARNING", "HIGH", "CRITICAL", "SECURITY", "MAINTENANCE"),
                    width = "140px"),
        selectInput("rule_recipient_group", "Recipient group",
                    choices = cops_rule_recipient_choices(), width = "220px")
      ),
      div(class = "cops-muted",
          "INFO: awareness, WARNING: investigate, HIGH: urgent, CRITICAL: immediate action, SECURITY: access/security, MAINTENANCE: planned work."),

      h5("Email"),
      div(class = "cops-muted",
          "COPS sends one responsive HTML scope table per completed window, with a plain-text fallback. The subject includes triggered and recovered counts."),

      h5("Recovery"),
      div(class = "cops-muted",
          "Recoveries are always included in the next scope table with both timestamps."),
      checkboxInput("rule_recovery_enabled", "Use a custom recovery threshold (hysteresis)", value = FALSE),
      conditionalPanel(
        condition = "input.rule_recovery_enabled == true",
        div(class = "cops-ds-form-row",
          selectInput("rule_recovery_operator", "Recovery operator",
                      choices = c("<" = "<", "<=" = "<=", "=" = "=", ">" = ">", ">=" = ">=", "!=" = "!="), width = "140px"),
          textInput("rule_recovery_threshold", "Recovery threshold", value = "", width = "120px")
        )
      ),

      div(class = "cops-muted",
          "Condition persistence and email batching are independent. Use Immediate above if every transition should enter the next five-minute table."),

      h5("Flood protection"),
      selectInput("rule_cooldown", "Minimum time before re-alerting after recovery",
                  choices = c("No extra delay" = "0", "5 minutes" = "300", "15 minutes" = "900",
                              "30 minutes" = "1800", "1 hour" = "3600", "4 hours" = "14400",
                              "12 hours" = "43200", "24 hours" = "86400", "Custom" = "custom"),
                  width = "180px"),
      conditionalPanel(
        condition = "input.rule_cooldown == 'custom'",
        numericInput("rule_cooldown_custom", "Custom cooldown (seconds)", value = 300, min = 0, width = "180px")
      ),
      div(class = "cops-muted",
          "While an alert remains open, COPS sends no repeat emails. Recovery and a new trigger are required before another alert."),

      div(style = "display:none;", textInput("rule_id_edit", label = NULL, value = ""))
    )
  )
}

#' Test rule preview/result modal.
cops_rule_trigger_modal <- function() {
  modalDialog(
    title = "Trigger Rule",
    size = "m",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Close")
    ),
    div(class = "cops-ds-form",
      h4("Trigger Result"),
      verbatimTextOutput("rule_trigger_result_modal"),
      hr(),
      p("The rule has been exercised through the real notification pipeline using the rule's configured recipients.")
    )
  )
}

#' Import rule modal.
cops_rule_import_modal <- function() {
  modalDialog(
    title = "Import Rule",
    size = "m",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Cancel"),
      actionButton("rule_import_save", "Import", icon = icon("file-import"),
                   class = "cops-ds-btn cops-ds-btn-primary")
    ),
    fileInput("rule_import_file", "Rule JSON file", accept = c("application/json", ".json")),
    textAreaInput("rule_import_json", "Or paste JSON here", value = "", rows = 8, resize = "vertical")
  )
}

# Choice helpers for UI inputs
cops_rule_metric_choices <- function(metrics = COPS_RULE_METRICS, data = NULL,
                                     top_n = NULL, selected = NULL) {
  if (!is.null(top_n)) return(cops_rule_overview_metric_choices(selected))
  cats <- unique(vapply(metrics, function(m) cops_or_dash(m$category, "General"), ""))
  opts <- list()
  for (c in cats) {
    ms <- Filter(function(m) identical(cops_or_dash(m$category, "General"), c), metrics)
    if (length(ms) == 0) next
    .tmp <- setNames(
      vapply(ms, function(m) m$id, ""),
      vapply(ms, function(m) m$label, "")
    )
    opts[[c]] <- .tmp
  }
  opts
}

cops_rule_operator_choices <- function(metric = NULL) {
  numeric_choices <- c(
    ">" = ">", ">=" = ">=", "<" = "<", "<=" = "<=",
    "=" = "=", "!=" = "!=", "between" = "between",
    "outside range" = "outside"
  )
  state_choices <- c(
    "equals" = "equals", "does not equal" = "does_not_equal",
    "changes to" = "changes_to", "changes from" = "changes_from"
  )
  if (cops_or_dash(metric, "") %in% c("ssh_status", "bmc_status")) {
    state_choices <- c(state_choices,
      "becomes unavailable" = "becomes_unavailable",
      "remains unavailable" = "remains_unavailable",
      "recovers" = "recovers")
  }
  definition <- cops_rule_metric_def(cops_or_dash(metric, ""), COPS_RULE_METRICS)
  if (is.null(definition)) return(c(numeric_choices, state_choices))
  if (identical(cops_or_dash(definition$data_type, "numeric"), "state")) {
    state_choices
  } else numeric_choices
}

cops_rule_recipient_choices <- function() {
  groups <- names(COPS_NOTIFICATION_CFG$groups)
  setNames(groups, paste0("Group: ", groups))
}

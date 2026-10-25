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
    h4("Rule Catalog"),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header",
          "Metric Rules",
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
        # Administration Center (flag ON): the state-shell renderUI swaps
        # noperm/error/empty shells with the captioned datatable — the inner
        # widget keeps elementId rule_table so input$rule_table_rows_selected
        # is unchanged.  Flag OFF keeps the legacy direct DataTables output.
        if (isTRUE(cops_admin_center_enabled()))
          uiOutput("rule_table_shell")
        else
          DT::dataTableOutput("rule_table"),
        hr(),
        uiOutput("rule_detail_panel")
      )
    ),
    br()
  )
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
    cops_action_button("rule_toggle", "Disable Rule", icon = icon("pause"),
                 class = "cops-ds-btn cops-ds-btn-outline")
  } else {
    cops_action_button("rule_toggle", "Enable Rule", icon = icon("play"),
                 class = "cops-ds-btn cops-ds-btn-outline")
  }

  body <- if (can_admin) tagList(
    div(class = "cops-ds-flex-row",
      actionButton("rule_edit", "Edit Rule", icon = icon("edit"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      action_btn,
      cops_action_button("rule_delete", "Delete Rule", icon = icon("trash"),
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
      cops_ds_kv(if (identical(cops_or_dash(rule$condition_type, "metric_threshold"), "service_availability")) "Service coverage" else "Metric coverage",
        paste0(as.integer(rule$metric_count %||% 0), " / ", as.integer(rule$scope_count %||% 0), " scoped nodes")),
      cops_ds_kv("Health detail", cops_or_dash(rule$evaluation_detail, "Not evaluated yet.")),
      cops_ds_kv("Notification behavior", cops_or_dash(rule$notification_mode, "legacy_digest")),
      cops_ds_kv("Aggregation", if (as.integer(rule$batch_window_seconds %||% 0) == 0L) "Immediate"
        else paste0(as.integer(rule$batch_window_seconds) / 60, " minutes")),
      cops_ds_kv("Grouping", cops_or_dash(rule$group_by, "rule")),
      cops_ds_kv("Last triggered", last_ev),
      cops_ds_kv("Last email", last_email)
    ),
    h5("Evaluation diagnostics"),
    div(class = "cops-muted",
        "Why this rule did or did not fire, from stored evidence."),
    uiOutput("rule_diagnostics"),
    h5("Recent Incident Activity"),
    if (nrow(event_history) == 0) {
      div(class = "cops-muted", "No incident notifications yet.")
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
    h5("Current State Preview"),
    div(class = "cops-muted",
        "Read-only evaluation of cached evidence; it does not change incident state or send email."),
    verbatimTextOutput("rule_preview_result"),
    h5("Synthetic Test Result"),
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
#'
#' Fields are grouped into four disclosure blocks (details/trigger, recovery,
#' notification behavior, recipients); preview, test, and save stay visible.
cops_rule_editor_modal <- function() {
  section <- function(num, title, hint, ...) {
    shiny::tags$section(class = "cops-rule-step",
      `data-rule-step` = num,
      div(class = "cops-rule-step-head",
        span(class = "cops-rule-step-num", num),
        div(strong(title), div(class = "cops-muted", hint))),
      div(class = "cops-rule-step-body", ...))
  }
  block <- function(title, hint, ..., open = FALSE) {
    b <- tags$details(class = "cops-notify-routing-group cops-rule-editor-block",
      tags$summary(
        span(class = "cops-notify-routing-name", title),
        span(class = "cops-muted cops-rule-editor-block-hint", hint)),
      div(class = "cops-notify-routing-body", ...))
    if (isTRUE(open)) b$attribs$open <- "open"
    b
  }
  modalDialog(
    title = uiOutput("rule_editor_title"),
    size = "l",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Cancel"),
      cops_action_button("rule_save", "Save Rule", icon = icon("save"),
                   class = "cops-ds-btn cops-ds-btn-primary")
    ),
    div(class = "cops-ds-form cops-rule-incident-editor",
      div(class = "cops-rule-steps",

      block("Details & trigger", "Condition, scope, and threshold", open = TRUE,
      section(1, "What to monitor", "Pick the condition type and the metric or service it watches.",
        selectInput("rule_condition_type", "Condition type",
          choices = c("Metric Threshold" = "metric_threshold",
                      "Service Availability" = "service_availability"),
          selected = "metric_threshold", width = "260px"),
        conditionalPanel(
          condition = "input.rule_condition_type == 'metric_threshold'",
          div(class = "cops-ds-form-row",
            selectInput("rule_metric", "Metric (data-center overview)",
                        choices = cops_rule_overview_metric_choices(), width = "340px",
                        selectize = FALSE)),
          div(class = "cops-muted",
              "This list contains the supported availability, thermal, power, capacity, GPU, storage, and collection metrics."),
          uiOutput("rule_metric_health")),
        conditionalPanel(
          condition = "input.rule_condition_type == 'service_availability'",
          div(class = "cops-rule-service-condition",
            uiOutput("rule_service_selector"),
            div(class = "cops-ds-form-row",
              selectInput("rule_service_expected", "Expected state",
                          choices = c("Running" = "RUNNING"), width = "180px"),
              selectInput("rule_service_operator", "Trigger when",
                          choices = c("Service is not running" = "not_running"), width = "240px"),
              selectInput("rule_service_expectation", "Expected on",
                          choices = c("Selected scope" = "selected_scope",
                                      "Nodes where previously observed" = "observed"),
                          width = "260px")
            ),
            uiOutput("rule_service_health"))) ),

      section(2, "Infrastructure scope", "Which nodes this rule evaluates against.",  # in Details block
        div(class = "cops-ds-form-row",
          selectInput("rule_scope_type", "Infrastructure scope",
                      choices = c("All infrastructure" = "all", "Specific cluster" = "cluster",
                                  "Multiple clusters" = "clusters", "Specific node" = "node",
                                  "Multiple nodes" = "nodes", "Rack" = "rack",
                                  "Profile" = "node_type", "CPU nodes" = "cpu_nodes",
                                  "GPU nodes" = "gpu_nodes", "Has GPU" = "has_gpu"),
                      width = "220px"),
          uiOutput("rule_scope_value_ui"))),

      section(3, "Trigger condition", "The operator and threshold that make the condition true.",
        conditionalPanel(
          condition = "input.rule_condition_type == 'metric_threshold'",
          div(class = "cops-ds-form-row",
            selectInput("rule_operator", "Operator",
                        choices = cops_rule_operator_choices("cpu_temp_max_c"), width = "180px"),
            uiOutput("rule_threshold_ui"),
            conditionalPanel(
              condition = "input.rule_operator == 'between' || input.rule_operator == 'outside'",
              uiOutput("rule_threshold2_ui")))),
        conditionalPanel(
          condition = "input.rule_condition_type == 'service_availability'",
          div(class = "cops-muted",
            "Triggers when the selected service is not running on the scoped nodes.")),
        div(class = "cops-rule-condition-sentence cops-muted",
            "When fired: ", uiOutput("rule_condition_sentence", inline = TRUE)))),  # /Details & trigger

      block("Recovery", "Persistence and what proves recovery",
      section(4, "Persistence & recovery",
        "How long the condition must hold, and what proves recovery.",
        div(class = "cops-ds-form-row",
          selectInput("rule_duration", "Trigger after condition remains true for",
                      choices = cops_duration_choices(recovery = FALSE),
                      width = "300px"),
          conditionalPanel(
            condition = "input.rule_duration == 'custom'",
            numericInput("rule_duration_custom", "Custom duration (seconds)", value = 300, min = 0, width = "180px")
          )
        ),
        div(class = "cops-muted",
            "Recovery is never inferred from missing data. It requires a verified healthy metric or RUNNING service state."),
        div(class = "cops-ds-form-row",
          selectInput("rule_recovery_duration", "Condition must remain recovered for",
            choices = cops_duration_choices(recovery = TRUE),
            width = "280px"),
          conditionalPanel(condition = "input.rule_recovery_duration == 'custom'",
            numericInput("rule_recovery_duration_custom", "Custom recovery duration (seconds)",
                         value = 180, min = 0, width = "240px"))
        ),
        conditionalPanel(condition = "input.rule_condition_type == 'metric_threshold'",
          checkboxInput("rule_recovery_enabled", "Use a separate recovery threshold (hysteresis)", value = FALSE),
          conditionalPanel(condition = "input.rule_recovery_enabled == true",
            div(class = "cops-ds-form-row",
              selectInput("rule_recovery_operator", "Resolve operator",
                          choices = c("<" = "<", "<=" = "<=", "=" = "=", ">" = ">", ">=" = ">=", "!=" = "!="), width = "150px"),
              uiOutput("rule_recovery_threshold_ui")))))),  # /Recovery

      block("Notification behavior", "Severity, grouping, and flood protection",
      section(5, "Severity", "How urgent the notification reads.",
        selectInput("rule_severity", "Severity",
                    choices = c("INFO", "WARNING", "HIGH", "CRITICAL", "SECURITY", "MAINTENANCE"),
                    width = "140px"),
        div(class = "cops-muted",
            "INFO: awareness, WARNING: investigate, HIGH: urgent, CRITICAL: immediate action, SECURITY: access/security, MAINTENANCE: planned work.")),

      section(6, "Cooldown, batching & repeat", "Flood protection and how alerts are grouped.",
        div(class = "cops-ds-form-row",
          selectInput("rule_group_by", "Group affected nodes by",
            choices = c("Rule" = "rule", "Individual node" = "node",
                        "Cluster" = "cluster", "Rack" = "rack",
                        "Entire affected scope" = "scope"), width = "230px"),
          selectInput("rule_batch_window", "Aggregation window",
            choices = c("Immediate / no aggregation" = "0", "1 minute" = "60",
              "5 minutes" = "300", "10 minutes" = "600", "15 minutes" = "900",
              "30 minutes" = "1800", "Custom" = "custom"),
            selected = "300", width = "240px"),
          conditionalPanel(condition = "input.rule_batch_window == 'custom'",
            numericInput("rule_batch_window_custom", "Custom aggregation (seconds)",
                         value = 300, min = 60, width = "230px"))),
        selectInput("rule_cooldown", "Minimum time before re-alerting after recovery",
                    choices = c("No extra delay" = "0", "5 minutes" = "300", "15 minutes" = "900",
                                "30 minutes" = "1800", "1 hour" = "3600", "4 hours" = "14400",
                                "12 hours" = "43200", "24 hours" = "86400", "Custom" = "custom"),
                    width = "180px"),
        conditionalPanel(
          condition = "input.rule_cooldown == 'custom'",
          numericInput("rule_cooldown_custom", "Custom cooldown (seconds)", value = 300, min = 0, width = "180px")),
        selectInput("rule_missing_policy", "If telemetry becomes unavailable",
          choices = c("Mark state UNKNOWN" = "mark_unknown", "Ignore (preserve current incident state)" = "ignore",
                      "Send a warning" = "warning", "Create data-quality incident" = "data_quality_incident"),
          selected = "mark_unknown", width = "360px"),
        div(class = "cops-muted",
            "One grouped table is sent per policy window. Missing data never resolves an incident, and cooldown applies only after a verified recovery."))),  # /Notification behavior

      block("Recipients", "Who is notified and how escalation works",
      section(7, "Recipients & Escalation", "Who is notified and how escalation works.",
        div(class = "cops-ds-form-row",
          selectInput("rule_notification_mode", "Notification behavior",
            choices = c("Notify once when triggered" = "trigger_once",
                        "Notify on trigger and recovery" = "trigger_recovery",
                        "Repeat while active" = "repeat",
                        "Escalate while active" = "escalate",
                        "Digest / aggregate" = "digest"),
            selected = "trigger_recovery", width = "280px"),
          selectInput("rule_recipient_group", "Recipient group",
                      choices = cops_rule_recipient_choices(), width = "220px")),
        conditionalPanel(condition = "input.rule_notification_mode == 'repeat'",
          div(class = "cops-ds-form-row",
            selectInput("rule_repeat_interval", "Repeat every",
              choices = c("5 minutes" = "300", "15 minutes" = "900",
                "30 minutes" = "1800", "1 hour" = "3600", "Custom" = "custom"),
              selected = "900", width = "200px"),
            conditionalPanel(condition = "input.rule_repeat_interval == 'custom'",
              numericInput("rule_repeat_interval_custom", "Custom repeat (seconds)",
                           value = 900, min = 60, width = "220px")))),
        conditionalPanel(condition = "input.rule_notification_mode == 'escalate'",
          div(class = "cops-ds-form-row",
            selectInput("rule_escalation_after", "Escalate after",
              choices = c("5 minutes" = "300", "15 minutes" = "900",
                "30 minutes" = "1800", "1 hour" = "3600"), selected = "900", width = "190px"),
            selectInput("rule_escalation_group", "Escalate to",
              choices = cops_rule_recipient_choices(), width = "240px"))))),  # /Recipients

      section(8, "Preview", "Generated name, description, and the mail as recipients would see it.",
        div(class = "cops-rule-name-block",
          div(class = "control-label", "Rule name"),
          uiOutput("rule_name_preview")),
        div(class = "cops-rule-description-block",
          div(class = "control-label", "Description"),
          uiOutput("rule_description_preview")),
        uiOutput("rule_email_preview")),

      section(9, "Test", "Evaluate the saved rule against current evidence or send a synthetic test mail to the authorized test recipient only.",
        div(class = "cops-ds-flex-row",
          cops_action_button("rule_preview_current", "Evaluate Current State",
                       icon = icon("magnifying-glass-chart"),
                       class = "cops-ds-btn cops-ds-btn-outline"),
          cops_action_button("rule_trigger", "Send Synthetic Test",
                       icon = icon("paper-plane"),
                       class = "cops-ds-btn cops-ds-btn-primary")),
        div(class = "cops-muted",
          "Testing uses the saved rule — save first when creating a new rule.")),

      section(10, "Save & enable", "Rules evaluate on the next collection cycle once enabled.",
        checkboxInput("rule_enabled", "Enabled", value = FALSE))),

      div(style = "display:none;", textInput("rule_id_edit", label = NULL, value = ""))
    )
  )
}

#' Duration choice vectors shared by rule and workload editors.
cops_duration_choices <- function(recovery = FALSE) {
  if (isTRUE(recovery))
    return(c("Immediate" = "0", "30 seconds" = "30", "1 minute" = "60",
      "2 minutes" = "120", "3 minutes" = "180", "5 minutes" = "300",
      "10 minutes" = "600", "15 minutes" = "900", "Custom" = "custom"))
  c("Immediate" = "0", "30 seconds" = "30", "1 minute" = "60",
    "2 minutes" = "120", "5 minutes" = "300", "10 minutes" = "600",
    "15 minutes" = "900", "30 minutes" = "1800", "1 hour" = "3600",
    "Custom" = "custom")
}

#' Test rule preview/result modal.
cops_rule_trigger_modal <- function() {
  modalDialog(
    title = "Synthetic Notification Test",
    size = "m",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Close")
    ),
    div(class = "cops-ds-form",
      h4("Synthetic Test Result"),
      verbatimTextOutput("rule_trigger_result_modal"),
      hr(),
      p("Synthetic failure evidence was sent through the test notification path. No real node or service state was changed.")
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
      cops_action_button("rule_import_save", "Import", icon = icon("file-import"),
                   class = "cops-ds-btn cops-ds-btn-primary")
    ),
    fileInput("rule_import_file", "Rule JSON file", accept = c("application/json", ".json")),
    textAreaInput("rule_import_json", "Or paste JSON here", value = "", rows = 8, resize = "vertical")
  )
}

# Choice helpers for UI inputs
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

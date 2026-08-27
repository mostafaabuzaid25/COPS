# R/rule_ui.R — UI for the advanced Rule-Based Notification Creator

#' Rule manager card embedded inside Config > Notifications.
cops_rule_manager_ui <- function() {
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
    br(),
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

#' Rule detail panel with status and actions.
cops_rule_detail_ui <- function(rule, cond_status, email_status, events, outbox, can_admin = TRUE) {
  if (is.null(rule)) {
    return(div(class = "cops-muted", "Select a rule from the table to see details."))
  }

  enabled <- isTRUE(as.integer(rule$enabled) == 1)
  last_ev <- cops_or_dash(rule$last_triggered, "Never")
  last_email <- if (nrow(outbox) > 0) outbox$sent_at[1] else "Never"
  if (!nzchar(last_email) || is.na(last_email)) last_email <- "Never"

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
      actionButton("rule_duplicate", "Duplicate", icon = icon("copy"),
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
      cops_ds_kv("Condition", cond_status),
      cops_ds_kv("Email", email_status),
      cops_ds_kv("Evaluation health", cops_or_dash(rule$evaluation_status, "NEVER")),
      cops_ds_kv("Metric coverage", paste0(as.integer(rule$metric_count %||% 0), " / ", as.integer(rule$scope_count %||% 0), " scoped nodes")),
      cops_ds_kv("Health detail", cops_or_dash(rule$evaluation_detail, "Not evaluated yet.")),
      cops_ds_kv("Scope table interval", paste0(as.integer(rule$batch_window_seconds %||% 300) / 60, " minutes")),
      cops_ds_kv("Last triggered", last_ev),
      cops_ds_kv("Last email", last_email)
    ),
    h5("Latest Events"),
    if (nrow(events) == 0) {
      div(class = "cops-muted", "No events yet.")
    } else {
      DT::datatable(events[, c("event_id", "hostname", "status", "current_value", "triggered_at", "resolved_at")],
                    rownames = FALSE, options = list(dom = "t", scrollX = TRUE, pageLength = 5))
    },
    h5("Latest Deliveries"),
    if (nrow(outbox) == 0) {
      div(class = "cops-muted", "No deliveries yet.")
    } else {
      DT::datatable(outbox[, c("message_id", "recipient", "subject", "status", "transport", "attempt_count", "sent_at", "error_summary")],
                    rownames = FALSE, options = list(dom = "t", scrollX = TRUE, pageLength = 5))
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
      textInput("rule_name", "Rule Name", value = "", width = "100%"),
      textAreaInput("rule_description", "Description", value = "", rows = 2, resize = "vertical"),
      checkboxInput("rule_enabled", "Enabled", value = FALSE),

      h5("Condition"),
      div(class = "cops-ds-form-row",
        selectInput("rule_metric", "Metric", choices = c("Loading..." = ""), width = "320px"),
        selectInput("rule_operator", "Operator", choices = cops_rule_operator_choices(), width = "160px"),
        textInput("rule_threshold", "Threshold", value = "", width = "120px"),
        conditionalPanel(
          condition = "input.rule_operator == 'between' || input.rule_operator == 'outside'",
          textInput("rule_threshold2", "Threshold 2", value = "", width = "120px")
        )
      ),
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
cops_rule_metric_choices <- function(metrics = COPS_RULE_METRICS) {
  cats <- unique(vapply(metrics, function(m) m$category, ""))
  opts <- list()
  for (c in cats) {
    ms <- Filter(function(m) identical(m$category, c), metrics)
    setNames(
      vapply(ms, function(m) m$id, ""),
      vapply(ms, function(m) m$label, "")
    ) -> .tmp
    opts[[c]] <- .tmp
  }
  opts
}

cops_rule_operator_choices <- function() {
  c(
    ">" = ">",
    ">=" = ">=",
    "<" = "<",
    "<=" = "<=",
    "=" = "=",
    "!=" = "!=",
    "between" = "between",
    "outside range" = "outside",
    "equals" = "equals",
    "does not equal" = "does_not_equal",
    "contains" = "contains",
    "does not contain" = "does_not_contain",
    "becomes unavailable" = "becomes_unavailable",
    "remains unavailable" = "remains_unavailable",
    "recovers" = "recovers",
    "changes to" = "changes_to",
    "changes from" = "changes_from"
  )
}

cops_rule_recipient_choices <- function() {
  groups <- names(COPS_NOTIFICATION_CFG$groups)
  setNames(groups, paste0("Group: ", groups))
}

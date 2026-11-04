# R/rule_custom_ui.R — UI for custom script rules

cops_custom_rules_ui <- function() {
  tagList(
    h4("Custom Rules"),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header",
        "Custom Rules",
        div(class = "cops-ds-flex-row",
          actionButton("custom_rule_create", "Create Rule", icon = icon("plus"),
                       class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-primary"),
          cops_action_button("custom_rule_refresh", "Refresh", icon = icon("sync"),
                       class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline")
        )
      ),
      div(class = "cops-ds-card-body",
        p(class = "cops-muted", "Custom rules fan out one Bash or Python command to every node in the selected scope. Per-node CSV output is combined into one branded email table."),
        DT::dataTableOutput("custom_rule_table"),
        hr(),
        uiOutput("custom_rule_detail_panel")
      )
    ),
    br()
  )
}

cops_custom_rule_detail_ui <- function(rule, result, can_admin = TRUE) {
  if (is.null(rule)) {
    return(div(class = "cops-muted", "Select a custom rule to see details and output."))
  }

  enabled <- isTRUE(as.integer(rule$enabled) == 1)
  dry_run <- isTRUE(as.integer(rule$dry_run) == 1)

  action_btn <- if (enabled) {
    cops_action_button("custom_rule_toggle", "Disable Rule", icon = icon("pause"),
                 class = "cops-ds-btn cops-ds-btn-outline")
  } else {
    cops_action_button("custom_rule_toggle", "Enable Rule", icon = icon("play"),
                 class = "cops-ds-btn cops-ds-btn-outline")
  }

  body <- if (can_admin) tagList(
    div(class = "cops-ds-flex-row",
      cops_action_button("custom_rule_test", "Test Rule", icon = icon("bolt"),
                   class = "cops-ds-btn cops-ds-btn-primary"),
      cops_action_button("custom_rule_test_email", "Send Test Email", icon = icon("envelope"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      actionButton("custom_rule_edit", "Edit Rule", icon = icon("edit"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      action_btn,
      cops_action_button("custom_rule_delete", "Delete Rule", icon = icon("trash"),
                   class = "cops-ds-btn cops-ds-btn-danger")
    ),
    br(),
    h5("Rule State"),
    cops_ds_dl(
      cops_ds_kv("Rule", rule$name),
      cops_ds_kv("Enabled", if (enabled) "Yes" else "No"),
      cops_ds_kv("Dry run", if (dry_run) "Yes" else "No"),
      cops_ds_kv("Script type", rule$script_type),
      cops_ds_kv("Output type", "Per-node CSV table"),
      cops_ds_kv("Scope", cops_custom_rule_scope_text(rule)),
      cops_ds_kv("Recipient group", cops_or_dash(rule$recipient_group, "None")),
      cops_ds_kv("Schedule", cops_custom_rule_schedule_text(rule)),
      cops_ds_kv("Last run", cops_or_dash(rule$last_run, "Never")),
      cops_ds_kv("Last status", cops_or_dash(rule$last_status, "—")),
      cops_ds_kv("Next run", cops_or_dash(rule$next_run, "—"))
    ),
    h5("Latest Output"),
    if (nzchar(cops_or_dash(rule$last_output, ""))) {
      parsed <- tryCatch(suppressWarnings(
        read.csv(text = rule$last_output, stringsAsFactors = FALSE, check.names = FALSE)),
        error = function(e) NULL)
      if (is.data.frame(parsed) && ncol(parsed) > 0) {
        DT::datatable(parsed, rownames = FALSE, class = "compact stripe",
                      options = list(dom = "t", scrollX = TRUE, ordering = FALSE))
      } else {
        div(class = "cops-ds-code-block", pre(rule$last_output))
      }
    } else {
      div(class = "cops-muted", "No output yet.")
    },
    h5("Test Result"),
    if (!is.null(result)) {
      tagList(
        div(class = "cops-ds-flex-row",
          strong(paste("Status:", result$status)),
          if (!is.null(result$elapsed_s)) span(class = "cops-muted",
                                               paste0(sprintf("%.2f", result$elapsed_s), " s")) else NULL,
          if (!is.null(result$exit_code)) span(class = "cops-muted",
                                               paste0("exit ", result$exit_code)) else NULL,
          if (!is.null(result$scope_count)) span(class = "cops-muted",
                                                 paste0(result$scope_count, " scoped nodes")) else NULL
        ),
        if (result$output_type == "csv" && is.data.frame(result$data)) {
          DT::datatable(result$data, rownames = FALSE, class = "compact stripe",
                        options = list(dom = "t", scrollX = TRUE, ordering = FALSE))
        } else {
          div(class = "cops-ds-code-block", pre(result$output_text))
        }
      )
    } else {
      div(class = "cops-muted", "Click Test Rule to run the script once without changing the schedule.")
    }
  ) else {
    div(class = "cops-muted", "You do not have permission to manage custom rules.")
  }

  div(class = "cops-ds-card compact",
    div(class = "cops-ds-card-header", "Custom Rule Detail"),
    div(class = "cops-ds-card-body", body)
  )
}

cops_custom_rule_editor_modal <- function() {
  modalDialog(
    title = uiOutput("custom_rule_editor_title"),
    size = "l",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Cancel"),
      cops_action_button("custom_rule_save", "Save Rule", icon = icon("save"),
                   class = "cops-ds-btn cops-ds-btn-primary")
    ),
    div(class = "cops-ds-form",
      textInput("custom_rule_name", "Rule name", value = ""),
      uiOutput("custom_rule_name_msg"),
      textAreaInput("custom_rule_description", "Description", value = "", rows = 2,
                    resize = "vertical"),
      div(class = "cops-ds-form-row",
        selectInput("custom_rule_script_type", "Interpreter",
                    choices = c("Bash" = "bash", "Python" = "python"),
                    selected = "bash", width = "140px"),
        div(class = "cops-ds-kv", tags$span(class = "cops-muted", "Output"),
            tags$strong("CSV email table"))
      ),
      textAreaInput("custom_rule_script_text", "Command / script (runs once on every scoped node)",
                    value = "", rows = 10, resize = "vertical",
                    placeholder = "echo \"hello,world\""),
      uiOutput("custom_rule_script_msg"),
      div(class = "cops-muted",
          "Print CSV to stdout. A one-line result is treated as data. For named columns, print a header followed by at least one data row. COPS adds Hostname, execution Status, and Error columns."),

      h5("Schedule"),
      p(class = "cops-muted", "Run every"),
      div(class = "cops-ds-form-row cops-custom-interval-row",
        tags$div(class = "cops-custom-interval-unit",
          tags$label("Months", `for` = "custom_rule_interval_months"),
          numericInput("custom_rule_interval_months", label = NULL, value = 0, min = 0, width = "70px")
        ),
        tags$div(class = "cops-custom-interval-unit",
          tags$label("Days", `for` = "custom_rule_interval_days"),
          numericInput("custom_rule_interval_days", label = NULL, value = 0, min = 0, width = "70px")
        ),
        tags$div(class = "cops-custom-interval-unit",
          tags$label("Hours", `for` = "custom_rule_interval_hours"),
          numericInput("custom_rule_interval_hours", label = NULL, value = 0, min = 0, width = "70px")
        ),
        tags$div(class = "cops-custom-interval-unit",
          tags$label("Minutes", `for` = "custom_rule_interval_minutes"),
          numericInput("custom_rule_interval_minutes", label = NULL, value = 5, min = 0, width = "70px")
        ),
        tags$div(class = "cops-custom-interval-unit",
          tags$label("Seconds", `for` = "custom_rule_interval_seconds"),
          numericInput("custom_rule_interval_seconds", label = NULL, value = 0, min = 0, width = "70px")
        )
      ),
      div(class = "cops-muted",
          "The interval parts are added together; at least 1 second is required. Schedules are evaluated at the refresh cadence."),

      h5("Scope & Routing"),
      div(class = "cops-ds-form-row",
        selectInput("custom_rule_scope_type", "Scope",
                    choices = c("All infrastructure" = "all", "Specific cluster" = "cluster",
                                "Multiple clusters" = "clusters", "Specific node" = "node",
                                "Multiple nodes" = "nodes", "Rack" = "rack",
                                "Profile" = "node_type", "CPU nodes" = "cpu_nodes",
                                "GPU nodes" = "gpu_nodes", "Has GPU" = "has_gpu"),
                    selected = "all", width = "180px"),
        uiOutput("custom_rule_scope_value_ui"),
        selectInput("custom_rule_recipient_group", "Recipient group",
                    choices = c("None (store only)" = "", cops_rule_recipient_choices()),
                    selected = "", width = "200px")
      ),
      div(class = "cops-muted",
          "The command is executed by one bounded SSH fan-out on the selected nodes. If a recipient group is selected, all node results are collected into one COPS email table per scheduled run."),

      h5("Options"),
      div(class = "cops-ds-form-row",
        checkboxInput("custom_rule_enabled", "Enabled", value = TRUE),
        checkboxInput("custom_rule_dry_run", "Dry run", value = FALSE)
      ),

      div(style = "display:none;", textInput("custom_rule_id_edit", label = NULL, value = ""))
    )
  )
}

cops_custom_rule_schedule_text <- function(rule) {
  parts <- c()
  if (as.integer(rule$interval_months %||% 0) > 0)  parts <- c(parts, paste(rule$interval_months, "mo"))
  if (as.integer(rule$interval_days %||% 0) > 0)    parts <- c(parts, paste(rule$interval_days, "d"))
  if (as.integer(rule$interval_hours %||% 0) > 0)   parts <- c(parts, paste(rule$interval_hours, "h"))
  if (as.integer(rule$interval_minutes %||% 0) > 0) parts <- c(parts, paste(rule$interval_minutes, "m"))
  if (as.integer(rule$interval_seconds %||% 0) > 0) parts <- c(parts, paste(rule$interval_seconds, "s"))
  if (length(parts) == 0) return("0 s")
  paste(parts, collapse = " ")
}

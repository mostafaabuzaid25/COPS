# R/rule_ui.R — UI for the advanced Rule-Based Notification Creator

#' Rule manager card embedded inside Config > Notifications.
ksl_rule_manager_ui <- function() {
  tagList(
    h4("Notification Rules"),
    div(class = "ksl-ds-card compact",
      div(class = "ksl-ds-card-header",
          "Custom Rules",
          div(class = "ksl-ds-flex-row",
            actionButton("rule_create", "Create Rule", icon = icon("plus"),
                         class = "ksl-ds-btn ksl-ds-btn-sm ksl-ds-btn-primary"),
            actionButton("rule_import", "Import Rule", icon = icon("file-import"),
                         class = "ksl-ds-btn ksl-ds-btn-sm ksl-ds-btn-outline"),
            downloadButton("rule_export_all", "Export All",
                           class = "ksl-ds-btn ksl-ds-btn-sm ksl-ds-btn-outline")
          )
      ),
      div(class = "ksl-ds-card-body",
        DT::dataTableOutput("rule_table")
      )
    ),
    br(),
    uiOutput("rule_editor_modal_container"),
    uiOutput("rule_test_modal_container"),
    uiOutput("rule_import_modal_container")
  )
}

#' Rule editor modal UI.
ksl_rule_editor_modal <- function() {
  modalDialog(
    title = uiOutput("rule_editor_title"),
    size = "l",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Cancel"),
      actionButton("rule_save", "Save Rule", icon = icon("save"),
                   class = "ksl-ds-btn ksl-ds-btn-primary")
    ),
    div(class = "ksl-ds-form",
      textInput("rule_name", "Rule Name", value = "", width = "100%"),
      textAreaInput("rule_description", "Description", value = "", rows = 2, resize = "vertical"),
      checkboxInput("rule_enabled", "Enabled", value = TRUE),

      h5("Condition"),
      div(class = "ksl-ds-form-row",
        selectInput("rule_metric", "Metric", choices = ksl_rule_metric_choices(), width = "220px"),
        selectInput("rule_operator", "Operator", choices = ksl_rule_operator_choices(), width = "140px"),
        textInput("rule_threshold", "Threshold", value = "", width = "120px"),
        conditionalPanel(
          condition = "input.rule_operator == 'between' || input.rule_operator == 'outside'",
          textInput("rule_threshold2", "Threshold 2", value = "", width = "120px")
        )
      ),

      div(class = "ksl-ds-form-row",
        selectInput("rule_duration", "Duration",
                    choices = c("Immediate" = "0", "30 seconds" = "30", "1 minute" = "60",
                                "5 minutes" = "300", "10 minutes" = "600", "15 minutes" = "900",
                                "30 minutes" = "1800", "1 hour" = "3600", "Custom" = "custom"),
                    width = "180px"),
        conditionalPanel(
          condition = "input.rule_duration == 'custom'",
          numericInput("rule_duration_custom", "Custom duration (seconds)", value = 300, min = 0, width = "180px")
        )
      ),

      h5("Scope"),
      div(class = "ksl-ds-form-row",
        selectInput("rule_scope_type", "Scope",
                    choices = c("All infrastructure" = "all", "Specific cluster" = "cluster",
                                "Multiple clusters" = "clusters", "Specific node" = "node",
                                "Multiple nodes" = "nodes", "Rack" = "rack",
                                "Node type" = "node_type", "CPU nodes" = "cpu_nodes",
                                "GPU nodes" = "gpu_nodes", "GPU nodes" = "has_gpu"),
                    width = "200px"),
        textInput("rule_scope_value", "Scope value", value = "", width = "300px",
                  placeholder = "e.g. pioneer, gput041, KH27")
      ),

      h5("Notification"),
      div(class = "ksl-ds-form-row",
        selectInput("rule_severity", "Severity",
                    choices = c("INFO", "WARNING", "HIGH", "CRITICAL", "SECURITY", "MAINTENANCE"),
                    width = "140px"),
        selectInput("rule_recipient_group", "Recipient group",
                    choices = ksl_rule_recipient_choices(), width = "220px")
      ),

      h5("Email"),
      textInput("rule_subject", "Subject", value = "", width = "100%"),
      textAreaInput("rule_body", "Body", value = "", rows = 8, resize = "vertical", width = "100%"),

      h5("Recovery"),
      checkboxInput("rule_recovery_enabled", "Send recovery notification", value = FALSE),
      conditionalPanel(
        condition = "input.rule_recovery_enabled == true",
        div(class = "ksl-ds-form-row",
          selectInput("rule_recovery_operator", "Recovery operator",
                      choices = c("<" = "<", "<=" = "<=", "=" = "=", ">" = ">", ">=" = ">=", "!=" = "!="), width = "140px"),
          textInput("rule_recovery_threshold", "Recovery threshold", value = "", width = "120px")
        ),
        textInput("rule_recovery_subject", "Recovery subject", value = "", width = "100%"),
        textAreaInput("rule_recovery_body", "Recovery body", value = "", rows = 4, resize = "vertical", width = "100%")
      ),

      h5("Cooldown"),
      selectInput("rule_cooldown", "Cooldown",
                  choices = c("No repeat" = "0", "5 minutes" = "300", "15 minutes" = "900",
                              "30 minutes" = "1800", "1 hour" = "3600", "4 hours" = "14400",
                              "12 hours" = "43200", "24 hours" = "86400", "Custom" = "custom"),
                  width = "180px"),
      conditionalPanel(
        condition = "input.rule_cooldown == 'custom'",
        numericInput("rule_cooldown_custom", "Custom cooldown (seconds)", value = 300, min = 0, width = "180px")
      ),

      div(style = "display:none;", textInput("rule_id_edit", label = NULL, value = ""))
    )
  )
}

#' Test rule preview modal.
ksl_rule_test_modal <- function() {
  modalDialog(
    title = "Test Rule",
    size = "m",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Cancel"),
      actionButton("rule_test_send", "Send Test", icon = icon("envelope"),
                   class = "ksl-ds-btn ksl-ds-btn-primary")
    ),
    div(class = "ksl-ds-form",
      p("This will create a synthetic event for this rule and send it through the real notification pipeline."),
      p(strong("Test recipient: "), "mxa1026@case.edu"),
      hr(),
      h5("Preview"),
      textOutput("rule_test_subject"),
      verbatimTextOutput("rule_test_body"),
      div(style = "display:none;", textInput("rule_test_id", label = NULL, value = ""))
    )
  )
}

#' Import rule modal.
ksl_rule_import_modal <- function() {
  modalDialog(
    title = "Import Rule",
    size = "m",
    easyClose = TRUE,
    footer = tagList(
      modalButton("Cancel"),
      actionButton("rule_import_save", "Import", icon = icon("file-import"),
                   class = "ksl-ds-btn ksl-ds-btn-primary")
    ),
    fileInput("rule_import_file", "Rule JSON file", accept = c("application/json", ".json")),
    textAreaInput("rule_import_json", "Or paste JSON here", value = "", rows = 8, resize = "vertical")
  )
}

# Choice helpers for UI inputs
ksl_rule_metric_choices <- function() {
  setNames(
    vapply(KSL_RULE_METRICS, function(m) m$id, ""),
    vapply(KSL_RULE_METRICS, function(m) paste0(m$label, " (", m$category, ")"), "")
  )
}

ksl_rule_operator_choices <- function() {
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

ksl_rule_recipient_choices <- function() {
  groups <- names(KSL_NOTIFICATION_CFG$groups)
  setNames(groups, paste0("Group: ", groups))
}

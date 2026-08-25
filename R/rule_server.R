# R/rule_server.R — Server logic for the Rule-Based Notification Creator

ksl_rule_server <- function(input, output, session, rules_trigger, view_data, session_role) {

  rule_editing <- reactiveVal(NULL)
  rule_testing <- reactiveVal(NULL)

  # --- Rule table ---
  output$rule_table <- DT::renderDT({
    rules_trigger()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rules <- ksl_rules_list(con)
    if (nrow(rules) == 0) return(DT::datatable(data.frame(
      Rule = character(0), Scope = character(0), Condition = character(0),
      Type = character(0), Enabled = character(0), `Last Triggered` = character(0),
      Status = character(0), Actions = character(0), rule_id = character(0)
    )))

    df <- data.frame(
      Rule = rules$name,
      Scope = paste0(rules$scope_type, ifelse(nzchar(rules$scope_value), paste0(": ", rules$scope_value), "")),
      Condition = paste0(rules$metric, " ", rules$operator, " ", rules$threshold),
      Type = rules$severity,
      Enabled = ifelse(rules$enabled == 1, "Yes", "No"),
      `Last Triggered` = ksl_or_dash(rules$last_triggered, "Never"),
      Status = ifelse(rules$enabled == 1, "Active", "Disabled"),
      rule_id = rules$rule_id,
      stringsAsFactors = FALSE,
      check.names = FALSE
    )

    DT::datatable(df, rownames = FALSE, selection = "single", escape = FALSE,
                  options = list(dom = "tip", pageLength = 10, scrollX = TRUE,
                                 columnDefs = list(
                                   list(targets = 7, visible = FALSE),
                                   list(targets = 0, title = "Rule")
                                 )),
                  callback = JS("
                    table.on('click', 'button.rule-test', function() {
                      var row = table.row($(this).closest('tr'));
                      var id = row.data()[7];
                      Shiny.setInputValue('rule_test_btn', id, {priority: 'event'});
                    });
                    table.on('click', 'button.rule-edit', function() {
                      var row = table.row($(this).closest('tr'));
                      var id = row.data()[7];
                      Shiny.setInputValue('rule_edit_btn', id, {priority: 'event'});
                    });
                    table.on('click', 'button.rule-delete', function() {
                      var row = table.row($(this).closest('tr'));
                      var id = row.data()[7];
                      Shiny.setInputValue('rule_delete_btn', id, {priority: 'event'});
                    });
                  "))
  })

  # --- Modal containers ---
  output$rule_editor_modal_container <- renderUI({
    if (is.null(rule_editing())) return(NULL)
    ksl_rule_editor_modal()
  })

  output$rule_test_modal_container <- renderUI({
    if (is.null(rule_testing())) return(NULL)
    ksl_rule_test_modal()
  })

  output$rule_import_modal_container <- renderUI({
    if (!isTRUE(input$rule_import)) return(NULL)
    ksl_rule_import_modal()
  })

  # --- Create rule ---
  observeEvent(input$rule_create, {
    rule_editing(ksl_rule_default("New Rule"))
    showModal(ksl_rule_editor_modal())
    update_rule_editor_inputs(session, rule_editing())
  })

  # --- Edit rule ---
  observeEvent(input$rule_edit_btn, {
    id <- input$rule_edit_btn
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- ksl_rule_get(id, con)
    if (!is.null(rule)) {
      rule_editing(rule)
      showModal(ksl_rule_editor_modal())
      update_rule_editor_inputs(session, rule)
    }
  })

  # --- Delete rule ---
  observeEvent(input$rule_delete_btn, {
    id <- input$rule_delete_btn
    showModal(modalDialog(
      title = "Delete Rule",
      p("Delete this rule? This action is logged."),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("rule_delete_confirm", "Delete", class = "ksl-ds-btn ksl-ds-btn-danger")
      )
    ))
    updateTextInput(session, "rule_delete_confirm_id", value = id)
  })

  observeEvent(input$rule_delete_confirm, {
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    ksl_rule_delete(input$rule_delete_confirm_id, con, actor = session_role())
    ksl_auth_audit_log("RULE_DELETED", actor = session_role(), reason = input$rule_delete_confirm_id)
    removeModal()
    rules_trigger(rules_trigger() + 1)
    showNotification("Rule deleted", type = "message", duration = 3)
  })

  # --- Save rule ---
  observeEvent(input$rule_save, {
    rule <- collect_rule_from_input(input)
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)

    # Validation
    if (!nzchar(rule$name)) {
      showNotification("Rule name is required", type = "error", duration = 5)
      return()
    }
    if (!nzchar(rule$metric)) {
      showNotification("Metric is required", type = "error", duration = 5)
      return()
    }
    if (!nzchar(rule$threshold) && !rule$operator %in% c("becomes_unavailable", "remains_unavailable", "recovers")) {
      showNotification("Threshold is required for this operator", type = "error", duration = 5)
      return()
    }

    if (nzchar(rule$rule_id)) {
      ksl_auth_audit_log("RULE_UPDATED", actor = session_role(), reason = rule$rule_id)
    } else {
      ksl_auth_audit_log("RULE_CREATED", actor = session_role(), reason = rule$name)
    }

    saved <- ksl_rule_save(rule, con, actor = session_role())
    removeModal()
    rule_editing(NULL)
    rules_trigger(rules_trigger() + 1)
    showNotification(paste0("Rule saved: ", saved$name), type = "message", duration = 3)
  })

  # --- Test rule ---
  observeEvent(input$rule_test_btn, {
    id <- input$rule_test_btn
    rule_testing(id)
    showModal(ksl_rule_test_modal())
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- ksl_rule_get(id, con)
    if (!is.null(rule)) {
      result <- ksl_rule_test(id, con)
      output$rule_test_subject <- renderText({ result$subject })
      output$rule_test_body <- renderText({ result$body })
      updateTextInput(session, "rule_test_id", value = id)
    }
  })

  # Actually the test already sends in ksl_rule_test. This just confirms.
  observeEvent(input$rule_test_send, {
    id <- input$rule_test_id
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    result <- ksl_rule_test(id, con)
    if (nzchar(result$msg_id)) {
      showNotification(paste0("Test email queued to ", result$recipient), type = "message", duration = 4)
    } else {
      showNotification("Test email failed to queue", type = "error", duration = 5)
    }
    removeModal()
    rule_testing(NULL)
  })

  # --- Import rule ---
  observeEvent(input$rule_import, {
    showModal(ksl_rule_import_modal())
  })

  observeEvent(input$rule_import_save, {
    text <- ""
    if (!is.null(input$rule_import_file)) {
      tryCatch({
        text <- rawToChar(readBin(input$rule_import_file$datapath, raw(), n = 1024 * 1024))
      }, error = function(e) showNotification("Could not read file", type = "error", duration = 5))
    } else if (nzchar(as.character(input$rule_import_json))) {
      text <- as.character(input$rule_import_json)
    }
    if (!nzchar(text)) {
      showNotification("No rule JSON provided", type = "error", duration = 5)
      return()
    }
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    tryCatch({
      rule <- ksl_rule_from_json(text, con, actor = session_role())
      ksl_auth_audit_log("RULE_IMPORTED", actor = session_role(), reason = rule$rule_id)
      removeModal()
      rules_trigger(rules_trigger() + 1)
      showNotification(paste0("Rule imported: ", rule$name), type = "message", duration = 3)
    }, error = function(e) {
      showNotification(paste("Import failed:", conditionMessage(e)), type = "error", duration = 5)
    })
  })

  # --- Export all rules ---
  output$rule_export_all <- downloadHandler(
    filename = function() paste0("cops-rules-", format(Sys.time(), "%Y%m%d_%H%M%S"), ".json"),
    content = function(file) {
      con <- ksl_notify_db()
      on.exit(DBI::dbDisconnect(con), add = TRUE)
      rules <- ksl_rules_list(con)
      export <- lapply(rules$rule_id, function(id) ksl_rule_export(id, con))
      jsonlite::write_json(export, file, pretty = TRUE, auto_unbox = TRUE, null = "null")
    }
  )

  # --- Update rule evaluation when snapshot changes ---
  observe({
    data <- view_data()
    if (is.null(data) || !ksl_notify_enabled()) return()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    ksl_rules_evaluate(data, con)
  })

  invisible(NULL)
}

# Helper: update editor inputs from rule object
update_rule_editor_inputs <- function(session, rule) {
  updateTextInput(session, "rule_name", value = ksl_or_dash(rule$name, ""))
  updateTextAreaInput(session, "rule_description", value = ksl_or_dash(rule$description, ""))
  updateCheckboxInput(session, "rule_enabled", value = isTRUE(as.integer(rule$enabled) == 1))
  updateSelectInput(session, "rule_metric", selected = ksl_or_dash(rule$metric, "cpu_temp_max_c"))
  updateSelectInput(session, "rule_operator", selected = ksl_or_dash(rule$operator, ">="))
  updateTextInput(session, "rule_threshold", value = ksl_or_dash(rule$threshold, ""))
  updateTextInput(session, "rule_threshold2", value = ksl_or_dash(rule$threshold2, ""))

  dur <- as.integer(rule$duration %||% 0)
  if (dur %in% c(0, 30, 60, 300, 600, 900, 1800, 3600)) {
    updateSelectInput(session, "rule_duration", selected = as.character(dur))
  } else {
    updateSelectInput(session, "rule_duration", selected = "custom")
    updateNumericInput(session, "rule_duration_custom", value = dur)
  }

  updateSelectInput(session, "rule_scope_type", selected = ksl_or_dash(rule$scope_type, "all"))
  updateTextInput(session, "rule_scope_value", value = ksl_or_dash(rule$scope_value, ""))
  updateSelectInput(session, "rule_severity", selected = ksl_or_dash(rule$severity, "CRITICAL"))
  updateSelectInput(session, "rule_recipient_group", selected = ksl_or_dash(rule$recipient_group, "hardware"))
  updateTextInput(session, "rule_subject", value = ksl_or_dash(rule$subject_template, ""))
  updateTextAreaInput(session, "rule_body", value = ksl_or_dash(rule$body_template, ""))
  updateCheckboxInput(session, "rule_recovery_enabled", value = isTRUE(as.integer(rule$recovery_enabled) == 1))
  updateSelectInput(session, "rule_recovery_operator", selected = ksl_or_dash(rule$recovery_operator, "<="))
  updateTextInput(session, "rule_recovery_threshold", value = ksl_or_dash(rule$recovery_threshold, ""))
  updateTextInput(session, "rule_recovery_subject", value = ksl_or_dash(rule$recovery_subject_template, ""))
  updateTextAreaInput(session, "rule_recovery_body", value = ksl_or_dash(rule$recovery_body_template, ""))

  cd <- as.integer(rule$cooldown_seconds %||% 0)
  if (cd %in% c(0, 300, 900, 1800, 3600, 14400, 43200, 86400)) {
    updateSelectInput(session, "rule_cooldown", selected = as.character(cd))
  } else {
    updateSelectInput(session, "rule_cooldown", selected = "custom")
    updateNumericInput(session, "rule_cooldown_custom", value = cd)
  }

  updateTextInput(session, "rule_id_edit", value = ksl_or_dash(rule$rule_id, ""))
}

# Helper: collect rule object from editor inputs
collect_rule_from_input <- function(input) {
  duration <- if (identical(input$rule_duration, "custom")) {
    as.character(input$rule_duration_custom)
  } else {
    input$rule_duration
  }
  cooldown <- if (identical(input$rule_cooldown, "custom")) {
    as.character(input$rule_cooldown_custom)
  } else {
    input$rule_cooldown
  }

  list(
    rule_id = ksl_or_dash(input$rule_id_edit, ""),
    name = input$rule_name,
    description = input$rule_description,
    enabled = input$rule_enabled,
    metric = input$rule_metric,
    operator = input$rule_operator,
    threshold = input$rule_threshold,
    threshold2 = input$rule_threshold2,
    duration = duration,
    scope_type = input$rule_scope_type,
    scope_value = input$rule_scope_value,
    severity = input$rule_severity,
    recipient_group = input$rule_recipient_group,
    subject_template = input$rule_subject,
    body_template = input$rule_body,
    recovery_enabled = input$rule_recovery_enabled,
    recovery_operator = input$rule_recovery_operator,
    recovery_threshold = input$rule_recovery_threshold,
    recovery_subject_template = input$rule_recovery_subject,
    recovery_body_template = input$rule_recovery_body,
    cooldown_seconds = cooldown
  )
}

# R/rule_server.R — Server logic for the Rule-Based Notification Creator

ksl_rule_server <- function(input, output, session, rules_trigger, view_data, session_role) {

  rule_editing <- reactiveVal(NULL)
  rule_testing <- reactiveVal(NULL)
  rule_test_result <- reactiveVal(NULL)
  selected_rule_id <- reactiveVal(NULL)

  # --- Helper: format rule statuses ---
  ksl_rule_condition_status <- function(state, events) {
    if (is.null(state) || !nzchar(as.character(state$triggered_at))) {
      return("Healthy")
    }
    if (nrow(events) > 0 && any(events$status == "OPEN")) {
      return("Triggered")
    }
    if (nrow(events) > 0 && any(events$status == "RECOVERED")) {
      return("Recovered")
    }
    "Triggered"
  }

  ksl_rule_email_status <- function(outbox) {
    if (nrow(outbox) == 0) return("Not Required")
    latest <- outbox$status[1]
    if (latest %in% c("PENDING", "RETRY")) return("Queued/Sending")
    if (latest == "SENT") return("Sent")
    if (latest == "SUPPRESSED") return("Suppressed")
    if (latest == "FAILED") return("Failed")
    latest
  }

  # --- Rule table with statuses ---
  output$rule_table <- DT::renderDT({
    rules_trigger()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rules <- ksl_rules_list(con)
    if (nrow(rules) == 0) return(DT::datatable(data.frame(
      Rule = character(0), Scope = character(0), Condition = character(0),
      Type = character(0), Enabled = character(0), ConditionStatus = character(0),
      EmailStatus = character(0), `Last Triggered` = character(0),
      rule_id = character(0)
    ), rownames = FALSE, selection = "single", options = list(dom = "tip", pageLength = 10)))

    df <- data.frame(
      Rule = rules$name,
      Scope = paste0(rules$scope_type, ifelse(nzchar(rules$scope_value), paste0(": ", rules$scope_value), "")),
      Condition = paste0(rules$metric, " ", rules$operator, " ", rules$threshold),
      Type = rules$severity,
      Enabled = ifelse(rules$enabled == 1, "Yes", "No"),
      ConditionStatus = character(nrow(rules)),
      EmailStatus = character(nrow(rules)),
      `Last Triggered` = ksl_or_dash(rules$last_triggered, "Never"),
      rule_id = rules$rule_id,
      stringsAsFactors = FALSE,
      check.names = FALSE
    )

    for (i in seq_len(nrow(rules))) {
      id <- rules$rule_id[i]
      state <- ksl_rule_get_state(id, "_any", con)  # no aggregate state yet, so show latest
      # Aggregate open/recovered events for this rule.
      events <- DBI::dbGetQuery(con,
        "SELECT status, current_value FROM notification_rule_events WHERE rule_id = ? AND test_mode = 0 ORDER BY triggered_at DESC LIMIT 10",
        params = list(id))
      out <- DBI::dbGetQuery(con,
        "SELECT status FROM outbox WHERE template = 'rule_alert' AND event_id LIKE 'EVR%' ORDER BY created_at DESC LIMIT 1",
        params = list())
      df$ConditionStatus[i] <- ksl_rule_condition_status(NULL, events)
      df$EmailStatus[i] <- ksl_rule_email_status(out)
    }

    DT::datatable(df, rownames = FALSE, selection = "single", escape = FALSE,
                  options = list(dom = "tip", pageLength = 10, scrollX = TRUE,
                                 columnDefs = list(
                                   list(targets = 8, visible = FALSE),
                                   list(targets = 0, title = "Rule")
                                 )))
  })

  # --- Metric Explorer ---
  output$metric_explorer_table <- DT::renderDT({
    rules_trigger()
    data <- view_data()
    if (is.null(data) || is.null(data$nodes)) return(NULL)
    reg <- ksl_metric_registry(data)
    search <- tolower(ksl_or_dash(input$metric_explorer_search, ""))
    if (nzchar(search)) {
      reg <- reg[grepl(search, tolower(paste(reg$metric_id, reg$display_name, reg$category, reg$component, sep = " "))), ]
    }
    DT::datatable(reg[, c("metric_id", "display_name", "category", "source", "component", "value", "unit", "hostname")],
                  rownames = FALSE, options = list(dom = "tip", pageLength = 15, scrollX = TRUE))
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

  # --- Row selection drives detail panel ---
  observeEvent(input$rule_table_rows_selected, {
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rules <- ksl_rules_list(con)
    idx <- input$rule_table_rows_selected
    if (is.null(idx) || length(idx) == 0 || idx > nrow(rules)) {
      selected_rule_id(NULL)
      return()
    }
    selected_rule_id(rules$rule_id[idx])
  })

  # --- Detail panel ---
  output$rule_detail_panel <- renderUI({
    rules_trigger()
    id <- selected_rule_id()
    if (is.null(id)) return(ksl_rule_detail_ui(NULL, NULL, data.frame(), data.frame()))

    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- ksl_rule_get(id, con)
    if (is.null(rule)) return(ksl_rule_detail_ui(NULL, NULL, data.frame(), data.frame()))

    events <- DBI::dbGetQuery(con,
      "SELECT event_id, hostname, status, current_value, triggered_at, resolved_at
       FROM notification_rule_events WHERE rule_id = ? AND test_mode = 0 ORDER BY triggered_at DESC LIMIT 5",
      params = list(id))
    outbox <- DBI::dbGetQuery(con,
      "SELECT message_id, recipient, subject, status, transport, attempt_count, sent_at, error_summary
       FROM outbox WHERE template IN ('rule_alert','rule_test') AND event_id IN (
         SELECT event_id FROM notification_rule_events WHERE rule_id = ?
       ) ORDER BY created_at DESC LIMIT 5",
      params = list(id))
    state <- ksl_rule_get_state(id, ksl_or_dash(events$hostname[1], "_any"), con)
    ksl_rule_detail_ui(rule, state, events, outbox)
  })

  output$rule_test_result <- renderText({
    res <- rule_test_result()
    if (is.null(res)) return("Click Test Rule to see delivery result.")
    paste0(
      "Status: ", res$status, "\n",
      "Message ID: ", res$msg_id, "\n",
      "Recipient: ", res$recipient, "\n",
      "Transport: ", res$transport, "\n",
      if (nzchar(res$error)) paste0("Error: ", res$error, "\n") else "",
      "Subject: ", res$subject
    )
  })

  output$rule_test_result_modal <- renderText({
    res <- rule_test_result()
    if (is.null(res)) return("No test result yet.")
    paste0(
      "Status: ", res$status, "\n",
      "Message ID: ", res$msg_id, "\n",
      "Recipient: ", res$recipient, "\n",
      "Transport: ", res$transport, "\n",
      if (nzchar(res$error)) paste0("Error: ", res$error, "\n") else "",
      "Event ID: ", res$event_id, "\n",
      "Subject: ", res$subject
    )
  })

  # --- Create rule ---
  observeEvent(input$rule_create, {
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule_editing(ksl_rule_default("New Rule"))
    showModal(ksl_rule_editor_modal())
    data <- view_data()
    update_rule_editor_inputs(session, rule_editing(), data)
  })

  # --- Edit rule ---
  observeEvent(input$rule_edit, {
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- ksl_rule_get(id, con)
    if (!is.null(rule)) {
      rule_editing(rule)
      showModal(ksl_rule_editor_modal())
      data <- view_data()
      update_rule_editor_inputs(session, rule, data)
    }
  })

  # --- Toggle enable/disable ---
  observeEvent(input$rule_toggle, {
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- ksl_rule_get(id, con)
    if (is.null(rule)) return()
    new_enabled <- as.integer(!isTRUE(as.integer(rule$enabled) == 1))
    DBI::dbExecute(con,
      "UPDATE notification_rules SET enabled = ?, updated_at = ?, updated_by = ? WHERE rule_id = ?",
      params = list(new_enabled, format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"), session_role(), id))
    ksl_auth_audit_log(if(new_enabled == 1) "RULE_ENABLED" else "RULE_DISABLED",
                       actor = session_role(), reason = id)
    rules_trigger(rules_trigger() + 1)
    showNotification(paste0("Rule ", if(new_enabled == 1) "enabled" else "disabled"), type = "message", duration = 3)
  })

  # --- Duplicate rule ---
  observeEvent(input$rule_duplicate, {
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    dup <- ksl_rule_duplicate(id, con, session_role())
    ksl_auth_audit_log("RULE_DUPLICATED", actor = session_role(), reason = id,
                       result = dup$rule_id)
    rules_trigger(rules_trigger() + 1)
    showNotification(paste0("Rule duplicated: ", dup$name), type = "message", duration = 3)
  })

  # --- Delete rule ---
  observeEvent(input$rule_delete, {
    id <- selected_rule_id()
    if (is.null(id)) return()
    showModal(modalDialog(
      title = "Delete Rule",
      p("Delete this rule? Historical events and delivery records will be preserved."),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("rule_delete_confirm", "Delete Rule", class = "ksl-ds-btn ksl-ds-btn-danger")
      )
    ))
  })

  observeEvent(input$rule_delete_confirm, {
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    ksl_rule_delete(id, con, actor = session_role())
    ksl_auth_audit_log("RULE_DELETED", actor = session_role(), reason = id)
    selected_rule_id(NULL)
    removeModal()
    rules_trigger(rules_trigger() + 1)
    showNotification("Rule deleted. Events and delivery history preserved.", type = "message", duration = 3)
  })

  # --- Test rule ---
  observeEvent(input$rule_test, {
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    res <- tryCatch(ksl_rule_test(id, con), error = function(e) {
      list(status = "ERROR", error = conditionMessage(e), subject = "", recipient = "")
    })
    rule_test_result(res)
    rule_testing(id)
    showModal(ksl_rule_test_modal())
    rules_trigger(rules_trigger() + 1)
  })

  # --- Save rule ---
  observeEvent(input$rule_save, {
    rule <- collect_rule_from_input(input)
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)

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

    recipients <- ksl_rule_recipients(rule)
    if (length(recipients) == 0 || all(!nzchar(recipients))) {
      showNotification("No valid recipients configured for this group. Delivery will fail.", type = "warning", duration = 5)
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

# Helper: update editor inputs from rule object, populating metric list from current snapshot.
update_rule_editor_inputs <- function(session, rule, data = NULL) {
  metrics <- KSL_RULE_METRICS
  if (!is.null(data) && !is.null(data$nodes)) {
    metrics <- ksl_metric_registry(data)
  }
  choices <- ksl_rule_metric_choices(metrics)
  updateSelectInput(session, "rule_metric", choices = choices, selected = ksl_or_dash(rule$metric, ""))

  updateTextInput(session, "rule_name", value = ksl_or_dash(rule$name, ""))
  updateTextAreaInput(session, "rule_description", value = ksl_or_dash(rule$description, ""))
  updateCheckboxInput(session, "rule_enabled", value = isTRUE(as.integer(rule$enabled) == 1))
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

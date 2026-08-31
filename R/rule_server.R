# R/rule_server.R — Server logic for the Rule-Based Notification Creator

cops_rule_server <- function(input, output, session, rules_trigger, view_data,
                             session_role, authenticated, session_user,
                             session_token = NULL) {

  rule_editing <- reactiveVal(NULL)
  rule_testing <- reactiveVal(NULL)
  rule_trigger_result <- reactiveVal(NULL)
  selected_rule_id <- reactiveVal(NULL)
  rule_save_last <- reactiveVal(Sys.time() - 1)

  actor <- function() cops_or_dash(session_user(), "")
  authorized <- function(capability) {
    if (!isTRUE(authenticated()) || !nzchar(actor())) return(FALSE)
    tok <- if (is.function(session_token)) session_token() else session_token
    if (!is.null(tok) && is.null(tryCatch(cops_session_validate(tok, touch = FALSE),
                                          error = function(e) NULL))) return(FALSE)
    isTRUE(tryCatch(cops_is_authorized(actor(), capability), error = function(e) FALSE))
  }
  guard <- function(capability) {
    cops_guard_capability(authenticated, session_user, capability, session,
                          session_token)
  }

  # --- Helper: show a modal, first removing any existing modal. ---
  show_rule_modal <- function(modal) {
    removeModal(session = session)
    showModal(modal, session = session)
  }

  # --- Rule table with statuses ---
  output$rule_table <- DT::renderDT({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "rules"),
        identical(input$rule_section, "rule_catalog"))
    rules_trigger()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rules <- cops_rules_list(con)
    if (nrow(rules) == 0) return(DT::datatable(data.frame(
      Rule = character(0), Scope = character(0), Condition = character(0),
      Type = character(0), Enabled = character(0), Health = character(0), Coverage = character(0), ConditionStatus = character(0),
      EmailStatus = character(0), `Last Triggered` = character(0),
      rule_id = character(0)
    ), rownames = FALSE, selection = "single", options = list(dom = "tip", pageLength = 10)))

    df <- data.frame(
      Rule = rules$name,
      Scope = paste0(rules$scope_type, ifelse(nzchar(rules$scope_value), paste0(": ", rules$scope_value), "")),
      Condition = paste0(rules$metric, " ", rules$operator, " ", rules$threshold),
      Type = rules$severity,
      Enabled = ifelse(rules$enabled == 1, "Yes", "No"),
      Health = ifelse(is.na(rules$evaluation_status) | !nzchar(rules$evaluation_status),
                      "NEVER", rules$evaluation_status),
      Coverage = paste0(as.integer(rules$metric_count), " / ", as.integer(rules$scope_count)),
      ConditionStatus = character(nrow(rules)),
      EmailStatus = character(nrow(rules)),
      `Last Triggered` = ifelse(is.na(rules$last_triggered) | !nzchar(rules$last_triggered),
                                "Never", rules$last_triggered),
      rule_id = rules$rule_id,
      stringsAsFactors = FALSE,
      check.names = FALSE
    )

    statuses <- cops_rules_status_bulk(rules$rule_id, con)
    for (i in seq_len(nrow(rules))) {
      id <- rules$rule_id[i]
      s <- statuses[statuses$rule_id == id, , drop = FALSE]
      if (nrow(s) > 0) {
        df$ConditionStatus[i] <- s$cond_status[1]
        df$EmailStatus[i] <- s$email_status[1]
      }
    }

    DT::datatable(df, rownames = FALSE, selection = "single", escape = FALSE,
                  options = list(dom = "tip", pageLength = 10, scrollX = TRUE,
                                 columnDefs = list(
                                   list(targets = 10, visible = FALSE),
                                   list(targets = 0, title = "Rule")
                                 )))
  }, server = FALSE)

  # --- Metric Explorer ---
  output$metric_explorer_table <- DT::renderDT({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "metrics"))
    rules_trigger()
    data <- view_data()
    if (is.null(data) || is.null(data$nodes)) return(NULL)
    reg <- cops_metric_registry_df(data)
    search <- tolower(cops_or_dash(input$metric_explorer_search, ""))
    if (nzchar(search)) {
      reg <- reg[grepl(search, tolower(paste(reg$metric_id, reg$display_name, reg$category, reg$component, sep = " "))), ]
    }
    DT::datatable(reg[, c("metric_id", "display_name", "category", "source", "component", "value", "unit", "hostname")],
                  rownames = FALSE, options = list(dom = "tip", pageLength = 15, scrollX = TRUE))
  })

  # --- Rule editor modal title ---
  output$rule_editor_title <- renderUI({
    req(authorized("notifications:manage"))
    r <- rule_editing()
    if (is.null(r)) return(NULL)
    if (nzchar(cops_or_dash(r$rule_id, ""))) {
      h4(paste("Edit Rule:", r$name))
    } else {
      h4("Create Rule")
    }
  })

  output$rule_metric_health <- renderUI({
    req(authorized("notifications:manage"))
    rule <- rule_editing()
    data <- view_data()
    if (is.null(rule) || is.null(data) || is.null(data$nodes)) {
      return(div(class = "cops-muted", "Metric coverage is unavailable until a snapshot is loaded."))
    }
    rule$metric <- cops_or_dash(input$rule_metric, rule$metric)
    rule$scope_type <- cops_or_dash(input$rule_scope_type, rule$scope_type)
    rule$scope_value <- cops_or_dash(input$rule_scope_value, rule$scope_value)
    base_metric <- !is.null(cops_rule_metric_def(rule$metric, COPS_RULE_METRICS))
    registry <- if (base_metric) COPS_RULE_METRICS else cops_metric_registry(data)
    health <- cops_rule_metric_health(rule, data, registry)
    cls <- if (isTRUE(health$valid)) "cops-rule-metric-health" else "cops-rule-metric-health-warn"
    div(class = cls,
      strong(paste0("Metric coverage: ", health$metric_count, " / ", health$scope_count, " nodes")),
      span(paste0(" — ", health$detail)))
  })

  # --- Suggested rule name based on condition/scope. ---
  rule_auto_name <- reactive({
    r <- rule_editing()
    if (is.null(r)) return("")
    metric <- cops_or_dash(input$rule_metric, r$metric)
    operator <- cops_or_dash(input$rule_operator, r$operator)
    threshold <- cops_or_dash(input$rule_threshold, r$threshold)
    threshold2 <- cops_or_dash(input$rule_threshold2, r$threshold2)
    scope_type <- cops_or_dash(input$rule_scope_type, r$scope_type)
    scope_value <- cops_or_dash(input$rule_scope_value, r$scope_value)
    cops_rule_suggested_name(list(
      metric = metric, operator = operator, threshold = threshold,
      threshold2 = threshold2, scope_type = scope_type, scope_value = scope_value
    ))
  })

  output$rule_name_preview <- renderUI({
    req(authorized("notifications:manage"))
    name <- rule_auto_name()
    div(class = "cops-rule-name-preview", cops_or_dash(name, "Select a metric and condition"))
  })

  rule_auto_description <- reactive({
    r <- rule_editing()
    if (is.null(r)) return("")
    metric <- cops_or_dash(input$rule_metric, r$metric)
    operator <- cops_or_dash(input$rule_operator, r$operator)
    threshold <- cops_or_dash(input$rule_threshold, r$threshold)
    threshold2 <- cops_or_dash(input$rule_threshold2, r$threshold2)
    scope_type <- cops_or_dash(input$rule_scope_type, r$scope_type)
    scope_value <- cops_or_dash(input$rule_scope_value, r$scope_value)
    duration <- suppressWarnings(as.integer(cops_or_dash(input$rule_duration, r$duration)))
    if (is.na(duration)) duration <- 0L
    batch_window <- if (identical(input$rule_batch_window, "custom")) {
      as.character(cops_or_dash(input$rule_batch_window_custom, r$batch_window_seconds))
    } else {
      cops_or_dash(input$rule_batch_window, r$batch_window_seconds)
    }
    batch <- suppressWarnings(as.integer(cops_or_dash(batch_window, 300)))
    if (is.na(batch) || batch <= 0) batch <- 300L
    cops_rule_suggested_description(list(
      metric = metric, operator = operator, threshold = threshold,
      threshold2 = threshold2, scope_type = scope_type, scope_value = scope_value,
      duration = duration, batch_window_seconds = batch,
      severity = cops_or_dash(input$rule_severity, r$severity),
      recipient_group = cops_or_dash(input$rule_recipient_group, r$recipient_group)
    ))
  })

  output$rule_description_preview <- renderUI({
    req(authorized("notifications:manage"))
    desc <- rule_auto_description()
    div(class = "cops-rule-description-preview", cops_or_dash(desc, "Select a metric and condition"))
  })

  observeEvent(input$rule_metric, {
    if (!guard("notifications:manage")) return()
    metric <- cops_or_dash(input$rule_metric, "")
    choices <- cops_rule_operator_choices(metric)
    current <- cops_or_dash(input$rule_operator, "")
    values <- unname(choices)
    selected <- if (current %in% values) current else if (
      !is.null(cops_rule_metric_def(metric, COPS_RULE_METRICS)) &&
      identical(cops_rule_metric_def(metric, COPS_RULE_METRICS)$data_type, "state")
    ) "equals" else ">="
    updateSelectInput(session, "rule_operator", choices = choices, selected = selected)
  }, ignoreInit = TRUE)

  # --- Row selection drives detail panel ---
  observeEvent(input$rule_table_rows_selected, {
    if (!guard("notifications:view")) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rules <- cops_rules_list(con)
    idx <- input$rule_table_rows_selected
    if (is.null(idx) || length(idx) == 0 || idx > nrow(rules)) {
      selected_rule_id(NULL)
      return()
    }
    selected_rule_id(rules$rule_id[idx])
  })

  # --- Detail panel ---
  output$rule_detail_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "rules"),
        identical(input$rule_section, "rule_catalog"))
    rules_trigger()
    id <- selected_rule_id()
    if (is.null(id)) return(cops_rule_detail_ui(NULL, "—", "—", data.frame(), data.frame()))

    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- cops_rule_get(id, con)
    if (is.null(rule)) return(cops_rule_detail_ui(NULL, "—", "—", data.frame(), data.frame()))

    events <- DBI::dbGetQuery(con,
      "SELECT event_id, status, current_value, triggered_at, resolved_at,
              occurrence_count, metadata
       FROM notification_rule_events WHERE rule_id = ? AND test_mode = 0 ORDER BY triggered_at DESC LIMIT 5",
      params = list(id))
    outbox <- DBI::dbGetQuery(con,
      "SELECT message_id, recipient, subject, status, transport, attempt_count,
              created_at, sent_at, error_summary
       FROM outbox WHERE template IN ('rule_alert','rule_test','rule_recovery') AND event_id IN (
         SELECT event_id FROM notification_rule_events WHERE rule_id = ?
       ) ORDER BY created_at DESC LIMIT 5",
      params = list(id))
    status <- cops_rule_status(id, con)
    cops_rule_detail_ui(rule, status$cond_status, status$email_status, events, outbox)
  })

  outputOptions(output, "rule_table", suspendWhenHidden = TRUE)
  outputOptions(output, "rule_detail_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "metric_explorer_table", suspendWhenHidden = TRUE)

  output$rule_trigger_result <- renderText({
    req(authorized("notifications:test"))
    res <- rule_trigger_result()
    if (is.null(res)) return("Click Trigger Rule to see delivery result.")
    paste0(
      "Status: ", res$status, "\n",
      "Message ID: ", res$msg_id, "\n",
      "Recipient: ", res$recipient, "\n",
      "Transport: ", res$transport, "\n",
      if (nzchar(res$error)) paste0("Error: ", res$error, "\n") else "",
      "Subject: ", res$subject
    )
  })

  output$rule_trigger_result_modal <- renderText({
    req(authorized("notifications:test"))
    res <- rule_trigger_result()
    if (is.null(res)) return("No trigger result yet.")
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
    if (!guard("notifications:manage")) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    r <- cops_rule_default("New Rule")
    rule_editing(r)
    show_rule_modal(cops_rule_editor_modal())
    data <- view_data()
    update_rule_editor_inputs(session, rule_editing(), data)
  })

  # --- Edit rule ---
  observeEvent(input$rule_edit, {
    if (!guard("notifications:manage")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- cops_rule_get(id, con)
    if (!is.null(rule)) {
      rule$name <- cops_rule_suggested_name(rule)
      rule_editing(rule)
      show_rule_modal(cops_rule_editor_modal())
      data <- view_data()
      update_rule_editor_inputs(session, rule, data)
    }
  })

  # --- Toggle enable/disable ---
  observeEvent(input$rule_toggle, {
    if (!guard("notifications:manage")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- cops_rule_get(id, con)
    if (is.null(rule)) return()
    new_enabled <- as.integer(!isTRUE(as.integer(rule$enabled) == 1))
    if (new_enabled == 1L) {
      rule$enabled <- TRUE
      validation <- cops_rule_validate(rule, con)
      if (!isTRUE(validation)) {
        showNotification(paste("Rule cannot be enabled:", validation), type = "error", duration = 8)
        return()
      }
    } else {
      cops_rule_cleanup(id, con)
    }
    DBI::dbExecute(con,
      "UPDATE notification_rules SET enabled = ?, updated_at = ?, updated_by = ? WHERE rule_id = ?",
      params = list(new_enabled, format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"), actor(), id))
    cops_auth_audit_log(if(new_enabled == 1) "RULE_ENABLED" else "RULE_DISABLED",
                       actor = actor(), reason = id)
    rules_trigger(rules_trigger() + 1)
    showNotification(paste0("Rule ", if(new_enabled == 1) "enabled" else "disabled"), type = "message", duration = 3)
  })

  # --- Duplicate rule ---
  observeEvent(input$rule_duplicate, {
    if (!guard("notifications:manage")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    dup <- cops_rule_duplicate(id, con, actor())
    cops_auth_audit_log("RULE_DUPLICATED", actor = actor(), reason = id,
                       result = dup$rule_id)
    rules_trigger(rules_trigger() + 1)
    showNotification(paste0("Rule duplicated: ", dup$name), type = "message", duration = 3)
  })

  # --- Delete rule ---
  observeEvent(input$rule_delete, {
    if (!guard("notifications:manage")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    show_rule_modal(modalDialog(
      title = "Delete Rule",
      p("Delete this rule? Historical events and delivery records will be preserved."),
      footer = tagList(
        modalButton("Cancel"),
        actionButton("rule_delete_confirm", "Delete Rule", class = "cops-ds-btn cops-ds-btn-danger")
      )
    ))
  })

  observeEvent(input$rule_delete_confirm, {
    if (!guard("notifications:manage")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    cops_rule_delete(id, con, actor = actor())
    cops_auth_audit_log("RULE_DELETED", actor = actor(), reason = id)
    selected_rule_id(NULL)
    removeModal()
    rules_trigger(rules_trigger() + 1)
    showNotification("Rule deleted. Events and delivery history preserved.", type = "message", duration = 3)
  })

  # --- Trigger rule ---
  observeEvent(input$rule_trigger, {
    if (!guard("notifications:test")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    res <- tryCatch(cops_rule_trigger(id, con), error = function(e) {
      list(status = "ERROR", error = conditionMessage(e), subject = "", recipient = "")
    })
    rule_trigger_result(res)
    rule_testing(id)
    show_rule_modal(cops_rule_trigger_modal())
    rules_trigger(rules_trigger() + 1)
  })

  # --- Save rule (debounced to ignore rapid double-clicks) ---
  observeEvent(input$rule_save, {
    if (!guard("notifications:manage")) return()
    if (as.numeric(difftime(Sys.time(), rule_save_last(), units = "secs")) < 1) return()
    rule_save_last(Sys.time())
    rule <- collect_rule_from_input(input)
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)

    v <- cops_rule_validate(rule, con)
    if (!isTRUE(v)) {
      showNotification(paste("Rule validation failed:", v), type = "error", duration = 7)
      return()
    }

    recipients_check <- cops_rule_recipients(rule, validate = TRUE)
    recipients <- recipients_check$recipients
    if (length(recipients_check$invalid) > 0) {
      showNotification(paste0("Invalid recipient address(es): ", paste(recipients_check$invalid, collapse = ", ")),
                       type = "warning", duration = 7)
    }
    if (length(recipients) == 0 || all(!nzchar(recipients))) {
      showNotification("No valid recipients configured for this group. Delivery will fail.", type = "warning", duration = 5)
    }

    if (nzchar(rule$rule_id)) {
      cops_auth_audit_log("RULE_UPDATED", actor = actor(), reason = rule$rule_id)
    } else {
      cops_auth_audit_log("RULE_CREATED", actor = actor(), reason = rule$name)
    }

    saved <- cops_rule_save(rule, con, actor = actor())
    removeModal()
    rule_editing(NULL)
    rules_trigger(rules_trigger() + 1)
    showNotification(paste0("Rule saved: ", saved$name), type = "message", duration = 3)
  })

  # --- Import rule ---
  observeEvent(input$rule_import, {
    if (!guard("notifications:manage")) return()
    show_rule_modal(cops_rule_import_modal())
  })

  observeEvent(input$rule_import_save, {
    if (!guard("notifications:manage")) return()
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
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    tryCatch({
      rule <- cops_rule_from_json(text, con, actor = actor())
      cops_auth_audit_log("RULE_IMPORTED", actor = actor(), reason = rule$rule_id)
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
      if (!authorized("notifications:view")) stop("Not authorized")
      con <- cops_notify_db()
      on.exit(DBI::dbDisconnect(con), add = TRUE)
      rules <- cops_rules_list(con)
      export <- lapply(rules$rule_id, function(id) cops_rule_export(id, con))
      jsonlite::write_json(export, file, pretty = TRUE, auto_unbox = TRUE, null = "null")
    }
  )

  # Automatic evaluation is owned by the single system notification worker.
  # Evaluating here once per browser session caused duplicate/recovery floods,
  # SQLite lock errors, and meant rules stopped when nobody had the UI open.
  # A development-only escape hatch is retained for installations without
  # systemd; production must use bin/cops-notify process on a one-minute timer.
  if (identical(Sys.getenv("COPS_RULE_EVAL_IN_SHINY", "0"), "1")) {
    rule_eval_timer <- reactiveTimer(60000, session)
    observe({
      rule_eval_timer()
      data <- view_data()
      if (is.null(data) || !cops_notify_enabled()) return()
      con <- cops_notify_db()
      on.exit(DBI::dbDisconnect(con), add = TRUE)
      cops_rules_evaluate(data, con)
    })
  }

  invisible(NULL)
}

# Helper: update editor inputs from a rule object. The editor uses the small,
# static overview catalog; the full dynamic registry is intentionally not built
# while opening a modal.
update_rule_editor_inputs <- function(session, rule, data = NULL) {
  selected <- cops_or_dash(rule$metric, "")
  choices <- cops_rule_overview_metric_choices(selected)
  updateSelectInput(session, "rule_metric", choices = choices, selected = selected)

  updateCheckboxInput(session, "rule_enabled", value = isTRUE(as.integer(rule$enabled) == 1))
  operator <- cops_or_dash(rule$operator, ">=")
  operator_choices <- cops_rule_operator_choices(selected)
  if (!(operator %in% unname(operator_choices))) operator <- unname(operator_choices)[1]
  updateSelectInput(session, "rule_operator", choices = operator_choices, selected = operator)
  updateTextInput(session, "rule_threshold", value = cops_or_dash(rule$threshold, ""))
  updateTextInput(session, "rule_threshold2", value = cops_or_dash(rule$threshold2, ""))

  dur <- as.integer(rule$duration %||% 0)
  if (dur %in% c(0, 30, 60, 300, 600, 900, 1800, 3600)) {
    updateSelectInput(session, "rule_duration", selected = as.character(dur))
  } else {
    updateSelectInput(session, "rule_duration", selected = "custom")
    updateNumericInput(session, "rule_duration_custom", value = dur)
  }

  batch <- as.integer(rule$batch_window_seconds %||% 300)
  if (batch %in% c(60, 300, 600, 900, 1800, 3600)) {
    updateSelectInput(session, "rule_batch_window", selected = as.character(batch))
  } else {
    updateSelectInput(session, "rule_batch_window", selected = "custom")
    updateNumericInput(session, "rule_batch_window_custom", value = max(60, batch))
  }

  updateSelectInput(session, "rule_scope_type", selected = cops_or_dash(rule$scope_type, "all"))
  updateTextInput(session, "rule_scope_value", value = cops_or_dash(rule$scope_value, ""))
  updateSelectInput(session, "rule_severity", selected = cops_or_dash(rule$severity, "CRITICAL"))
  updateSelectInput(session, "rule_recipient_group", selected = cops_or_dash(rule$recipient_group, "hardware"))
  updateTextInput(session, "rule_subject", value = cops_or_dash(rule$subject_template, ""))
  updateTextAreaInput(session, "rule_body", value = cops_or_dash(rule$body_template, ""))
  updateCheckboxInput(session, "rule_recovery_enabled", value = isTRUE(as.integer(rule$recovery_enabled) == 1))
  updateSelectInput(session, "rule_recovery_operator", selected = cops_or_dash(rule$recovery_operator, "<="))
  updateTextInput(session, "rule_recovery_threshold", value = cops_or_dash(rule$recovery_threshold, ""))
  updateTextInput(session, "rule_recovery_subject", value = cops_or_dash(rule$recovery_subject_template, ""))
  updateTextAreaInput(session, "rule_recovery_body", value = cops_or_dash(rule$recovery_body_template, ""))

  cd <- as.integer(rule$cooldown_seconds %||% 0)
  if (cd %in% c(0, 300, 900, 1800, 3600, 14400, 43200, 86400)) {
    updateSelectInput(session, "rule_cooldown", selected = as.character(cd))
  } else {
    updateSelectInput(session, "rule_cooldown", selected = "custom")
    updateNumericInput(session, "rule_cooldown_custom", value = cd)
  }

  updateTextInput(session, "rule_id_edit", value = cops_or_dash(rule$rule_id, ""))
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
  batch_window <- if (identical(input$rule_batch_window, "custom")) {
    as.character(input$rule_batch_window_custom)
  } else {
    input$rule_batch_window
  }

  rule <- list(
    rule_id = cops_or_dash(input$rule_id_edit, ""),
    name = "",
    description = "",
    enabled = input$rule_enabled,
    metric = input$rule_metric,
    operator = input$rule_operator,
    threshold = input$rule_threshold,
    threshold2 = input$rule_threshold2,
    duration = duration,
    batch_window_seconds = batch_window,
    scope_type = input$rule_scope_type,
    scope_value = input$rule_scope_value,
    severity = input$rule_severity,
    recipient_group = input$rule_recipient_group,
    # Rule mail uses the fixed, tested scope-table renderer. These columns stay
    # populated for backward-compatible imports and database constraints.
    subject_template = "[COPS][{{severity}}] {{rule_name}}",
    body_template = "Five-minute rule activity table",
    recovery_enabled = input$rule_recovery_enabled,
    recovery_operator = input$rule_recovery_operator,
    recovery_threshold = input$rule_recovery_threshold,
    recovery_subject_template = "[COPS][RECOVERED] {{rule_name}}",
    recovery_body_template = "Recovery is included in the next rule activity table.",
    cooldown_seconds = cooldown
  )
  rule$name <- cops_rule_suggested_name(rule)
  rule$description <- cops_rule_suggested_description(rule)
  rule
}

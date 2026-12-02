# R/rule_custom_server.R — Server logic for custom script rules

cops_custom_rule_server <- function(input, output, session, notify_trigger, view_data,
                                    session_role, authenticated, session_user,
                                    session_token = NULL, cached_authorized = NULL) {

  custom_rule_editing <- reactiveVal(NULL)
  custom_rule_selected <- reactiveVal(NULL)
  custom_rule_test_result <- reactiveVal(NULL)

  actor <- function() cops_or_dash(session_user(), "")
  fresh_authorized <- function(capability) {
    cops_capability_allowed(authenticated, session_user, capability, session_token)
  }
  authorized <- if (is.function(cached_authorized)) cached_authorized else fresh_authorized
  guard <- function(capability) cops_guard_capability(
    authenticated, session_user, capability, session, session_token)
  can_admin <- reactive(authorized("custom-rules:manage"))

  output$custom_rule_scope_value_ui <- renderUI({
    req(authorized("custom-rules:manage"))
    editing <- custom_rule_editing()
    st <- cops_or_dash(input$custom_rule_scope_type,
      if (is.null(editing)) "all" else cops_or_dash(editing$scope_type, "all"))
    if (!(st %in% c("node", "nodes", "cluster", "clusters", "rack",
                    "node_type", "node_profile", "profile"))) {
      return(NULL)
    }
    data <- tryCatch(cops_cache_read_full(), error = function(e) NULL) %||% view_data()
    choices <- cops_rule_scope_choices(st, data)
    stored <- if (is.null(editing)) "" else cops_or_dash(editing$scope_value, "")
    current <- cops_rule_scope_value_join(isolate(input$custom_rule_scope_value))
    vals <- cops_rule_scope_value_split(if (nzchar(current)) current else stored)
    extra <- setdiff(vals, unname(choices))
    if (length(extra)) {
      choices <- c(choices, stats::setNames(extra,
        paste0(extra, " (not currently observed)")))
    }
    multi <- cops_rule_scope_multi(st)
    label <- switch(st, node = "node", nodes = "nodes", cluster = "cluster",
      clusters = "clusters", rack = "rack", "profile")
    selectizeInput("custom_rule_scope_value", paste0("Select ", label),
      choices = choices,
      selected = if (multi) vals else if (length(vals)) vals[1] else NULL,
      multiple = multi, width = "260px",
      options = list(placeholder = paste0("Select ", label, "..."),
                     maxOptions = 5000, create = FALSE))
  })

  # --- Table ---
  output$custom_rule_table <- DT::renderDT({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$rule_section, "custom_rules"))
    input$custom_rule_refresh
    notify_trigger()
    rules <- cops_custom_rules_list()
    if (nrow(rules) == 0) {
      return(DT::datatable(data.frame(
        Rule = character(0), Type = character(0), Output = character(0),
        Enabled = character(0), `Dry run` = character(0), Schedule = character(0),
        `Last run` = character(0), Status = character(0), `Next run` = character(0),
        rule_id = character(0)
      ), rownames = FALSE, selection = "single", options = list(dom = "tip", pageLength = 10)))
    }
    df <- data.frame(
      Rule = rules$name,
      Type = rules$script_type,
      Output = ifelse(rules$output_type == "csv", "CSV", "Text"),
      Enabled = ifelse(rules$enabled == 1, "Yes", "No"),
      `Dry run` = ifelse(rules$dry_run == 1, "Yes", "No"),
      Schedule = vapply(seq_len(nrow(rules)), function(i) cops_custom_rule_schedule_text(as.list(rules[i, , drop = FALSE])), ""),
      `Last run` = rules$last_run,
      Status = rules$last_status,
      `Next run` = rules$next_run,
      rule_id = rules$rule_id,
      stringsAsFactors = FALSE,
      check.names = FALSE
    )
    DT::datatable(df, rownames = FALSE, selection = "single", escape = TRUE,
                  options = list(dom = "tip", pageLength = 10, scrollX = TRUE,
                                 columnDefs = list(list(targets = 9, visible = FALSE))))
  }, server = FALSE)

  outputOptions(output, "custom_rule_table", suspendWhenHidden = TRUE)

  # --- Selection ---
  observeEvent(input$custom_rule_table_rows_selected, {
    if (!guard("notifications:view")) return()
    rules <- cops_custom_rules_list()
    idx <- input$custom_rule_table_rows_selected
    if (is.null(idx) || length(idx) == 0 || idx > nrow(rules)) {
      custom_rule_selected(NULL)
    } else {
      custom_rule_selected(as.list(rules[idx, , drop = FALSE]))
    }
    custom_rule_test_result(NULL)
  })

  # --- Detail ---
  output$custom_rule_detail_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$rule_section, "custom_rules"))
    input$custom_rule_refresh
    notify_trigger()
    rule <- custom_rule_selected()
    if (is.null(rule)) {
      return(cops_custom_rule_detail_ui(NULL, NULL, can_admin()))
    }
    fresh <- cops_custom_rule_get(rule$rule_id)
    if (is.null(fresh)) {
      custom_rule_selected(NULL)
      return(cops_custom_rule_detail_ui(NULL, NULL, can_admin()))
    }
    custom_rule_selected(fresh)
    cops_custom_rule_detail_ui(fresh, custom_rule_test_result(), can_admin())
  })

  # --- Create ---
  observeEvent(input$custom_rule_create, {
    if (!guard("custom-rules:manage")) return()
    custom_rule_editing(cops_custom_rule_default())
    showModal(cops_custom_rule_editor_modal(), session = session)
    update_custom_rule_editor(session, custom_rule_editing())
  })

  # --- Edit ---
  observeEvent(input$custom_rule_edit, {
    if (!guard("custom-rules:manage")) return()
    rule <- custom_rule_selected()
    if (is.null(rule)) return()
    fresh <- cops_custom_rule_get(rule$rule_id)
    if (is.null(fresh)) return()
    custom_rule_editing(fresh)
    showModal(cops_custom_rule_editor_modal(), session = session)
    update_custom_rule_editor(session, fresh)
  })

  # --- Delete ---
  custom_rule_delete_pending <- reactiveVal(NULL)
  observeEvent(input$custom_rule_delete, {
    if (!guard("custom-rules:manage")) return()
    rule <- custom_rule_selected()
    if (is.null(rule)) return()
    nonce <- cops_confirm_new_nonce()
    custom_rule_delete_pending(list(rule_id = rule$rule_id, nonce = nonce))
    cops_browser_confirm(session,
      title = "Delete Custom Rule",
      message = "Delete this custom rule? The execution history is preserved in the database.",
      confirm_label = "Delete",
      severity = "danger",
      confirm_id = "custom_rule_delete_confirm",
      cancel_id = "custom_rule_delete_cancel",
      request_id = nonce,
      details = list(Rule = cops_or_dash(rule$rule_id, "")))
  })

  observeEvent(input$custom_rule_delete_cancel, {
    custom_rule_delete_pending(NULL)
    cops_confirm_dismiss(session)
  })

  observeEvent(input$custom_rule_delete_confirm, {
    staged <- custom_rule_delete_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$custom_rule_delete_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    custom_rule_delete_pending(NULL)
    cops_confirm_dismiss(session)
    if (!guard("custom-rules:manage")) return()
    cops_auth_audit_log("CUSTOM_RULE_DELETED", actor = actor(), reason = staged$rule_id)
    cops_custom_rule_delete(staged$rule_id, actor = actor())
    custom_rule_selected(NULL)
    notify_trigger(isolate(notify_trigger()) + 1L)
    showNotification("Custom rule deleted", type = "message", duration = 3)
  })

  # --- Toggle enable ---
  observeEvent(input$custom_rule_toggle, {
    if (!guard("custom-rules:manage")) return()
    rule <- custom_rule_selected()
    if (is.null(rule)) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    new_enabled <- as.integer(!isTRUE(as.integer(rule$enabled) == 1))
    now <- cops_notify_timestamp(Sys.time())
    next_run <- if (new_enabled == 1) now else NA_character_
    DBI::dbExecute(con,
      "UPDATE custom_rules SET enabled = ?, updated_at = ?, updated_by = ?, next_run = ? WHERE rule_id = ?",
      params = list(new_enabled, now, actor(), next_run, rule$rule_id))
    cops_auth_audit_log(if (new_enabled == 1) "CUSTOM_RULE_ENABLED" else "CUSTOM_RULE_DISABLED",
                       actor = actor(), reason = rule$rule_id)
    notify_trigger(isolate(notify_trigger()) + 1L)
    showNotification(paste("Custom rule", if (new_enabled == 1) "enabled" else "disabled"),
                     type = "message", duration = 3)
  })

  # --- Test (trigger button outside editor) ---
  observeEvent(input$custom_rule_test, {
    if (!guard("custom-rules:execute")) return()
    rule <- custom_rule_selected()
    if (is.null(rule)) return()
    showNotification("Running custom rule test...", type = "message", duration = 2)
    data <- view_data()
    res <- tryCatch(cops_custom_rule_run(rule, dry_run = FALSE, test_mode = TRUE, data = data),
      error = function(e) list(status = "ERROR", stderr = conditionMessage(e),
                               output_text = conditionMessage(e), output_type = rule$output_type))
    custom_rule_test_result(res)
    cops_auth_audit_log("CUSTOM_RULE_TEST", actor = actor(), reason = rule$rule_id,
                       result = res$status)
    showNotification(paste("Custom rule test:", res$status), type = if (res$status == "OK") "message" else "warning", duration = 5)
  })

  # --- Send test email (queues a real message marked as test) ---
  observeEvent(input$custom_rule_test_email, {
    if (!guard("custom-rules:execute")) return()
    rule <- custom_rule_selected()
    if (is.null(rule)) return()
    test_recipient <- cops_notify_test_recipient()
    if (!cops_email_valid(test_recipient)) {
      showNotification("A valid single test recipient is not configured", type = "warning", duration = 5)
      return()
    }
    showNotification("Running rule and queueing test email...", type = "message", duration = 2)
    data <- view_data()
    res <- tryCatch(cops_custom_rule_run(rule, dry_run = FALSE, test_mode = TRUE, data = data),
      error = function(e) list(status = "ERROR", stderr = conditionMessage(e),
                               output_text = conditionMessage(e), output_type = rule$output_type))
    custom_rule_test_result(res)
    if (is.data.frame(res$data)) {
      node_list <- cops_custom_rule_scope_nodes(rule, data)
      email <- cops_custom_rule_email(rule, res, node_list)
      con <- cops_notify_db()
      on.exit(DBI::dbDisconnect(con), add = TRUE)
      queued <- 0
      tryCatch({
        cops_notify_queue(test_recipient, "custom_rule", email$subject,
                          email$body_text, email$body_html,
                          test_mode = TRUE, con = con)
        queued <- 1L
      }, error = function(e) NULL)
      if (queued > 0) {
        showNotification(paste("Test email queued to", test_recipient), type = "message", duration = 5)
        notify_trigger(isolate(notify_trigger()) + 1L)
      } else {
        showNotification("No valid recipients to queue test email", type = "warning", duration = 5)
      }
    } else {
      showNotification(paste("No tabular result was available:", res$status), type = "warning", duration = 5)
    }
    cops_auth_audit_log("CUSTOM_RULE_TEST_EMAIL", actor = actor(), reason = rule$rule_id,
                       result = res$status)
  })

  # Required-field hints — flag an empty required field only once the
  # user has started filling the form, so a fresh modal never opens
  # pre-flagged. Save re-validates as the authoritative gate.
  custom_rule_started <- function() {
    nzchar(cops_or_dash(input$custom_rule_name, "")) ||
    nzchar(cops_or_dash(input$custom_rule_description, "")) ||
    nzchar(cops_or_dash(input$custom_rule_script_text, ""))
  }
  custom_rule_req_msg <- function(empty_field, label) {
    if (nzchar(trimws(cops_or_dash(input[[empty_field]], "")))) return(NULL)
    if (!custom_rule_started()) return(NULL)
    div(class = "cops-field-error", role = "alert", label)
  }
  output$custom_rule_editor_title <- renderUI({
    req(authorized("custom-rules:manage"))
    editing <- custom_rule_editing()
    if (is.null(editing) || !nzchar(cops_or_dash(editing$rule_id, ""))) {
      "New Custom Rule"
    } else {
      sprintf("Edit Rule — %s", cops_or_dash(editing$name, editing$rule_id))
    }
  })
  output$custom_rule_name_msg <- renderUI(
    custom_rule_req_msg("custom_rule_name", "Rule name is required."))
  output$custom_rule_script_msg <- renderUI(
    custom_rule_req_msg("custom_rule_script_text", "Script text is required."))

  # --- Save ---
  observeEvent(input$custom_rule_save, {
    if (!guard("custom-rules:manage")) return()
    rule <- collect_custom_rule_from_input(input)
    rule$created_by <- actor()
    rule$updated_by <- actor()
    tryCatch({
      saved <- cops_custom_rule_save(rule, actor = actor())
      removeModal(session = session)
      custom_rule_editing(NULL)
      if (is.null(custom_rule_selected())) {
        custom_rule_selected(saved)
      }
      notify_trigger(isolate(notify_trigger()) + 1L)
      showNotification(paste("Custom rule saved:", saved$name), type = "message", duration = 3)
    }, error = function(e) {
      showNotification(paste("Save failed:", conditionMessage(e)), type = "error", duration = 7)
    })
  })

  invisible(NULL)
}

cops_custom_rule_default <- function() {
  list(
    rule_id = "",
    name = "",
    description = "",
    enabled = TRUE,
    script_type = "bash",
    script_text = "echo \"hello,world\"",
    output_type = "csv",
    interval_months = 0,
    interval_days = 0,
    interval_hours = 0,
    interval_minutes = 5,
    interval_seconds = 0,
    dry_run = FALSE,
    scope_type = "all",
    scope_value = "",
    recipient_group = "",
    last_run = NA_character_,
    last_status = NA_character_,
    last_output = NA_character_,
    next_run = NA_character_
  )
}

update_custom_rule_editor <- function(session, rule) {
  updateTextInput(session, "custom_rule_name", value = cops_or_dash(rule$name, ""))
  updateTextAreaInput(session, "custom_rule_description", value = cops_or_dash(rule$description, ""))
  updateSelectInput(session, "custom_rule_script_type", selected = cops_or_dash(rule$script_type, "bash"))
  updateTextAreaInput(session, "custom_rule_script_text", value = cops_or_dash(rule$script_text, ""))
  updateNumericInput(session, "custom_rule_interval_months", value = as.integer(rule$interval_months %||% 0))
  updateNumericInput(session, "custom_rule_interval_days", value = as.integer(rule$interval_days %||% 0))
  updateNumericInput(session, "custom_rule_interval_hours", value = as.integer(rule$interval_hours %||% 0))
  updateNumericInput(session, "custom_rule_interval_minutes", value = as.integer(rule$interval_minutes %||% 5))
  updateNumericInput(session, "custom_rule_interval_seconds", value = as.integer(rule$interval_seconds %||% 0))
  updateSelectInput(session, "custom_rule_scope_type", selected = cops_or_dash(rule$scope_type, "all"))
  updateSelectInput(session, "custom_rule_recipient_group", selected = cops_or_dash(rule$recipient_group, ""))
  updateCheckboxInput(session, "custom_rule_enabled", value = isTRUE(as.integer(rule$enabled) == 1))
  updateCheckboxInput(session, "custom_rule_dry_run", value = isTRUE(as.integer(rule$dry_run) == 1))
  updateTextInput(session, "custom_rule_id_edit", value = cops_or_dash(rule$rule_id, ""))
}

collect_custom_rule_from_input <- function(input) {
  list(
    rule_id = cops_or_dash(input$custom_rule_id_edit, ""),
    name = trimws(input$custom_rule_name),
    description = input$custom_rule_description,
    enabled = input$custom_rule_enabled,
    script_type = input$custom_rule_script_type,
    script_text = input$custom_rule_script_text,
    output_type = "csv",
    interval_months = as.integer(input$custom_rule_interval_months %||% 0),
    interval_days = as.integer(input$custom_rule_interval_days %||% 0),
    interval_hours = as.integer(input$custom_rule_interval_hours %||% 0),
    interval_minutes = as.integer(input$custom_rule_interval_minutes %||% 0),
    interval_seconds = as.integer(input$custom_rule_interval_seconds %||% 0),
    dry_run = input$custom_rule_dry_run,
    scope_type = input$custom_rule_scope_type,
    scope_value = cops_rule_scope_value_join(input$custom_rule_scope_value),
    recipient_group = input$custom_rule_recipient_group
  )
}

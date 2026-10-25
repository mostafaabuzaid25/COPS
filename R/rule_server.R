# R/rule_server.R — Server logic for the Rule-Based Notification Creator

cops_rule_server <- function(input, output, session, rules_trigger, view_data,
                             session_role, authenticated, session_user,
                             session_token = NULL, cached_authorized = NULL) {

  rule_editing <- reactiveVal(NULL)
  rule_testing <- reactiveVal(NULL)
  rule_trigger_result <- reactiveVal(NULL)
  rule_preview_result <- reactiveVal(NULL)
  selected_rule_id <- reactiveVal(NULL)
  rule_save_last <- reactiveVal(Sys.time() - 1)

  actor <- function() cops_or_dash(session_user(), "")
  fresh_authorized <- function(capability) {
    cops_capability_allowed(authenticated, session_user, capability, session_token)
  }
  authorized <- if (is.function(cached_authorized)) cached_authorized else fresh_authorized
  guard <- function(capability) {
    cops_guard_capability(authenticated, session_user, capability, session,
                          session_token)
  }

  # --- Helper: show a modal, first removing any existing modal. ---
  show_rule_modal <- function(modal) {
    removeModal(session = session)
    showModal(modal, session = session)
  }

  # Catalog frame shared by the legacy renderDT and the Admin Center
  # renderUI — one source for the humanized columns/statuses so both paths
  # stay in lockstep.
  build_rule_frame <- function(rules, con) {
    health_html <- vapply(seq_len(nrow(rules)), function(i) {
      st <- rules$evaluation_status[i]
      st <- if (is.na(st) || !nzchar(st)) "NEVER" else st
      kind <- switch(st, OK = "good", NEVER = "neutral",
                     ERROR = "bad", INVALID = "bad", "warn")
      sprintf('<span class="cops-ds-pill %s">%s</span>', kind,
              htmltools::htmlEscape(st))
    }, character(1))
    df <- data.frame(
      Rule = rules$name,
      Scope = paste0(cops_display_label(rules$scope_type),
                     ifelse(nzchar(rules$scope_value), paste0(": ", rules$scope_value), "")),
      Condition = ifelse(rules$condition_type == "service_availability",
        paste(cops_display_label(rules$service_name), "not running"),
        paste0(rules$metric, " ", rules$operator, " ", rules$threshold)),
      Type = cops_display_label(rules$severity),
      Enabled = ifelse(rules$enabled == 1, "Yes", "No"),
      Health = health_html,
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
    df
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

    df <- build_rule_frame(rules, con)

    health_col <- which(names(df) == "Health")
    DT::datatable(df, rownames = FALSE, selection = "single",
                  escape = setdiff(seq_len(ncol(df)), health_col),
                  options = list(dom = "tip", pageLength = 10, scrollX = TRUE,
                                 columnDefs = list(
                                   list(targets = 10, visible = FALSE),
                                   list(targets = 0, title = "Rule")
                                 )))
  }, server = FALSE)

  # --- Administration Center variant -------------------------------------------
  # Flag ON mounts uiOutput("rule_table_shell") (R/rule_ui.R): the same
  # catalog through the admin table treatment — cops_state_* shells for
  # noperm/error/empty, a screen-reader caption, and data-label hooks for
  # the <=560px card layout.  elementId = "rule_table" keeps
  # input$rule_table_rows_selected wired; the wrapper owns rule_table_shell
  # so no duplicate id exists.  The legacy DTOutput path above is untouched.
  output$rule_table_shell <- renderUI({
    req(cops_admin_center_enabled())
    if (!isTRUE(authorized("notifications:view"))) {
      return(cops_state_noperm("Rule catalog",
        "Viewing notification rules requires the notifications:view capability."))
    }
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "rules"),
        identical(input$rule_section, "rule_catalog"))
    rules_trigger()
    df <- tryCatch({
      con <- cops_notify_db()
      on.exit(DBI::dbDisconnect(con), add = TRUE)
      rules <- cops_rules_list(con)
      if (nrow(rules) == 0) {
        return(cops_state_empty("Rule catalog",
          "No notification rules are defined yet — Create Rule builds the first one."))
      }
      build_rule_frame(rules, con)
    }, error = function(e) e)
    if (inherits(df, "error")) {
      return(cops_state_error("Rule catalog",
        detail = paste("The rules database could not be read — the catalog",
                       "is unavailable, not empty. Re-open the section or",
                       "edit a rule to retry."),
        raw = conditionMessage(df)))
    }
    health_col <- which(names(df) == "Health")
    cops_admin_dt_table(df,
      caption = "Notification rule catalog — name, scope, condition, severity, and delivery status",
      elementId = "rule_table",
      selection = "single",
      escape = setdiff(seq_len(ncol(df)), health_col),
      options = list(dom = "tip", pageLength = 10,
                     columnDefs = list(
                       list(targets = 10, visible = FALSE),
                       list(targets = 0, title = "Rule"))))
  })
  outputOptions(output, "rule_table_shell", suspendWhenHidden = TRUE)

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
    if (!identical(cops_or_dash(input$rule_condition_type, "metric_threshold"), "metric_threshold")) return(NULL)
    rule <- rule_editing()
    data <- view_data()
    if (is.null(rule) || is.null(data) || is.null(data$nodes)) {
      return(div(class = "cops-muted", "Metric coverage is unavailable until a snapshot is loaded."))
    }
    rule$metric <- cops_or_dash(input$rule_metric, rule$metric)
    rule$scope_type <- cops_or_dash(input$rule_scope_type, rule$scope_type)
    rule$scope_value <- cops_rule_scope_value_join(input$rule_scope_value)
    if (!nzchar(rule$scope_value)) rule$scope_value <- cops_or_dash(rule$scope_value, "")
    base_metric <- !is.null(cops_rule_metric_def(rule$metric, COPS_RULE_METRICS))
    data <- tryCatch(cops_cache_read_full(), error = function(e) NULL) %||% data
    registry <- if (base_metric) COPS_RULE_METRICS else cops_metric_registry(data)
    health <- cops_rule_metric_health(rule, data, registry)
    cls <- if (isTRUE(health$valid)) "cops-rule-metric-health" else "cops-rule-metric-health-warn"
    div(class = cls,
      strong(paste0("Metric coverage: ", health$metric_count, " / ", health$scope_count, " nodes")),
      span(paste0(" — ", health$detail)))
  })

  # Context-aware scope selector: choices come from the live snapshot plus
  # the cluster registry; stored values are preserved even when no longer
  # observed.  Multi-select only for nodes/clusters; the joined string keeps
  # the comma-separated scope_value DB contract.
  output$rule_scope_value_ui <- renderUI({
    req(authorized("notifications:manage"))
    editing <- rule_editing()
    st <- cops_or_dash(input$rule_scope_type,
      if (is.null(editing)) "all" else cops_or_dash(editing$scope_type, "all"))
    if (!(st %in% c("node", "nodes", "cluster", "clusters", "rack",
                    "node_type", "node_profile", "profile"))) {
      return(NULL)
    }
    data <- tryCatch(cops_cache_read_full(), error = function(e) NULL) %||% view_data()
    choices <- cops_rule_scope_choices(st, data)
    stored <- if (is.null(editing)) "" else cops_or_dash(editing$scope_value, "")
    current <- cops_rule_scope_value_join(isolate(input$rule_scope_value))
    vals <- cops_rule_scope_value_split(if (nzchar(current)) current else stored)
    extra <- setdiff(vals, unname(choices))
    if (length(extra)) {
      choices <- c(choices, stats::setNames(extra,
        paste0(extra, " (not currently observed)")))
    }
    multi <- cops_rule_scope_multi(st)
    label <- switch(st, node = "node", nodes = "nodes", cluster = "cluster",
      clusters = "clusters", rack = "rack", "profile")
    selectizeInput("rule_scope_value", paste0("Select ", label),
      choices = choices,
      selected = if (multi) vals else if (length(vals)) vals[1] else NULL,
      multiple = multi, width = "380px",
      options = list(placeholder = paste0("Select ", label, "..."),
                     maxOptions = 5000, create = FALSE))
  })

  # Typed thresholds: numeric inputs carry the metric unit in the label and a
  # unit-aware step; state metrics become a select of observed values.
  rule_threshold_widget <- function(id, label, stored_field) {
    editing <- rule_editing()
    stored <- isolate(cops_or_dash(as.character(input[[id]]),
      if (is.null(editing)) "" else cops_or_dash(editing[[stored_field]], "")))
    metric <- cops_or_dash(input$rule_metric, "")
    def <- cops_rule_metric_def(metric, COPS_RULE_METRICS)
    unit <- cops_or_dash(def$unit, "")
    ulab <- switch(unit, "C" = "°C", unit)
    label_full <- if (nzchar(ulab)) paste0(label, " (", ulab, ")") else label
    if (!is.null(def) && identical(cops_or_dash(def$data_type, ""), "state")) {
      data <- tryCatch(cops_cache_read_full(), error = function(e) NULL) %||% view_data()
      vals <- cops_rule_state_values(def$id, data)
      extra <- setdiff(stored, vals)
      ch <- c(vals, extra)
      if (length(extra)) names(ch) <- c(vals, paste0(extra, " (not currently observed)"))
      return(selectInput(id, label_full, choices = ch,
        selected = if (nzchar(stored)) stored else NULL, width = "160px"))
    }
    step <- switch(unit, "%" = 1, "C" = 0.5, "W" = 1, "MB" = 1, "RPM" = 1, 0.1)
    numericInput(id, label_full,
      value = suppressWarnings(as.numeric(stored)), step = step, width = "140px")
  }

  output$rule_threshold_ui <- renderUI({
    req(authorized("notifications:manage"))
    rule_threshold_widget("rule_threshold", "Threshold", "threshold")
  })
  output$rule_threshold2_ui <- renderUI({
    req(authorized("notifications:manage"))
    rule_threshold_widget("rule_threshold2", "Threshold 2", "threshold2")
  })
  output$rule_recovery_threshold_ui <- renderUI({
    req(authorized("notifications:manage"))
    rule_threshold_widget("rule_recovery_threshold", "Recovery threshold", "recovery_threshold")
  })

  # Step 8: render the trigger mail against synthetic evidence so the
  # operator sees subject + body before saving.
  output$rule_email_preview <- renderUI({
    req(authorized("notifications:manage"))
    rule <- tryCatch(collect_rule_from_input(input), error = function(e) NULL)
    if (is.null(rule)) return(div(class = "cops-muted", "Preview unavailable."))
    metric <- cops_or_dash(input$rule_metric, "")
    def <- cops_rule_metric_def(metric, COPS_RULE_METRICS)
    unit <- cops_or_dash(def$unit, "")
    threshold <- cops_or_dash(as.character(input$rule_threshold), "0")
    sample_value <- if (identical(cops_or_dash(def$data_type, ""), "state"))
      cops_or_dash(threshold, "STATE")
    else {
      num <- suppressWarnings(as.numeric(threshold))
      if (is.na(num)) "100" else format(num + 10, trim = TRUE)
    }
    now <- Sys.time()
    since <- format(now - 600, "%b %d, %Y %I:%M:%S %p %Z")
    until <- format(now, "%b %d, %Y %I:%M:%S %p %Z")
    rows <- data.frame(
      Hostname = "preview-node-01",
      Value = trimws(paste(sample_value, unit)),
      Cluster = "preview-cluster", Rack = "-",
      `Triggered at` = since, `Recovered at` = "-",
      State = "TRIGGERED", stringsAsFactors = FALSE, check.names = FALSE)
    rendered <- tryCatch(cops_email_render(cops_email_build_rule_batch(
      rows, rule, since, until), max_width = 960L),
      error = function(e) list(html = "", text = ""))
    html <- cops_or_dash(rendered$html, "")
    subject <- tryCatch(cops_escape_subject(cops_rule_render_text(
      "[COPS][{{severity}}] {{rule_name}}", rule, list(),
      "preview-node-01", sample_value, sample_value, unit)),
      error = function(e) cops_rule_suggested_name(rule))
    text <- cops_or_dash(rendered$text, "")
    tagList(
      div(class = "control-label", "Notification preview"),
      div(class = "cops-rule-preview-subject", strong(subject)),
      if (nzchar(html)) tags$iframe(class = "cops-rule-preview-frame",
        style = "width:100%;height:480px;border:1px solid #cbd5e1;border-radius:6px;background:#fff",
        sandbox = "", srcdoc = html),
      if (nzchar(text)) tags$details(
        tags$summary(class = "cops-muted", "Plain-text fallback"),
        tags$pre(class = "cops-rule-preview-text", text))
    )
  })

  # Scope text can change on each keystroke. Debounce the expensive catalog
  # query so a 900+ service selector is rebuilt only after the operator pauses.
  rule_service_scope <- debounce(reactive({
    editing <- rule_editing()
    list(
      scope_type = cops_or_dash(input$rule_scope_type,
        if (is.null(editing)) "all" else cops_or_dash(editing$scope_type, "all")),
      scope_value = {
        v <- cops_rule_scope_value_join(input$rule_scope_value)
        if (nzchar(v)) v else if (is.null(editing)) "" else cops_or_dash(editing$scope_value, "")
      }
    )
  }), millis = 250)

  output$rule_service_selector <- renderUI({
    req(authorized("notifications:manage"))
    if (!identical(cops_or_dash(input$rule_condition_type, "metric_threshold"), "service_availability")) return(NULL)
    editing <- rule_editing()
    data <- view_data()
    editing_service <- if (is.null(editing)) "" else cops_or_dash(editing$service_name, "")
    # Read the current selection without making this renderUI depend on its own
    # child input. That prevents Selectize from being destroyed/recreated after
    # a selection and keeps keyboard search stable while scope inputs change.
    selected <- isolate(cops_or_dash(input$rule_service_name, editing_service))
    if (!cops_service_name_valid(selected)) {
      selected <- unname(COPS_SERVICE_RULE_RECOMMENDED[[1L]])
    }
    selector <- function(choices, label) {
      div(class = "cops-rule-service-selector",
        div(class = "cops-rule-service-selector-title",
          tags$i(class = "fa fa-search", `aria-hidden` = "true"),
          span("Search systemd services")),
        selectizeInput("rule_service_name", label,
          choices = choices, selected = selected, width = "100%",
          options = list(
            placeholder = "Search discovered services by unit name...",
            searchField = c("text", "value"),
            maxOptions = 5000,
            openOnFocus = TRUE,
            closeAfterSelect = TRUE,
            selectOnTab = TRUE,
            highlight = TRUE,
            create = FALSE,
            # Body-parented menus lose ancestor-scoped styles — carry the
            # hook on the dropdown itself.
            dropdownClass = "cops-rule-service-dropdown"
          )),
        div(class = "cops-rule-service-selector-hint",
          "Type any part of a unit name. Coverage is shown as observed / scoped nodes; slurmd.service is pinned as the recommended Slurm compute target."))
    }
    if (is.null(data) || is.null(data$nodes)) {
      recommended <- setNames(unname(COPS_SERVICE_RULE_RECOMMENDED),
        paste0("Recommended · ", unname(COPS_SERVICE_RULE_RECOMMENDED),
               " · ", names(COPS_SERVICE_RULE_RECOMMENDED), " · catalog unavailable"))
      return(selector(recommended, "Systemd service"))
    }
    scope_rule <- rule_service_scope()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    choices <- cops_service_catalog_choices(scope_rule, data, con)
    if (nzchar(selected) && !(selected %in% unname(choices))) {
      choices <- c(setNames(selected, paste0(selected, " (existing selection)")), choices)
    }
    selector(choices, "Service discovered in selected scope")
  })

  output$rule_service_health <- renderUI({
    req(authorized("notifications:manage"))
    if (!identical(cops_or_dash(input$rule_condition_type, "metric_threshold"), "service_availability")) return(NULL)
    data <- view_data()
    if (is.null(data) || is.null(data$nodes)) {
      return(div(class = "cops-rule-metric-health-warn", "Service coverage is unavailable until a snapshot is loaded."))
    }
    scope <- rule_service_scope()
    rule <- list(scope_type = scope$scope_type,
      scope_value = scope$scope_value,
      service_name = cops_or_dash(input$rule_service_name, ""))
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    coverage <- cops_service_catalog_coverage(rule, data, con)
    cls <- if (coverage$observed_count > 0L) "cops-rule-metric-health" else "cops-rule-metric-health-warn"
    div(class = cls, strong(paste0("Service coverage: ", coverage$observed_count,
      " / ", coverage$scope_count, " scoped nodes")), span(paste0(" — ", coverage$detail)))
  })

  # --- Suggested rule name based on condition/scope. ---
  rule_auto_name <- reactive({
    r <- rule_editing()
    if (is.null(r)) return("")
    condition_type <- cops_or_dash(input$rule_condition_type, r$condition_type)
    metric <- cops_or_dash(input$rule_metric, r$metric)
    operator <- cops_or_dash(input$rule_operator, r$operator)
    threshold <- cops_or_dash(input$rule_threshold, r$threshold)
    threshold2 <- cops_or_dash(input$rule_threshold2, r$threshold2)
    scope_type <- cops_or_dash(input$rule_scope_type, r$scope_type)
    scope_value <- cops_rule_scope_value_join(input$rule_scope_value)
    if (!nzchar(scope_value)) scope_value <- cops_or_dash(r$scope_value, "")
    cops_rule_suggested_name(list(
      condition_type = condition_type,
      service_name = cops_or_dash(input$rule_service_name, r$service_name),
      metric = metric, operator = operator, threshold = threshold,
      threshold2 = threshold2, scope_type = scope_type, scope_value = scope_value
    ))
  })

  output$rule_name_preview <- renderUI({
    req(authorized("notifications:manage"))
    name <- rule_auto_name()
    div(class = "cops-rule-name-preview", cops_or_dash(name, "Select a metric and condition"))
  })

  # One-line human sentence for the staged condition.
  output$rule_condition_sentence <- renderUI({
    req(authorized("notifications:manage"))
    r <- rule_editing()
    if (is.null(r)) return(span("(no condition)"))
    condition_type <- cops_or_dash(input$rule_condition_type, r$condition_type)
    sentence <- cops_rule_condition_label(list(
      condition_type = condition_type,
      metric = cops_or_dash(input$rule_metric, r$metric),
      operator = cops_or_dash(input$rule_operator, r$operator),
      threshold = cops_or_dash(input$rule_threshold, r$threshold),
      threshold2 = cops_or_dash(input$rule_threshold2, r$threshold2)))
    span(paste(
      if (identical(condition_type, "service_availability"))
        cops_or_dash(input$rule_service_name, r$service_name)
      else cops_or_dash(input$rule_metric, r$metric),
      sentence))
  })

  rule_auto_description <- reactive({
    r <- rule_editing()
    if (is.null(r)) return("")
    condition_type <- cops_or_dash(input$rule_condition_type, r$condition_type)
    metric <- cops_or_dash(input$rule_metric, r$metric)
    operator <- cops_or_dash(input$rule_operator, r$operator)
    threshold <- cops_or_dash(input$rule_threshold, r$threshold)
    threshold2 <- cops_or_dash(input$rule_threshold2, r$threshold2)
    scope_type <- cops_or_dash(input$rule_scope_type, r$scope_type)
    scope_value <- cops_rule_scope_value_join(input$rule_scope_value)
    if (!nzchar(scope_value)) scope_value <- cops_or_dash(r$scope_value, "")
    duration_input <- if (identical(input$rule_duration, "custom")) {
      cops_or_dash(input$rule_duration_custom, r$duration)
    } else cops_or_dash(input$rule_duration, r$duration)
    duration <- suppressWarnings(as.integer(duration_input))
    if (is.na(duration)) duration <- 0L
    batch_window <- if (identical(input$rule_batch_window, "custom")) {
      as.character(cops_or_dash(input$rule_batch_window_custom, r$batch_window_seconds))
    } else {
      cops_or_dash(input$rule_batch_window, r$batch_window_seconds)
    }
    batch <- suppressWarnings(as.integer(cops_or_dash(batch_window, 300)))
    if (is.na(batch) || batch < 0) batch <- 300L
    cops_rule_suggested_description(list(
      condition_type = condition_type,
      service_name = cops_or_dash(input$rule_service_name, r$service_name),
      service_expected_state = cops_or_dash(input$rule_service_expected, r$service_expected_state),
      metric = metric, operator = operator, threshold = threshold,
      threshold2 = threshold2, scope_type = scope_type, scope_value = scope_value,
      duration = duration, batch_window_seconds = batch,
      recovery_duration = if (identical(input$rule_recovery_duration, "custom"))
        cops_or_dash(input$rule_recovery_duration_custom, r$recovery_duration)
        else cops_or_dash(input$rule_recovery_duration, r$recovery_duration),
      repeat_interval = if (identical(input$rule_repeat_interval, "custom"))
        cops_or_dash(input$rule_repeat_interval_custom, r$repeat_interval)
        else cops_or_dash(input$rule_repeat_interval, r$repeat_interval),
      notification_mode = cops_or_dash(input$rule_notification_mode, r$notification_mode),
      escalation_after_seconds = cops_or_dash(input$rule_escalation_after, r$escalation_after_seconds),
      escalation_recipient_group = cops_or_dash(input$rule_escalation_group, r$escalation_recipient_group),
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
    if (!identical(cops_or_dash(input$rule_condition_type, "metric_threshold"), "metric_threshold")) return()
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

  output$rule_diagnostics <- renderUI({
    req(authorized("notifications:view"))
    rules_trigger()
    id <- selected_rule_id()
    if (is.null(id)) return(NULL)
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- cops_rule_get(id, con)
    if (is.null(rule)) return(NULL)
    data <- tryCatch(cops_cache_read_full(), error = function(e) NULL) %||% view_data()
    bullets <- tryCatch(cops_rule_explain(rule, data, con), error = function(e)
      paste0("Diagnostics unavailable: ", conditionMessage(e)))
    tags$ul(class = "cops-rule-diagnostics", lapply(bullets, tags$li))
  })

  outputOptions(output, "rule_table", suspendWhenHidden = TRUE)
  outputOptions(output, "rule_detail_panel", suspendWhenHidden = TRUE)

  output$rule_trigger_result <- renderText({
    req(authorized("notifications:test"))
    res <- rule_trigger_result()
    if (is.null(res)) return("Click Send Synthetic Test to see delivery result.")
    paste0(
      "Status: ", res$status, "\n",
      "Message ID: ", res$msg_id, "\n",
      "Recipient: ", res$recipient, "\n",
      "Transport: ", res$transport, "\n",
      if (nzchar(res$error)) paste0("Error: ", res$error, "\n") else "",
      "Subject: ", res$subject
    )
  })

  output$rule_preview_result <- renderText({
    req(authorized("notifications:test"))
    preview <- rule_preview_result()
    if (is.null(preview)) return("Click Evaluate Current State to inspect cached evidence.")
    if (!nrow(preview)) return("No nodes match this rule's current scope/expectation.")
    paste(capture.output(print(preview, row.names = FALSE)), collapse = "\n")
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
      params = list(new_enabled, cops_notify_timestamp(Sys.time()), actor(), id))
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
  rule_delete_pending <- reactiveVal(NULL)
  observeEvent(input$rule_delete, {
    if (!guard("notifications:manage")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    nonce <- cops_confirm_new_nonce()
    rule_delete_pending(list(id = id, nonce = nonce))
    cops_browser_confirm(session,
      title = "Delete Rule",
      message = "Delete this rule? Historical events and delivery records will be preserved.",
      confirm_label = "Delete Rule",
      severity = "danger",
      confirm_id = "rule_delete_confirm",
      cancel_id = "rule_delete_cancel",
      request_id = nonce,
      details = list(Rule = cops_or_dash(id, "")))
  })

  observeEvent(input$rule_delete_cancel, {
    rule_delete_pending(NULL)
    cops_confirm_dismiss(session)
  })

  observeEvent(input$rule_delete_confirm, {
    staged <- rule_delete_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$rule_delete_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    rule_delete_pending(NULL)
    cops_confirm_dismiss(session)
    if (!guard("notifications:manage")) return()
    id <- staged$id
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    cops_rule_delete(id, con, actor = actor())
    cops_auth_audit_log("RULE_DELETED", actor = actor(), reason = id)
    selected_rule_id(NULL)
    rules_trigger(rules_trigger() + 1)
    showNotification("Rule deleted. Events and delivery history preserved.", type = "message", duration = 3)
  })

  # --- Read-only current-state preview ---
  observeEvent(input$rule_preview_current, {
    if (!guard("notifications:test")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    data <- view_data()
    if (is.null(data) || is.null(data$nodes)) {
      showNotification("No current snapshot is available.", type = "error", duration = 5)
      return()
    }
    if (is.null(data$meta)) data$meta <- list()
    if (is.null(data$meta$service_status)) data$meta$service_status <- cops_service_status_read()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    rule <- cops_rule_get(id, con)
    preview <- tryCatch(cops_rule_preview_current(rule, data, con), error = function(error) {
      showNotification(paste("Preview failed:", conditionMessage(error)), type = "error", duration = 6)
      NULL
    })
    rule_preview_result(preview)
  })

  # --- Synthetic delivery test ---
  observeEvent(input$rule_trigger, {
    if (!guard("notifications:test")) return()
    id <- selected_rule_id()
    if (is.null(id)) return()
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    res <- tryCatch(cops_rule_test(id, con), error = function(e) {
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
      if (!fresh_authorized("notifications:view")) stop("Not authorized")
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
  updateSelectInput(session, "rule_condition_type",
    selected = cops_or_dash(rule$condition_type, "metric_threshold"))
  selected <- cops_or_dash(rule$metric, "")
  choices <- cops_rule_overview_metric_choices(selected)
  updateSelectInput(session, "rule_metric", choices = choices, selected = selected)

  updateCheckboxInput(session, "rule_enabled", value = isTRUE(as.integer(rule$enabled) == 1))
  operator <- cops_or_dash(rule$operator, ">=")
  operator_choices <- cops_rule_operator_choices(selected)
  if (!(operator %in% unname(operator_choices))) operator <- unname(operator_choices)[1]
  updateSelectInput(session, "rule_operator", choices = operator_choices, selected = operator)

  dur <- as.integer(cops_safe_num(rule$duration, 0))
  if (dur %in% c(0, 30, 60, 120, 300, 600, 900, 1800, 3600)) {
    updateSelectInput(session, "rule_duration", selected = as.character(dur))
  } else {
    updateSelectInput(session, "rule_duration", selected = "custom")
    updateNumericInput(session, "rule_duration_custom", value = dur)
  }

  legacy_batch <- if (identical(cops_or_dash(rule$notification_mode, ""),
                                "legacy_digest")) 300 else 0
  batch <- as.integer(cops_safe_num(rule$batch_window_seconds, legacy_batch))
  if (batch %in% c(0, 60, 300, 600, 900, 1800)) {
    updateSelectInput(session, "rule_batch_window", selected = as.character(batch))
  } else {
    updateSelectInput(session, "rule_batch_window", selected = "custom")
    updateNumericInput(session, "rule_batch_window_custom", value = max(60, batch))
  }

  updateSelectInput(session, "rule_scope_type", selected = cops_or_dash(rule$scope_type, "all"))
  updateSelectInput(session, "rule_severity", selected = cops_or_dash(rule$severity, "CRITICAL"))
  updateSelectInput(session, "rule_recipient_group", selected = cops_or_dash(rule$recipient_group, "hardware"))
  updateSelectInput(session, "rule_notification_mode",
    selected = if (identical(cops_or_dash(rule$notification_mode, ""), "legacy_digest")) "digest"
      else cops_or_dash(rule$notification_mode, "trigger_recovery"))
  updateSelectInput(session, "rule_group_by", selected = cops_or_dash(rule$group_by, "rule"))
  updateSelectInput(session, "rule_missing_policy",
    selected = cops_or_dash(rule$missing_data_policy, "mark_unknown"))
  updateSelectInput(session, "rule_service_expected",
    selected = cops_or_dash(rule$service_expected_state, "RUNNING"))
  updateSelectInput(session, "rule_service_operator", selected = "not_running")
  updateSelectInput(session, "rule_service_expectation",
    selected = cops_or_dash(rule$service_expectation, "selected_scope"))
  updateTextInput(session, "rule_subject", value = cops_or_dash(rule$subject_template, ""))
  updateTextAreaInput(session, "rule_body", value = cops_or_dash(rule$body_template, ""))
  updateCheckboxInput(session, "rule_recovery_enabled", value = isTRUE(as.integer(rule$recovery_enabled) == 1))
  updateSelectInput(session, "rule_recovery_operator", selected = cops_or_dash(rule$recovery_operator, "<="))
  updateTextInput(session, "rule_recovery_subject", value = cops_or_dash(rule$recovery_subject_template, ""))
  updateTextAreaInput(session, "rule_recovery_body", value = cops_or_dash(rule$recovery_body_template, ""))

  recovery_duration <- as.integer(cops_safe_num(rule$recovery_duration, 0))
  if (recovery_duration %in% c(0, 30, 60, 120, 180, 300, 600, 900)) {
    updateSelectInput(session, "rule_recovery_duration", selected = as.character(recovery_duration))
  } else {
    updateSelectInput(session, "rule_recovery_duration", selected = "custom")
    updateNumericInput(session, "rule_recovery_duration_custom", value = recovery_duration)
  }

  repeat_interval <- as.integer(cops_safe_num(rule$repeat_interval, 0))
  if (repeat_interval %in% c(300, 900, 1800, 3600)) {
    updateSelectInput(session, "rule_repeat_interval", selected = as.character(repeat_interval))
  } else if (repeat_interval > 0L) {
    updateSelectInput(session, "rule_repeat_interval", selected = "custom")
    updateNumericInput(session, "rule_repeat_interval_custom", value = repeat_interval)
  }
  escalation <- as.integer(cops_safe_num(rule$escalation_after_seconds, 0))
  if (escalation %in% c(300, 900, 1800, 3600)) {
    updateSelectInput(session, "rule_escalation_after", selected = as.character(escalation))
  }
  updateSelectInput(session, "rule_escalation_group",
    selected = cops_or_dash(rule$escalation_recipient_group, "administrators"))

  cd <- as.integer(cops_safe_num(rule$cooldown_seconds, 0))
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
  recovery_duration <- if (identical(input$rule_recovery_duration, "custom")) {
    as.character(input$rule_recovery_duration_custom)
  } else input$rule_recovery_duration
  mode <- cops_or_dash(input$rule_notification_mode, "trigger_recovery")
  repeat_interval <- if (identical(mode, "repeat")) {
    if (identical(input$rule_repeat_interval, "custom")) {
      as.character(input$rule_repeat_interval_custom)
    } else input$rule_repeat_interval
  } else "0"
  escalation_after <- if (identical(mode, "escalate")) input$rule_escalation_after else "0"
  condition_type <- cops_or_dash(input$rule_condition_type, "metric_threshold")
  notify_on_recovery <- !identical(mode, "trigger_once")

  rule <- list(
    rule_id = cops_or_dash(input$rule_id_edit, ""),
    name = "",
    description = "",
    enabled = input$rule_enabled,
    schema_version = 2L,
    condition_type = condition_type,
    metric = if (identical(condition_type, "service_availability")) "service_status" else input$rule_metric,
    service_name = if (identical(condition_type, "service_availability")) input$rule_service_name else "",
    service_expected_state = cops_or_dash(input$rule_service_expected, "RUNNING"),
    service_expectation = cops_or_dash(input$rule_service_expectation, "selected_scope"),
    operator = if (identical(condition_type, "service_availability")) "not_running" else input$rule_operator,
    threshold = if (identical(condition_type, "service_availability")) "RUNNING"
      else cops_or_dash(as.character(input$rule_threshold), ""),
    threshold2 = cops_or_dash(as.character(input$rule_threshold2), ""),
    duration = duration,
    batch_window_seconds = batch_window,
    aggregation_mode = if (as.integer(batch_window) == 0L) "immediate" else "window",
    group_by = input$rule_group_by,
    missing_data_policy = input$rule_missing_policy,
    scope_type = input$rule_scope_type,
    scope_value = cops_rule_scope_value_join(input$rule_scope_value),
    severity = input$rule_severity,
    recipient_group = input$rule_recipient_group,
    # Rule mail uses the fixed, tested scope-table renderer. These columns stay
    # populated for backward-compatible imports and database constraints.
    subject_template = "[COPS][{{severity}}] {{rule_name}}",
    body_template = "COPS infrastructure incident activity table",
    recovery_enabled = identical(condition_type, "metric_threshold") && isTRUE(input$rule_recovery_enabled),
    recovery_operator = input$rule_recovery_operator,
    recovery_threshold = cops_or_dash(as.character(input$rule_recovery_threshold), ""),
    recovery_subject_template = "[COPS][RECOVERED] {{rule_name}}",
    recovery_body_template = "Recovery is included according to the notification policy.",
    recovery_duration = recovery_duration,
    notification_mode = mode,
    notify_on_trigger = TRUE,
    notify_on_recovery = notify_on_recovery,
    repeat_interval = repeat_interval,
    escalation_after_seconds = escalation_after,
    escalation_recipient_group = if (identical(mode, "escalate")) input$rule_escalation_group else "",
    cooldown_seconds = cooldown
  )
  rule$name <- cops_rule_suggested_name(rule)
  rule$description <- cops_rule_suggested_description(rule)
  rule
}

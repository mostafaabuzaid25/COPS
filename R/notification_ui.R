# R/notification_ui.R — fast, lazy Config > Notifications UI

cops_notify_ui_time <- function(value) {
  if (inherits(value, "POSIXt")) {
    parsed <- as.POSIXct(value)
  } else {
    value <- cops_or_dash(value, "")
    if (!nzchar(value)) return("—")
    parsed <- cops_notify_parse_time(value)
  }
  if (is.na(parsed)) return(if (inherits(value, "POSIXt")) "—" else value)
  display_tz <- Sys.timezone()
  if (is.na(display_tz) || !nzchar(display_tz)) display_tz <- "UTC"
  result <- format(parsed, "%b %d, %Y %I:%M %p %Z", tz = display_tz)
  sub(" 0([0-9]):", " \\1:", result, perl = TRUE)
}

cops_notify_empty_counts <- function() {
  list(pending = 0L, retrying = 0L, sending = 0L, failed = 0L,
       suppressed = 0L, sent = 0L, scope_pending = 0L,
       rules = 0L, enabled_rules = 0L, unhealthy_rules = 0L)
}

# One short-lived read connection per visible panel. Schema initialization is
# intentionally absent here; opening a configuration page must never run a
# migration or block the main UI.
cops_notify_ui_snapshot <- function(include_recent = FALSE, status = "ALL",
                                    limit = 25L) {
  con <- cops_notify_db(read_only = TRUE)
  on.exit(DBI::dbDisconnect(con), add = TRUE)

  grouped <- DBI::dbGetQuery(con,
    "SELECT status, count(*) AS n FROM outbox GROUP BY status")
  counts <- cops_notify_empty_counts()
  status_key <- c(PENDING = "pending", RETRY = "retrying", SENDING = "sending",
                  FAILED = "failed", SUPPRESSED = "suppressed", SENT = "sent")
  if (nrow(grouped) > 0) {
    for (i in seq_len(nrow(grouped))) {
      key <- unname(status_key[toupper(grouped$status[i])])
      if (length(key) == 1L && !is.na(key)) counts[[key]] <- as.integer(grouped$n[i])
    }
  }
  counts$scope_pending <- as.integer(DBI::dbGetQuery(con,
    "SELECT count(*) AS n FROM notification_rule_transitions WHERE status = 'PENDING'")$n[1])
  rule_counts <- DBI::dbGetQuery(con,
    "SELECT count(*) AS rules,
            coalesce(sum(CASE WHEN enabled = 1 THEN 1 ELSE 0 END),0) AS enabled_rules,
            coalesce(sum(CASE WHEN enabled = 1 AND evaluation_status IN ('ERROR','INVALID') THEN 1 ELSE 0 END),0) AS unhealthy_rules
       FROM notification_rules WHERE deleted_at IS NULL")
  if (nrow(rule_counts) > 0) {
    counts$rules <- as.integer(rule_counts$rules[1])
    counts$enabled_rules <- as.integer(rule_counts$enabled_rules[1])
    counts$unhealthy_rules <- as.integer(rule_counts$unhealthy_rules[1])
  }

  recent <- data.frame()
  if (isTRUE(include_recent)) {
    limit <- suppressWarnings(as.integer(limit %||% 25L))
    if (length(limit) != 1L || is.na(limit)) limit <- 25L
    limit <- max(5L, min(100L, limit))
    status <- toupper(cops_or_dash(status, "ALL"))
    if (!status %in% c("ALL", names(status_key))) stop("Unknown delivery status.")
    where <- if (status == "ALL") "" else "WHERE status = ?"
    query <- paste0(
      "SELECT message_id, created_at, recipient, subject, status, transport,
              attempt_count, next_attempt_at, sent_at, error_summary
         FROM outbox ", where, " ORDER BY created_at DESC, message_id DESC LIMIT ", limit)
    recent <- if (nzchar(where)) {
      DBI::dbGetQuery(con, query, params = list(toupper(status)))
    } else DBI::dbGetQuery(con, query)
  }
  list(counts = counts, recent = recent, checked_at = Sys.time())
}

cops_notify_config_status_ui <- function() {
  status <- if (exists("COPS_NOTIFICATION_CONFIG_STATUS", inherits = TRUE)) {
    COPS_NOTIFICATION_CONFIG_STATUS
  } else list(ok = TRUE)
  if (isTRUE(status$ok)) return(NULL)
  div(class = "cops-banner cops-banner-warn", role = "status",
    icon("exclamation-triangle"),
    strong(" Notification configuration is invalid. "),
    cops_or_dash(status$error, "Check the saved configuration before sending."))
}

cops_notify_overview_panel <- function(snapshot, mail, worker, db_error = "",
                                       can_test = FALSE, can_manage = FALSE) {
  counts <- snapshot$counts
  db_ok <- !nzchar(db_error)
  count_value <- function(value) if (db_ok) value else NA_integer_
  count_note <- function(value) if (db_ok) value else "Database unavailable"
  queued <- counts$pending + counts$retrying + counts$sending
  worker_ok <- isTRUE(worker$healthy)
  mail_ok <- isTRUE(mail$ready) && isTRUE(mail$send_capable)
  enabled <- cops_notify_enabled()
  test_recipient <- cops_notify_test_recipient()

  tagList(
    div(class = "cops-notify-heading",
      div(
        h4("Notification health"),
        p(class = "cops-muted",
          "Follow incidents from rule evaluation through routing and submission to the mail server.")),
      cops_ds_pill(if (enabled) "Notifications enabled" else "Notifications paused",
                   if (enabled) "info" else "warn")
    ),
    cops_notify_config_status_ui(),
    if (!enabled) div(class = "cops-banner cops-banner-warn", role = "status",
      icon("pause-circle"), " Notifications are paused. Review Settings & Routing to resume them."),
    if (!db_ok) div(class = "cops-banner cops-banner-warn", role = "status",
      icon("exclamation-triangle"), paste("Notification database:", db_error)),
    if (!worker_ok && enabled) div(class = "cops-banner cops-banner-warn", role = "status",
      icon("exclamation-triangle"),
      "The scheduled rule worker is not healthy. Browser sessions do not evaluate rules."),
    if (db_ok && counts$unhealthy_rules > 0L) div(class = "cops-banner cops-banner-warn", role = "status",
      icon("exclamation-triangle"), paste(counts$unhealthy_rules,
        "enabled rule(s) could not evaluate. Open Rules to review the errors.")),
    cops_ds_kpi_grid(
      cops_ds_kpi("Worker", if (worker_ok) "HEALTHY" else "CHECK",
                  cops_or_dash(worker$detail, "No heartbeat"), if (worker_ok) "gap" else "bad"),
      cops_ds_kpi("Mail interface", if (mail_ok) "AVAILABLE" else "UNAVAILABLE",
                  cops_or_dash(mail$reason), if (mail_ok) "gap" else "bad"),
      cops_ds_kpi("Enabled rules", count_value(counts$enabled_rules),
                  count_note(paste0(counts$rules, " total · ", counts$unhealthy_rules, " with errors")),
                  if (!db_ok) "neutral" else if (counts$unhealthy_rules > 0) "warn" else "info"),
      cops_ds_kpi("Awaiting submission", count_value(queued),
                  count_note(paste0(counts$pending, " pending · ", counts$retrying, " retrying · ", counts$sending, " sending")),
                  if (!db_ok) "neutral" else if (queued > 0) "warn" else "gap"),
      cops_ds_kpi("Awaiting routing", count_value(counts$scope_pending),
                  count_note("Transitions waiting for routing or aggregation"),
                  if (!db_ok) "neutral" else if (counts$scope_pending > 0) "info" else "gap"),
      cops_ds_kpi("Failed submissions", count_value(counts$failed),
                  count_note("Retained history · review in Deliveries"),
                  if (!db_ok) "neutral" else if (counts$failed > 0) "bad" else "gap")
    ),
    div(class = "cops-notify-overview-grid",
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", icon("heartbeat"), " Evaluation & routing"),
        div(class = "cops-ds-card-body",
          cops_ds_dl(
            cops_ds_kv("Notifications", if (enabled) "Enabled" else "Paused"),
            cops_ds_kv("Last worker check", cops_notify_ui_time(worker$checked_at)),
            cops_ds_kv("Rules evaluated", cops_or_dash(worker$rules, "—")),
            cops_ds_kv("Accepted by mail server", count_value(counts$sent)),
            cops_ds_kv("Suppressed by policy", count_value(counts$suppressed))
          ))),
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", icon("paper-plane"), " Mail submission"),
        div(class = "cops-ds-card-body",
          cops_ds_dl(
            cops_ds_kv("Transport", "Local sendmail"),
            cops_ds_kv("Interface", cops_or_dash(mail$sendmail_path, "Unavailable")),
            cops_ds_kv("Postfix", if (isTRUE(mail$postfix_active)) "Active" else "Inactive"),
            cops_ds_kv("Test recipient", test_recipient)
          ),
          p(class = "cops-notify-help",
            "Accepted means the local mail server took responsibility for the message. Inbox delivery is not verified here.")))
    ),
    if (can_test || can_manage) div(class = "cops-notify-operation-card",
      div(class = "cops-notify-operation-copy",
        strong("Delivery controls"),
        p(class = "cops-muted", paste0("Test messages go to ", test_recipient,
          ". Processing the outbox submits all due messages to their configured recipients."))),
      div(class = "cops-ds-flex-row cops-notify-actions",
      if (can_test) actionButton("cfg_notify_test", "Send Test Email", icon = icon("envelope"),
                   class = "cops-ds-btn cops-ds-btn-primary"),
      if (can_manage) actionButton("cfg_notify_process", "Process Due Outbox", icon = icon("play"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      if (can_test) actionButton("cfg_notify_weekly", "Preview Weekly Report", icon = icon("file-alt"),
                   class = "cops-ds-btn cops-ds-btn-outline")
    )),
    p(class = "cops-notify-help", "Snapshot: ", cops_notify_ui_time(snapshot$checked_at),
      ". Use Refresh data to check for new activity.")
  )
}

cops_notify_delivery_panel <- function(recent) {
  if (nrow(recent) == 0) {
    return(div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-body cops-notify-empty", role = "status",
        icon("inbox"), strong(" No matching delivery activity."),
        p(class = "cops-muted", "Choose another result filter or refresh after the next worker run."))))
  }
  rows <- lapply(seq_len(nrow(recent)), function(i) {
    row <- recent[i, , drop = FALSE]
    status <- toupper(cops_or_dash(row$status[1], "UNKNOWN"))
    accepted_or_retry <- if (status == "SENT") row$sent_at[1] else
      if (status %in% c("PENDING", "RETRY")) row$next_attempt_at[1] else NA_character_
    state <- switch(status, SENT = list(label = "Accepted by sendmail", kind = "good"),
      PENDING = list(label = "Pending", kind = "info"),
      RETRY = list(label = "Retrying", kind = "warn"),
      SENDING = list(label = "Sending", kind = "info"),
      FAILED = list(label = "Failed", kind = "bad"),
      SUPPRESSED = list(label = "Suppressed", kind = "neutral"),
      list(label = status, kind = "unknown"))
    tags$tr(
      tags$td(cops_notify_ui_time(row$created_at[1])),
      tags$td(span(title = paste("Stored result:", status),
        cops_ds_pill(state$label, state$kind))),
      tags$td(cops_or_dash(row$subject[1], "—"),
        tags$small(class = "cops-notify-message-id", cops_or_dash(row$message_id[1], "")),
        class = "cops-notify-subject"),
      tags$td(cops_or_dash(row$recipient[1], "—")),
      tags$td(cops_or_dash(row$attempt_count[1], "0")),
      tags$td(cops_notify_ui_time(accepted_or_retry)),
      tags$td(cops_or_dash(row$error_summary[1], "—"), class = "cops-notify-error")
    )
  })
  div(class = "cops-ds-card compact",
    div(class = "cops-ds-card-header", "Delivery Audit"),
    div(class = "cops-ds-card-body",
      div(class = "table-responsive",
        tags$table(class = "table table-condensed cops-ds-table cops-notify-delivery-table",
          `aria-label` = "Notification delivery audit",
          tags$thead(tags$tr(lapply(
            c("Queued", "Result", "Subject", "Recipient", "Attempts", "Accepted / next retry", "Detail"),
            function(label) tags$th(scope = "col", label)))),
          tags$tbody(rows))),
      div(class = "cops-notify-help",
          "Accepted by sendmail confirms submission to the local mail server, not inbox delivery. Subjects and stored results are preserved for audit history."),
      div(class = "cops-notify-help cops-notify-status-legend",
          strong("Delivery states: "),
          span("QUEUED — waiting for the worker; "),
          span("SENDING — handoff in progress; "),
          span("ACCEPTED — sendmail exit 0 (stored as SENT); "),
          span("RETRY — transient failure, will retry; "),
          span("FAILED — permanently rejected; "),
          span("SUPPRESSED — policy/dry-run, intentionally not sent."))))
}

cops_notify_settings_panel <- function() {
  test_pinned <- nzchar(trimws(Sys.getenv("COPS_NOTIFY_TEST_RECIPIENT", "")))
  test_input <- textInput("cfg_notify_test_recipient", "Test recipient",
    value = cops_notify_test_recipient())
  if (test_pinned) {
    test_input$children[[2]]$attribs$readonly <- "readonly"
    test_input$children[[2]]$attribs[["aria-describedby"]] <- "cfg_notify_test_policy"
  }
  retry_minutes <- as.numeric(unlist(COPS_NOTIFICATION_CFG$delivery$retry_minutes %||% c(5, 15, 30)))
  retry_minutes <- retry_minutes[is.finite(retry_minutes) & retry_minutes >= 0]
  retry_policy <- if (length(retry_minutes)) paste0(
    "Configured retry delays: ", paste(retry_minutes, collapse = ", "), " minutes.") else
    "No retry delays are configured."
  group_items <- lapply(names(COPS_NOTIFICATION_CFG$groups), function(nm) {
    group <- COPS_NOTIFICATION_CFG$groups[[nm]]
    addresses <- trimws(as.character(unlist(group$recipients %||% list())))
    addresses <- unique(addresses[nzchar(addresses)])
    recipients <- paste(addresses, collapse = "\n")
    tags$details(class = "cops-notify-routing-group",
      tags$summary(
        span(class = "cops-notify-routing-name", gsub("_", " ", nm, fixed = TRUE)),
        cops_ds_pill(if (!isTRUE(group$enabled)) "Disabled" else
          if (!length(addresses)) "No recipients" else paste(length(addresses), "recipient(s)"),
          if (!isTRUE(group$enabled)) "neutral" else if (!length(addresses)) "warn" else "good")),
      div(class = "cops-notify-routing-body",
        checkboxInput(paste0("cfg_notify_group_", nm, "_enabled"), "Enabled",
                      value = isTRUE(group$enabled)),
        textAreaInput(paste0("cfg_notify_group_", nm, "_recipients"),
          "Recipients", value = recipients, rows = 3, resize = "vertical",
          placeholder = "one email address per line")))
  })
  feed_descriptions <- c(
    critical_alerts = "Critical incident severity policy.",
    high_alerts = "High incident severity policy.",
    warning_digest = "Warning summaries and aggregation.",
    recovery_alerts = "Recovery events after an incident clears.",
    sel_alerts = "Hardware system event log alerts.",
    slurm_alerts = "Scheduler and job events.",
    maintenance_actions = "Drain and resume actions.",
    power_actions = "Node power actions.",
    hardware_alerts = "Hardware, storage, and connectivity events.",
    security_alerts = "Security and account events.",
    collection_alerts = "Collection failures and stale observations.",
    audit_alerts = "Audited operational and security actions.",
    workload_alerts = "Login-node workload policy findings.",
    daily_digest = "Scheduled daily activity summary.",
    weekly_report = "Scheduled weekly incident report.")
  feed_pick <- function(nm, field, choices, rule) {
    value <- suppressWarnings(as.integer(rule[[field]] %||% 0L))[1]
    if (is.na(value) || !value %in% choices) value <- 0L
    selectInput(paste0("cfg_notify_rule_", nm, "_", field), NULL,
      choices = stats::setNames(choices, choices), selected = value,
      selectize = FALSE, width = "100%")
  }
  rule_items <- lapply(names(COPS_NOTIFICATION_CFG$rules), function(nm) {
    rule <- COPS_NOTIFICATION_CFG$rules[[nm]]
    description <- unname(feed_descriptions[nm])
    is_report <- nm %in% c("daily_digest", "weekly_report")
    div(class = "cops-notify-feed",
      checkboxInput(paste0("cfg_notify_rule_", nm),
        gsub("_", " ", nm, fixed = TRUE), value = isTRUE(rule$enabled)),
      if (length(description) && !is.na(description)) p(class = "cops-muted", description),
      div(class = "cops-notify-feed-interval",
        span(class = "cops-notify-feed-interval-label", "Repeat every"),
        div(class = "cops-notify-feed-interval-field",
          feed_pick(nm, "repeat_days", 0:30, rule), tags$span("dd")),
        div(class = "cops-notify-feed-interval-field",
          feed_pick(nm, "repeat_hours", 0:23, rule), tags$span("hh")),
        div(class = "cops-notify-feed-interval-field",
          feed_pick(nm, "repeat_minutes", 0:59, rule), tags$span("mm"))),
      p(class = "cops-notify-feed-interval-hint cops-muted",
        if (is_report) "0 dd / 0 hh / 0 mm keeps the built-in clock schedule."
        else "0 dd / 0 hh / 0 mm sends each event immediately."))
  })

  tagList(
    h4("Notification Settings"),
    p(class = "cops-muted",
      "Choose which events generate mail, where they go, and how many messages each recipient can receive."),
    cops_notify_config_status_ui(),
    div(class = "cops-notify-settings-grid",
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "General & Flood Protection"),
        div(class = "cops-ds-card-body",
          checkboxInput("cfg_notify_enabled", "Enable notifications", value = cops_notify_enabled()),
          test_input,
          if (test_pinned) p(id = "cfg_notify_test_policy", class = "cops-notify-help",
            "Test mail is restricted to this recipient by the deployment configuration."),
          numericInput("cfg_notify_max_per_hour", "Maximum emails per recipient / hour",
            value = COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour %||% 60,
            min = 1, max = 1000, step = 1),
          numericInput("cfg_notify_max_pending", "Maximum queued per recipient",
            value = COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient %||% 25,
            min = 1, max = 1000, step = 1),
          div(class = "cops-notify-help", retry_policy,
            " Rules control incident aggregation and repeat intervals. Changes apply after saving."))),
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Built-in Event Feeds"),
        div(class = "cops-ds-card-body cops-notify-feed-grid", rule_items))
    ),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Recipient Routing"),
      div(class = "cops-ds-card-body",
        p(class = "cops-muted", "Built-in feeds use their event routing. Choose a recipient group inside each custom rule."),
        div(class = "cops-notify-routing-grid", group_items))),
    div(class = "cops-notify-savebar",
      actionButton("cfg_notify_save", "Save Notification Settings", icon = icon("save"),
                   class = "cops-ds-btn cops-ds-btn-primary"),
      span(class = "cops-muted", "Invalid addresses must be corrected before settings can be saved.")),
    tags$script(HTML("(function(){
      var emailRe=/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
      function validate(el,list){var values=list?(el.value||'').split('\\n'):[el.value||''];var bad=(!list&&!String(el.value||'').trim())||values.some(function(v){v=v.trim();return v&&!emailRe.test(v);});el.classList.toggle('cops-is-invalid',bad);el.setAttribute('aria-invalid',String(bad));el.title=bad?'Enter a valid email address':'';}
      document.querySelectorAll(\"textarea[id^='cfg_notify_group_'][id$='_recipients']\").forEach(function(el){validate(el,true);});
      var one=document.getElementById('cfg_notify_test_recipient');if(one)validate(one,false);
      if(!window.copsNotifyValidationBound){
        document.addEventListener('input',function(e){var id=(e.target&&e.target.id)||'';if(id==='cfg_notify_test_recipient')validate(e.target,false);else if(id.indexOf('cfg_notify_group_')===0&&id.slice(-11)==='_recipients')validate(e.target,true);},true);
        window.copsNotifyValidationBound=true;
      }
    })();"))
  )
}

# Static shell only: no database connection, service probe, metric scan, or
# configuration form construction occurs while Config itself is opening.
cops_notify_config_ui <- function() {
  cops_config_workspace(
    "Email Notifications",
    "Operate stateful metric and service incidents, delivery audit, routing, and flood protection from one workspace.",
    icon_name = "envelope-open-text",
    eyebrow = "Notification operations",
    badges = tagList(
      cops_config_badge("Stateful incidents", "heartbeat", "info"),
      cops_config_badge("Recipient routing", "route", "neutral"),
      cops_config_badge("Local sendmail", "paper-plane", "neutral")
    ),
    actions = tagList(
        actionButton("cfg_notify_refresh", "Refresh data", icon = icon("sync"),
                     class = "btn btn-sm btn-default")
    ),
    class = "cops-config-notifications",
    div(class = "cops-notify-shell cops-config-subtabs",
      tabsetPanel(id = "notify_section", type = "tabs", selected = "overview",
        tabPanel("Overview", value = "overview", uiOutput("notify_overview_panel")),
        tabPanel("Rules", value = "rules",
        tabsetPanel(id = "rule_section", type = "tabs", selected = "rule_catalog",
          tabPanel("Rule Catalog", value = "rule_catalog", cops_rule_list_ui()),
          tabPanel("Custom Rules", value = "custom_rules", cops_custom_rules_ui())
        )
      ),
        tabPanel("Deliveries", value = "deliveries",
          div(class = "cops-notify-filterbar",
            selectInput("notify_delivery_status", "Result",
              choices = c("All" = "ALL", "Accepted" = "SENT", "Pending" = "PENDING",
                          "Sending" = "SENDING", "Retrying" = "RETRY", "Failed" = "FAILED",
                          "Suppressed" = "SUPPRESSED"),
              selected = "ALL", width = "160px"),
            selectInput("notify_delivery_limit", "Rows",
              choices = c("10" = 10, "25" = 25, "50" = 50, "100" = 100),
              selected = 25, width = "100px"),
            actionButton("notify_delivery_refresh", "Refresh", icon = icon("sync"),
                         class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline")),
          uiOutput("notify_deliveries_panel")),
        tabPanel("Templates", value = "templates", uiOutput("notify_templates_panel")),
        tabPanel("Settings & Routing", value = "settings", uiOutput("notify_settings_panel"))
      )
    )
  )
}

cops_notify_config_server <- function(input, output, session, notify_trigger,
                                      authenticated, session_user, session_token,
                                      cached_authorized = NULL) {
  fresh_authorized <- function(capability) {
    cops_capability_allowed(authenticated, session_user, capability, session_token)
  }
  authorized <- if (is.function(cached_authorized)) cached_authorized else fresh_authorized
  guard <- function(capability) {
    cops_guard_capability(authenticated, session_user, capability, session, session_token)
  }
  output$notify_overview_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "overview"))
    notify_trigger()
    cops_load_notification_config()
    mail <- tryCatch(cops_discover_mail(), error = function(e) list(
      ready = FALSE, send_capable = FALSE, reason = conditionMessage(e),
      sendmail_path = "", postfix_active = FALSE))
    worker <- tryCatch(cops_notify_worker_status_read(), error = function(e) list(
      healthy = FALSE, status = "CHECK", detail = conditionMessage(e),
      checked_at = "", rules = 0L))
    db_error <- ""
    snapshot <- tryCatch(cops_notify_ui_snapshot(), error = function(e) {
      db_error <<- conditionMessage(e)
      list(counts = cops_notify_empty_counts(), recent = data.frame())
    })
    cops_notify_overview_panel(snapshot, mail, worker, db_error,
      can_test = isTRUE(authorized("notifications:test")),
      can_manage = isTRUE(authorized("notifications:manage")))
  })

  output$notify_deliveries_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "deliveries"))
    notify_trigger()
    input$notify_delivery_refresh
    status <- cops_or_dash(input$notify_delivery_status, "ALL")
    limit <- as.integer(input$notify_delivery_limit %||% 25L)
    recent <- tryCatch(cops_notify_ui_snapshot(TRUE, status, limit)$recent,
      error = function(e) structure(data.frame(), error = conditionMessage(e)))
    error <- attr(recent, "error")
    if (!is.null(error)) return(div(class = "cops-banner cops-banner-warn", error))
    cops_notify_delivery_panel(recent)
  })

  output$notify_settings_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "settings"))
    notify_trigger()
    if (!isTRUE(authorized("notifications:manage"))) return(
      div(class = "cops-notify-empty", role = "status",
        icon("lock"), strong(" Settings require notification management access."),
        p(class = "cops-muted", "You can review notification health and delivery history in the other sections.")))
    cops_load_notification_config()
    cops_notify_settings_panel()
  })

  output$notify_templates_panel <- renderUI({
    req(authorized("notifications:view"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "templates"))
    if (!isTRUE(authorized("notifications:manage"))) return(
      div(class = "cops-notify-empty", role = "status",
        icon("lock"), strong(" Template preview requires notification management access."),
        p(class = "cops-muted", "Ask an administrator for notifications:manage.")))
    names <- sort(names(COPS_NOTIFICATION_TEMPLATES))
    selected <- cops_or_dash(input$notify_template_select, names[1])
    if (!(selected %in% names)) selected <- names[1]
    samples <- cops_notify_template_samples()
    data <- samples[[selected]] %||% list()
    rendered <- tryCatch(cops_notification_render(selected, data, html = TRUE),
      error = function(e) NULL)
    html <- cops_or_dash(rendered$html, "")
    if (!nzchar(html)) html <- paste0("<pre>", cops_escape_html(
      cops_or_dash(rendered$text, "(template has no HTML body)")), "</pre>")
    dark <- identical(input$notify_template_theme, "dark")
    can_test <- isTRUE(authorized("notifications:test"))
    test_recipient <- cops_notify_test_recipient()
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Template preview"),
      div(class = "cops-ds-card-body",
        div(class = "cops-ds-form-row",
          selectInput("notify_template_select", "Template",
            choices = stats::setNames(names, names), selected = selected,
            width = "280px"),
          selectInput("notify_template_theme", "Preview background",
            choices = c("Light" = "light", "Dark" = "dark"),
            selected = if (dark) "dark" else "light", width = "160px"),
          if (can_test) cops_action_button("notify_template_test",
            paste0("Send test to ", test_recipient),
            icon = icon("paper-plane"),
            class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline")),
        div(class = "cops-muted", style = "margin-bottom:8px",
          "Rendered with realistic synthetic data — no live event fields are used."),
        div(class = "control-label", "Subject"),
        div(class = "cops-notify-template-subject", style = "margin:4px 0 10px;font-weight:600",
          cops_or_dash(rendered$subject, "(no subject)")),
        div(class = "control-label", "HTML"),
        tags$iframe(class = "cops-notify-template-frame",
          style = paste0("width:100%;height:480px;border:1px solid #cbd5e1;border-radius:6px;",
            if (dark) "background:#0f172a" else "background:#ffffff"),
          sandbox = "", srcdoc = html),
        div(class = "control-label", style = "margin-top:10px", "Plain text"),
        tags$pre(class = "cops-notify-template-text",
          style = "max-height:240px;overflow:auto;font-size:11px;white-space:pre-wrap",
          cops_or_dash(rendered$text, ""))))
  })

  notify_template_test_pending <- reactiveVal(NULL)
  observeEvent(input$notify_template_test, {
    if (!guard("notifications:test")) return()
    template <- cops_or_dash(input$notify_template_select, "")
    if (!nzchar(template)) return()
    nonce <- cops_confirm_new_nonce()
    notify_template_test_pending(list(template = template, nonce = nonce))
    cops_browser_confirm(session, title = "Send template test",
      message = paste0("Queue a test render of '", template, "' to the authorized test recipient only?"),
      confirm_label = "Send test", severity = "info",
      confirm_id = "notify_template_test_confirm",
      cancel_id = "notify_template_test_cancel",
      request_id = nonce,
      details = list(Template = template,
        Recipient = cops_notify_test_recipient()))
  })
  observeEvent(input$notify_template_test_cancel, {
    notify_template_test_pending(NULL)
    cops_confirm_dismiss(session)
  })
  observeEvent(input$notify_template_test_confirm, {
    staged <- notify_template_test_pending()
    if (is.null(staged) ||
        !cops_confirm_ok(input$notify_template_test_confirm, staged$nonce)) {
      cops_confirm_dismiss(session)
      return()
    }
    notify_template_test_pending(NULL)
    cops_confirm_dismiss(session)
    if (!guard("notifications:test")) return()
    res <- tryCatch(
      cops_notify_send_test(cops_notify_test_recipient(),
        template = staged$template),
      error = function(e) list(status = "ERROR",
        error_summary = conditionMessage(e)))
    cops_auth_audit_log("NOTIFY_TEMPLATE_TEST", actor = session_user(),
      reason = staged$template, result = cops_or_dash(res$status, "ERROR"))
    notify_trigger(isolate(notify_trigger()) + 1L)
    showNotification(paste("Template test:", cops_or_dash(res$status, "ERROR"),
      cops_or_dash(res$error_summary, "")), type = "message", duration = 6)
  })

  observeEvent(input$cfg_notify_refresh, {
    if (!guard("notifications:view")) return()
    notify_trigger(isolate(notify_trigger()) + 1L)
  }, ignoreInit = TRUE)

  outputOptions(output, "notify_overview_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_deliveries_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_settings_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_templates_panel", suspendWhenHidden = TRUE)
}

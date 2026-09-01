# R/notification_ui.R — fast, lazy Config > Notifications UI

cops_notify_ui_time <- function(value) {
  value <- cops_or_dash(value, "")
  if (!nzchar(value)) return("—")
  parsed <- cops_notify_parse_time(value)
  if (is.na(parsed)) return(value)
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
  con <- cops_notify_db()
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
    where <- if (toupper(cops_or_dash(status, "ALL")) == "ALL") "" else "WHERE status = ?"
    query <- paste0(
      "SELECT message_id, created_at, recipient, subject, status, transport,
              attempt_count, next_attempt_at, sent_at, error_summary
         FROM outbox ", where, " ORDER BY created_at DESC LIMIT ", limit)
    recent <- if (nzchar(where)) {
      DBI::dbGetQuery(con, query, params = list(toupper(status)))
    } else DBI::dbGetQuery(con, query)
  }
  list(counts = counts, recent = recent)
}

cops_notify_overview_panel <- function(snapshot, mail, worker, db_error = "") {
  counts <- snapshot$counts
  queued <- counts$pending + counts$retrying + counts$sending
  worker_ok <- isTRUE(worker$healthy)
  mail_ok <- isTRUE(mail$ready) && isTRUE(mail$send_capable)

  tagList(
    div(class = "cops-notify-heading",
      div(
        h4("Notification Operations"),
        p(class = "cops-muted",
          "Stateful incidents, configurable aggregation, local sendmail delivery, and durable flood protection."))
    ),
    if (nzchar(db_error)) div(class = "cops-banner cops-banner-warn",
      icon("exclamation-triangle"), paste("Notification database:", db_error)),
    if (!worker_ok) div(class = "cops-banner cops-banner-warn",
      icon("exclamation-triangle"),
      "The scheduled rule worker is not healthy. Browser sessions do not evaluate rules."),
    cops_ds_kpi_grid(
      cops_ds_kpi("Worker", if (worker_ok) "HEALTHY" else "CHECK",
                  cops_or_dash(worker$detail, "No heartbeat"), if (worker_ok) "gap" else "bad"),
      cops_ds_kpi("Sendmail", if (mail_ok) "READY" else "NOT READY",
                  cops_or_dash(mail$reason), if (mail_ok) "gap" else "bad"),
      cops_ds_kpi("Enabled rules", counts$enabled_rules,
                  paste0(counts$rules, " total"), if (counts$unhealthy_rules > 0) "warn" else "info"),
      cops_ds_kpi("Queued", queued, paste0(counts$retrying, " retrying"),
                  if (queued > 0) "warn" else "gap"),
      cops_ds_kpi("Policy queue", counts$scope_pending, "Transitions awaiting routing or aggregation",
                  if (counts$scope_pending > 0) "info" else "gap"),
      cops_ds_kpi("Failed", counts$failed, "Requires attention",
                  if (counts$failed > 0) "bad" else "gap")
    ),
    div(class = "cops-notify-overview-grid",
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Engine"),
        div(class = "cops-ds-card-body",
          cops_ds_dl(
            cops_ds_kv("Notifications", if (cops_notify_enabled()) "Enabled" else "Disabled"),
            cops_ds_kv("Last worker check", cops_notify_ui_time(worker$checked_at)),
            cops_ds_kv("Rules evaluated", cops_or_dash(worker$rules, "0")),
            cops_ds_kv("Accepted messages", counts$sent),
            cops_ds_kv("Suppressed", counts$suppressed)
          ))),
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Local Transport"),
        div(class = "cops-ds-card-body",
          cops_ds_dl(
            cops_ds_kv("Transport", "Local sendmail"),
            cops_ds_kv("Interface", cops_or_dash(mail$sendmail_path, "Unavailable")),
            cops_ds_kv("Postfix", if (isTRUE(mail$postfix_active)) "Active" else "Inactive"),
            cops_ds_kv("Queue state", paste0(counts$pending, " pending / ", counts$retrying, " retrying")),
            cops_ds_kv("Test recipient", COPS_NOTIFICATION_CFG$test_recipient)
          )))
    ),
    div(class = "cops-ds-flex-row cops-notify-actions",
      actionButton("cfg_notify_test", "Send Test Email", icon = icon("envelope"),
                   class = "cops-ds-btn cops-ds-btn-primary"),
      actionButton("cfg_notify_process", "Process Outbox", icon = icon("play"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      actionButton("cfg_notify_weekly", "Preview Weekly Report", icon = icon("file-alt"),
                   class = "cops-ds-btn cops-ds-btn-outline")
    )
  )
}

cops_notify_delivery_panel <- function(recent) {
  if (nrow(recent) == 0) {
    return(div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-body cops-muted", "No matching delivery activity.")))
  }
  rows <- lapply(seq_len(nrow(recent)), function(i) {
    row <- recent[i, , drop = FALSE]
    accepted_or_retry <- if (identical(row$status[1], "SENT")) row$sent_at[1] else row$next_attempt_at[1]
    tags$tr(
      tags$td(cops_notify_ui_time(row$created_at[1])),
      tags$td(cops_ds_pill_state(row$status[1])),
      tags$td(cops_or_dash(row$subject[1], "—"), class = "cops-notify-subject"),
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
          tags$thead(tags$tr(lapply(
            c("Queued", "Result", "Subject", "Recipient", "Attempts", "Accepted / next retry", "Detail"),
            tags$th))),
          tags$tbody(rows))),
      div(class = "cops-muted", style = "margin-top:8px",
          "Subjects and delivery results are preserved exactly for audit history.")))
}

cops_notify_settings_panel <- function() {
  group_items <- lapply(names(COPS_NOTIFICATION_CFG$groups), function(nm) {
    group <- COPS_NOTIFICATION_CFG$groups[[nm]]
    recipients <- paste(as.character(unlist(group$recipients %||% list())), collapse = "\n")
    tags$details(class = "cops-notify-routing-group",
      tags$summary(
        span(class = "cops-notify-routing-name", gsub("_", " ", nm, fixed = TRUE)),
        span(class = "cops-muted", paste(length(unlist(group$recipients %||% list())), "recipient(s)"))),
      div(class = "cops-notify-routing-body",
        checkboxInput(paste0("cfg_notify_group_", nm, "_enabled"), "Enabled",
                      value = isTRUE(group$enabled)),
        textAreaInput(paste0("cfg_notify_group_", nm, "_recipients"),
          "Recipients", value = recipients, rows = 3, resize = "vertical",
          placeholder = "one email address per line")))
  })
  rule_items <- lapply(names(COPS_NOTIFICATION_CFG$rules), function(nm) {
    rule <- COPS_NOTIFICATION_CFG$rules[[nm]]
    checkboxInput(paste0("cfg_notify_rule_", nm),
      gsub("_", " ", nm, fixed = TRUE), value = isTRUE(rule$enabled))
  })

  tagList(
    h4("Notification Settings"),
    p(class = "cops-muted",
      "Configuration is loaded only while this section is open. Saving validates a candidate copy before changing the active system."),
    div(class = "cops-notify-settings-grid",
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "General & Flood Protection"),
        div(class = "cops-ds-card-body",
          checkboxInput("cfg_notify_enabled", "Enable notifications", value = cops_notify_enabled()),
          textInput("cfg_notify_test_recipient", "Test recipient",
                    value = COPS_NOTIFICATION_CFG$test_recipient),
          numericInput("cfg_notify_max_per_hour", "Maximum emails per recipient / hour",
            value = COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour %||% 60,
            min = 1, max = 1000, step = 1),
          numericInput("cfg_notify_max_pending", "Maximum queued per recipient",
            value = COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient %||% 25,
            min = 1, max = 1000, step = 1),
          div(class = "cops-muted",
            "One message per rule, recipient, and window. Failed submissions retry after 5, 15, then 30 minutes."))),
      div(class = "cops-ds-card compact",
        div(class = "cops-ds-card-header", "Built-in Event Feeds"),
        div(class = "cops-ds-card-body cops-notify-feed-grid", rule_items))
    ),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Recipient Routing"),
      div(class = "cops-ds-card-body cops-notify-routing-grid", group_items)),
    actionButton("cfg_notify_save", "Save Notification Settings", icon = icon("save"),
                 class = "cops-ds-btn cops-ds-btn-primary"),
    tags$style(HTML(".cops-is-invalid{border:2px solid #a94442!important}")),
    tags$script(HTML("(function(){
      var emailRe=/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
      function validate(el,list){var values=list?(el.value||'').split('\\n'):[el.value||''];var bad=values.some(function(v){v=v.trim();return v&&!emailRe.test(v);});el.classList.toggle('cops-is-invalid',bad);el.title=bad?'Invalid email address':'';}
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
      cops_config_badge("Flood protected", "water", "good"),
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
              choices = c("All" = "ALL", "Sent" = "SENT", "Pending" = "PENDING",
                          "Retrying" = "RETRY", "Failed" = "FAILED", "Suppressed" = "SUPPRESSED"),
              selected = "ALL", width = "160px"),
            selectInput("notify_delivery_limit", "Rows",
              choices = c("10" = 10, "25" = 25, "50" = 50, "100" = 100),
              selected = 25, width = "100px"),
            actionButton("notify_delivery_refresh", "Refresh", icon = icon("sync"),
                         class = "cops-ds-btn cops-ds-btn-sm cops-ds-btn-outline")),
          uiOutput("notify_deliveries_panel")),
        tabPanel("Settings & Routing", value = "settings", uiOutput("notify_settings_panel")),
        tabPanel("Metric Explorer", value = "metrics", cops_metric_explorer_ui())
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
    cops_notify_overview_panel(snapshot, mail, worker, db_error)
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
    req(authorized("notifications:manage"))
    req(identical(input$config_tabs, "Notifications"),
        identical(input$notify_section, "settings"))
    notify_trigger()
    cops_notify_settings_panel()
  })

  observeEvent(input$cfg_notify_refresh, {
    if (!guard("notifications:view")) return()
    notify_trigger(isolate(notify_trigger()) + 1L)
  }, ignoreInit = TRUE)

  outputOptions(output, "notify_overview_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_deliveries_panel", suspendWhenHidden = TRUE)
  outputOptions(output, "notify_settings_panel", suspendWhenHidden = TRUE)
}

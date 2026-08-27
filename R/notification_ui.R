# R/notification_ui.R — Config > Notifications UI

cops_notify_config_ui <- function() {
  mail <- cops_discover_mail()
  worker <- cops_notify_worker_status_read()
  db_status <- tryCatch(local({
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con))
    cops_notify_init_db(con)
    "OK"
  }), error = function(e) conditionMessage(e))

  delivery <- tryCatch(local({
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con))
    counts <- DBI::dbGetQuery(con,
      "SELECT
         coalesce(sum(CASE WHEN status = 'PENDING' THEN 1 ELSE 0 END),0) AS pending,
         coalesce(sum(CASE WHEN status = 'RETRY' THEN 1 ELSE 0 END),0) AS retrying,
         coalesce(sum(CASE WHEN status = 'SENDING' THEN 1 ELSE 0 END),0) AS sending,
         coalesce(sum(CASE WHEN status = 'FAILED' THEN 1 ELSE 0 END),0) AS failed,
         coalesce(sum(CASE WHEN status = 'SUPPRESSED' THEN 1 ELSE 0 END),0) AS suppressed,
         coalesce(sum(CASE WHEN status = 'SENT' THEN 1 ELSE 0 END),0) AS sent,
         (SELECT count(*) FROM notification_rule_transitions WHERE status = 'PENDING') AS scope_pending
       FROM outbox")
    recent <- DBI::dbGetQuery(con,
      "SELECT created_at, recipient, subject, status, transport, attempt_count,
              next_attempt_at, sent_at, error_summary
       FROM outbox ORDER BY created_at DESC LIMIT 25")
    list(counts = counts, recent = recent)
  }), error = function(e) list(
    counts = data.frame(pending = 0, retrying = 0, sending = 0, failed = 0,
                        suppressed = 0, sent = 0, scope_pending = 0),
    recent = data.frame()))
  counts <- delivery$counts[1, , drop = FALSE]

  group_items <- lapply(names(COPS_NOTIFICATION_CFG$groups), function(nm) {
    g <- COPS_NOTIFICATION_CFG$groups[[nm]]
    enabled_id <- paste0("cfg_notify_group_", nm, "_enabled")
    recipients_id <- paste0("cfg_notify_group_", nm, "_recipients")
    enabled <- isTRUE(g$enabled)
    recipients <- if (is.list(g$recipients) && length(g$recipients) > 0) {
      paste(unlist(g$recipients), collapse = "\n")
    } else if (is.character(g$recipients)) {
      paste(g$recipients, collapse = "\n")
    } else {
      ""
    }
    div(class = "cops-ds-form-row",
      checkboxInput(enabled_id, label = paste("Enable", nm), value = enabled),
      textAreaInput(recipients_id, label = paste("Recipients (", nm, ")"),
        value = recipients, rows = 3, resize = "vertical",
        placeholder = "one email per line")
    )
  })

  rule_items <- lapply(names(COPS_NOTIFICATION_CFG$rules), function(nm) {
    r <- COPS_NOTIFICATION_CFG$rules[[nm]]
    id <- paste0("cfg_notify_rule_", nm)
    div(class = "cops-ds-form-row",
      checkboxInput(id, label = gsub("_", " ", nm, fixed = TRUE),
        value = isTRUE(r$enabled))
    )
  })

  tagList(
    h4("Email Notifications"),
    p(class = "cops-muted",
      "COPS evaluates rules centrally, batches node transitions by wall-clock window, and submits email through the server's local sendmail queue."),
    cops_ds_kpi_grid(
      cops_ds_kpi("Rule worker", worker$status,
                  if (isTRUE(worker$healthy)) "Runs centrally every minute" else worker$detail,
                  if (isTRUE(worker$healthy)) "gap" else "bad"),
      cops_ds_kpi("Sendmail", if (mail$ready) "READY" else "NOT READY",
                  mail$reason, if (mail$ready) "gap" else "bad"),
      cops_ds_kpi("Queued", counts$pending + counts$retrying + counts$sending,
                  paste0(counts$retrying, " retrying"),
                  if (counts$pending + counts$retrying + counts$sending > 0) "warn" else "gap"),
      cops_ds_kpi("Scope changes", counts$scope_pending, "Waiting for batch boundary", if (counts$scope_pending > 0) "info" else "gap"),
      cops_ds_kpi("Failed", counts$failed, "Needs attention", if (counts$failed > 0) "bad" else "gap"),
      cops_ds_kpi("Suppressed", counts$suppressed, "Flood protection", "info"),
      cops_ds_kpi("Accepted", counts$sent, "Accepted by local sendmail", "gap")
    ),
    br(),
    if (!isTRUE(worker$healthy)) div(class = "cops-banner cops-banner-warn",
      icon("exclamation-triangle"),
      " Scheduled rule evaluation is not healthy. Rules do not depend on an open browser; enable the COPS notification worker timer."),
    if (!isTRUE(worker$healthy)) br(),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Local Mail Transport"),
      div(class = "cops-ds-card-body",
        cops_ds_dl(
          cops_ds_kv("Transport", "Local sendmail only"),
          cops_ds_kv("Send capable", if (mail$ready) "YES" else "NO"),
          cops_ds_kv("Reason", mail$reason),
          cops_ds_kv("Sendmail path", cops_or_dash(mail$sendmail_path)),
          cops_ds_kv("Postfix active", if (mail$postfix_active) "YES" else "NO"),
          cops_ds_kv("Postfix enabled", if (mail$postfix_enabled) "YES" else "NO"),
          cops_ds_kv("Database", db_status)
        )
      )
    ),
    br(),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Engine Status"),
      div(class = "cops-ds-card-body",
        cops_ds_dl(
          cops_ds_kv("Enabled", if (cops_notify_enabled()) "YES" else "NO"),
          cops_ds_kv("Worker last check", cops_or_dash(worker$checked_at, "Never")),
          cops_ds_kv("Worker detail", cops_or_dash(worker$detail)),
          cops_ds_kv("Rules evaluated", cops_or_dash(worker$rules, "0")),
          cops_ds_kv("Test recipient", COPS_NOTIFICATION_CFG$test_recipient)
        )
      )
    ),
    br(),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Settings"),
      div(class = "cops-ds-card-body",
        checkboxInput("cfg_notify_enabled", "Enable notifications", value = cops_notify_enabled()),
        textInput("cfg_notify_test_recipient", "Test recipient",
                  value = COPS_NOTIFICATION_CFG$test_recipient),
        h5("Flood protection and retries"),
        div(class = "cops-ds-form-row",
          numericInput("cfg_notify_max_per_hour", "Maximum emails per recipient / hour",
                       value = COPS_NOTIFICATION_CFG$delivery$max_per_recipient_per_hour %||% 60,
                       min = 1, max = 1000, step = 1, width = "260px"),
          numericInput("cfg_notify_max_pending", "Maximum queued per recipient",
                       value = COPS_NOTIFICATION_CFG$delivery$max_pending_per_recipient %||% 25,
                       min = 1, max = 1000, step = 1, width = "240px")
        ),
        div(class = "cops-muted",
            "Only windows containing a trigger or recovery send mail. Each rule and recipient gets at most one message per window. Failed sendmail submissions retry after 5, 15, then 30 minutes."),
        h5("Built-in event feeds"),
        div(class = "cops-ds-form-col", rule_items),
        h5("Recipient groups"),
        div(class = "cops-ds-form-col", group_items),
        br(),
        actionButton("cfg_notify_save", "Save Notification Settings",
                     icon = icon("save"), class = "cops-ds-btn cops-ds-btn-primary")
      )
    ),
    br(),
    div(class = "cops-ds-flex-row",
      actionButton("cfg_notify_test", "Send Test Email", icon = icon("envelope"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      actionButton("cfg_notify_process", "Process Outbox", icon = icon("play"),
                   class = "cops-ds-btn cops-ds-btn-outline"),
      actionButton("cfg_notify_weekly", "Generate Weekly Report (dry-run)",
                   icon = icon("file-alt"), class = "cops-ds-btn cops-ds-btn-outline")
    ),
    br(),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Delivery History"),
      div(class = "cops-ds-card-body",
        if (nrow(delivery$recent) == 0) div(class = "cops-muted", "No delivery activity recorded.") else
          tags$table(class = "table table-condensed cops-ds-table",
            tags$thead(tags$tr(lapply(c("Queued", "Recipient", "Subject", "Status", "Attempts", "Accepted / next retry", "Detail"), tags$th))),
            tags$tbody(lapply(seq_len(nrow(delivery$recent)), function(i) {
              row <- delivery$recent[i, , drop = FALSE]
              tags$tr(
                tags$td(cops_or_dash(row$created_at)), tags$td(cops_or_dash(row$recipient)),
                tags$td(cops_or_dash(row$subject)), tags$td(cops_ds_pill_state(row$status)),
                tags$td(cops_or_dash(row$attempt_count, "0")),
                tags$td(if (identical(row$status, "SENT")) cops_or_dash(row$sent_at) else cops_or_dash(row$next_attempt_at)),
                tags$td(cops_or_dash(row$error_summary))
              )
            }))
          )
      )
    ),
    br(),
    cops_rule_manager_ui(),

    # Client-side validation for recipient group addresses and test recipient.
    tags$style(HTML(".cops-is-invalid { border: 2px solid #a94442 !important; }")),
    tags$script(HTML("(function() {
      var emailRe = /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
      function validateList(el) {
        var lines = (el.value || '').split('\\n');
        var bad = false;
        for (var i = 0; i < lines.length; i++) {
          var line = lines[i].trim();
          if (line && !emailRe.test(line)) { bad = true; break; }
        }
        if (bad) {
          el.classList.add('cops-is-invalid');
          el.title = 'One or more lines is not a valid email address';
        } else {
          el.classList.remove('cops-is-invalid');
          el.title = '';
        }
      }
      function validateOne(el) {
        var v = (el.value || '').trim();
        if (v && !emailRe.test(v)) {
          el.classList.add('cops-is-invalid');
          el.title = 'Invalid email address';
        } else {
          el.classList.remove('cops-is-invalid');
          el.title = '';
        }
      }
      document.addEventListener('input', function(e) {
        if (!e.target) return;
        var id = e.target.id || '';
        if (id.indexOf('cfg_notify_group_') === 0 && id.indexOf('_recipients', id.length - 11) !== -1) {
          validateList(e.target);
        } else if (id === 'cfg_notify_test_recipient') {
          validateOne(e.target);
        }
      }, true);
      document.addEventListener('blur', function(e) {
        if (!e.target) return;
        var id = e.target.id || '';
        if (id.indexOf('cfg_notify_group_') === 0 && id.indexOf('_recipients', id.length - 11) !== -1) {
          validateList(e.target);
        } else if (id === 'cfg_notify_test_recipient') {
          validateOne(e.target);
        }
      }, true);
      setTimeout(function() {
        var i, t = document.querySelectorAll(\"textarea[id^='cfg_notify_group_'][id$='_recipients']\");
        for (i = 0; i < t.length; i++) validateList(t[i]);
        var r = document.getElementById('cfg_notify_test_recipient');
        if (r) validateOne(r);
      }, 0);
    })();"))
  )
}

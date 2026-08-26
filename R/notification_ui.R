# R/notification_ui.R — Config > Notifications UI

cops_notify_config_ui <- function() {
  mail <- cops_discover_mail()
  db_status <- tryCatch({
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    cops_notify_init_db(con)
    "OK"
  }, error = function(e) conditionMessage(e))

  pending <- tryCatch({
    con <- cops_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    c(
      as.integer(DBI::dbGetQuery(con, "SELECT count(*) FROM outbox WHERE status IN ('PENDING','RETRY')")[[1]]),
      as.integer(DBI::dbGetQuery(con, "SELECT count(*) FROM outbox WHERE status = 'FAILED'")[[1]]),
      as.integer(DBI::dbGetQuery(con, "SELECT count(*) FROM events WHERE status IN ('OPEN','ACKNOWLEDGED')")[[1]])
    )
  }, error = function(e) c(0,0,0))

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
    h4("Notification System"),
    div(class = "cops-ds-card compact",
      div(class = "cops-ds-card-header", "Mail Status"),
      div(class = "cops-ds-card-body",
        cops_ds_dl(
          cops_ds_kv("Transport", mail$transport),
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
          cops_ds_kv("Pending", pending[1]),
          cops_ds_kv("Failed", pending[2]),
          cops_ds_kv("Open events", pending[3]),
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
        h5("Rules"),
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

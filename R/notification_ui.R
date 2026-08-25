# R/notification_ui.R — Config > Notifications UI

ksl_notify_config_ui <- function() {
  mail <- ksl_discover_mail()
  db_status <- tryCatch({
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    ksl_notify_init_db(con)
    "OK"
  }, error = function(e) conditionMessage(e))

  pending <- tryCatch({
    con <- ksl_notify_db()
    on.exit(DBI::dbDisconnect(con), add = TRUE)
    c(
      as.integer(DBI::dbGetQuery(con, "SELECT count(*) FROM outbox WHERE status IN ('PENDING','RETRY')")[[1]]),
      as.integer(DBI::dbGetQuery(con, "SELECT count(*) FROM outbox WHERE status = 'FAILED'")[[1]]),
      as.integer(DBI::dbGetQuery(con, "SELECT count(*) FROM events WHERE status IN ('OPEN','ACKNOWLEDGED')")[[1]])
    )
  }, error = function(e) c(0,0,0))

  group_items <- lapply(names(KSL_NOTIFICATION_CFG$groups), function(nm) {
    g <- KSL_NOTIFICATION_CFG$groups[[nm]]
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
    div(class = "ksl-ds-form-row",
      checkboxInput(enabled_id, label = paste("Enable", nm), value = enabled),
      textAreaInput(recipients_id, label = paste("Recipients (", nm, ")"),
        value = recipients, rows = 3, resize = "vertical",
        placeholder = "one email per line")
    )
  })

  rule_items <- lapply(names(KSL_NOTIFICATION_CFG$rules), function(nm) {
    r <- KSL_NOTIFICATION_CFG$rules[[nm]]
    id <- paste0("cfg_notify_rule_", nm)
    div(class = "ksl-ds-form-row",
      checkboxInput(id, label = gsub("_", " ", nm, fixed = TRUE),
        value = isTRUE(r$enabled))
    )
  })

  tagList(
    h4("Notification System"),
    div(class = "ksl-ds-card compact",
      div(class = "ksl-ds-card-header", "Mail Status"),
      div(class = "ksl-ds-card-body",
        ksl_ds_dl(
          ksl_ds_kv("Transport", mail$transport),
          ksl_ds_kv("Send capable", if (mail$ready) "YES" else "NO"),
          ksl_ds_kv("Reason", mail$reason),
          ksl_ds_kv("Sendmail path", ksl_or_dash(mail$sendmail_path)),
          ksl_ds_kv("Postfix active", if (mail$postfix_active) "YES" else "NO"),
          ksl_ds_kv("Postfix enabled", if (mail$postfix_enabled) "YES" else "NO"),
          ksl_ds_kv("Database", db_status)
        )
      )
    ),
    br(),
    div(class = "ksl-ds-card compact",
      div(class = "ksl-ds-card-header", "Engine Status"),
      div(class = "ksl-ds-card-body",
        ksl_ds_dl(
          ksl_ds_kv("Enabled", if (ksl_notify_enabled()) "YES" else "NO"),
          ksl_ds_kv("Pending", pending[1]),
          ksl_ds_kv("Failed", pending[2]),
          ksl_ds_kv("Open events", pending[3]),
          ksl_ds_kv("Test recipient", KSL_NOTIFICATION_CFG$test_recipient)
        )
      )
    ),
    br(),
    div(class = "ksl-ds-card compact",
      div(class = "ksl-ds-card-header", "Settings"),
      div(class = "ksl-ds-card-body",
        checkboxInput("cfg_notify_enabled", "Enable notifications", value = ksl_notify_enabled()),
        textInput("cfg_notify_test_recipient", "Test recipient",
                  value = KSL_NOTIFICATION_CFG$test_recipient),
        h5("Rules"),
        div(class = "ksl-ds-form-col", rule_items),
        h5("Recipient groups"),
        div(class = "ksl-ds-form-col", group_items),
        br(),
        actionButton("cfg_notify_save", "Save Notification Settings",
                     icon = icon("save"), class = "ksl-ds-btn ksl-ds-btn-primary")
      )
    ),
    br(),
    div(class = "ksl-ds-flex-row",
      actionButton("cfg_notify_test", "Send Test Email", icon = icon("envelope"),
                   class = "ksl-ds-btn ksl-ds-btn-outline"),
      actionButton("cfg_notify_process", "Process Outbox", icon = icon("play"),
                   class = "ksl-ds-btn ksl-ds-btn-outline"),
      actionButton("cfg_notify_weekly", "Generate Weekly Report (dry-run)",
                   icon = icon("file-alt"), class = "ksl-ds-btn ksl-ds-btn-outline")
    ),
    br(),
    ksl_rule_manager_ui()
  )
}

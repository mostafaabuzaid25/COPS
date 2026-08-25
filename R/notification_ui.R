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
    div(class = "ksl-ds-flex-row",
      actionButton("cfg_notify_test", "Send Test Email", icon = icon("envelope"),
                   class = "ksl-ds-btn ksl-ds-btn-outline"),
      actionButton("cfg_notify_process", "Process Outbox", icon = icon("play"),
                   class = "ksl-ds-btn ksl-ds-btn-outline"),
      actionButton("cfg_notify_weekly", "Generate Weekly Report (dry-run)",
                   icon = icon("file-alt"), class = "ksl-ds-btn ksl-ds-btn-outline")
    )
  )
}

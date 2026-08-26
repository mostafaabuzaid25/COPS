# R/notification_config.R — central notification configuration
# One shared source of truth for rules, groups, thresholds and scheduling.

site <- if (exists("ksl_site")) ksl_site() else list()
admin_email <- if (!is.null(site$admin_email) && nzchar(as.character(site$admin_email[1]))) as.character(site$admin_email[1]) else "admin@example.edu"
from_name <- if (!is.null(site$from_name) && nzchar(as.character(site$from_name[1]))) as.character(site$from_name[1]) else "COPS Cluster Operations"
from_address <- if (!is.null(site$from_address) && nzchar(as.character(site$from_address[1]))) as.character(site$from_address[1]) else "cops@example.edu"

KSL_NOTIFICATION_DEFAULTS <- list(
  enabled = TRUE,
  test_recipient = admin_email,
  branding = list(
    from_name = from_name,
    from_address = from_address
  ),
  mail = list(
    discovery_enabled = TRUE,
    prefer_local_sendmail = TRUE,
    allow_configured_smtp = TRUE,
    dev_tag = "[COPS DEV]"
  ),
  rules = list(
    critical_alerts   = list(enabled = TRUE, immediate = TRUE),
    high_alerts       = list(enabled = TRUE, immediate = TRUE),
    warning_digest    = list(enabled = TRUE, immediate = FALSE),
    recovery_alerts   = list(enabled = TRUE, immediate = TRUE),
    sel_alerts        = list(enabled = TRUE, immediate = TRUE),
    slurm_alerts      = list(enabled = TRUE, immediate = TRUE),
    hardware_alerts   = list(enabled = TRUE, immediate = TRUE),
    security_alerts   = list(enabled = TRUE, immediate = TRUE),
    collection_alerts = list(enabled = TRUE, immediate = TRUE),
    daily_digest      = list(enabled = FALSE, hour = 7, minute = 0),
    weekly_report     = list(enabled = TRUE, dow = 1, hour = 8, minute = 0)
  ),
  thresholds = list(
    filesystem_warning  = 80,
    filesystem_high     = 90,
    filesystem_critical = 95,
    cpu_temp_warning    = 75,
    cpu_temp_critical   = 85,
    gpu_temp_warning    = 80,
    gpu_temp_critical   = 90,
    inlet_temp_warning  = 30,
    inlet_temp_critical = 40,
    memory_warning      = 85,
    memory_critical     = 95,
    collection_stale_min = 15
  ),
  cooldowns = list(
    open = list(seconds = 300, max_immediate = 3),
    recovery = list(seconds = 0),
    repeat_interval = list(minutes = 60)
  ),
  groups = list(
    administrators = list(enabled = TRUE, recipients = as.list(admin_email)),
    operators      = list(enabled = FALSE, recipients = list()),
    hardware       = list(enabled = FALSE, recipients = list()),
    slurm          = list(enabled = FALSE, recipients = list()),
    security       = list(enabled = TRUE,  recipients = as.list(admin_email)),
    weekly_reports = list(enabled = TRUE,  recipients = as.list(admin_email))
  ),
  delivery = list(
    max_retries = 3,
    retry_minutes = c(5, 15, 30),
    timeout_s = 30
  )
)

KSL_NOTIFICATION_CFG <- KSL_NOTIFICATION_DEFAULTS

ksl_notify_log <- function(...) {
  if (isTRUE(getOption("cops.debug.notify"))) {
    message(paste0("[COPS][notify] ", ...))
  }
}

ksl_load_notification_config <- function() {
  path <- file.path(getwd(), "config", "notifications.yml")
  defaults <- KSL_NOTIFICATION_DEFAULTS

  if (file.exists(path)) {
    tryCatch({
      y <- yaml::read_yaml(path)
      if (is.list(y) && length(y) > 0) {
        defaults <- ksl_merge_config(defaults, y)
      }
    }, error = function(e) {
      message("[COPS][notification] failed to load config/notifications.yml: ", conditionMessage(e))
    })
  }

  # Site/deployment values override config/notifications.yml defaults.
  if (exists("ksl_site")) {
    site <- ksl_site()
    if (!is.null(site$admin_email) && nzchar(as.character(site$admin_email[1]))) {
      site_cfg <- list(
        test_recipient = site$admin_email,
        branding = list(
          from_name = site$from_name,
          from_address = site$from_address
        ),
        groups = list(
          administrators = list(recipients = as.list(site$admin_email)),
          operators      = list(recipients = as.list(site$admin_email)),
          hardware       = list(recipients = as.list(site$admin_email)),
          slurm          = list(recipients = as.list(site$admin_email)),
          security       = list(recipients = as.list(site$admin_email)),
          weekly_reports = list(recipients = as.list(site$admin_email))
        )
      )
      defaults <- ksl_merge_config(defaults, site_cfg)
    }
  }

  KSL_NOTIFICATION_CFG <<- defaults
  KSL_NOTIFICATION_CFG
}

ksl_save_notification_config <- function(cfg) {
  path <- file.path(getwd(), "config", "notifications.yml")
  tryCatch({
    yaml::write_yaml(cfg, path)
    KSL_NOTIFICATION_CFG <<- cfg
    TRUE
  }, error = function(e) {
    message("[COPS][notification] failed to save config/notifications.yml: ", conditionMessage(e))
    FALSE
  })
}

ksl_merge_config <- function(base, override) {
  if (!is.list(override) || length(override) == 0) return(base)
  res <- base
  for (nm in names(override)) {
    if (nm %in% names(res) && is.list(res[[nm]]) && is.list(override[[nm]]) && !is.null(names(override[[nm]]))) {
      res[[nm]] <- ksl_merge_config(res[[nm]], override[[nm]])
    } else {
      res[[nm]] <- override[[nm]]
    }
  }
  res
}

ksl_notify_enabled <- function() {
  isTRUE(KSL_NOTIFICATION_CFG$enabled)
}

ksl_notify_rule <- function(name) {
  r <- KSL_NOTIFICATION_CFG$rules[[name]]
  if (is.null(r)) list(enabled = FALSE, immediate = FALSE) else r
}

ksl_notify_threshold <- function(name) {
  KSL_NOTIFICATION_CFG$thresholds[[name]]
}

ksl_notify_group <- function(name) {
  KSL_NOTIFICATION_CFG$groups[[name]]
}

ksl_notify_from <- function() {
  domain <- ksl_auth_cfg("institutional_domain") %||%
            if (exists("ksl_site") && !is.null(ksl_site()$institutional_domain) && nzchar(as.character(ksl_site()$institutional_domain[1]))) as.character(ksl_site()$institutional_domain[1]) else "example.edu"
  paste0(KSL_NOTIFICATION_CFG$branding$from_name, " <",
         KSL_NOTIFICATION_CFG$branding$from_address, ">")
}

ksl_notify_dev_tag <- function() {
  if (identical(Sys.getenv("KSL_ENV"), "development")) KSL_NOTIFICATION_CFG$mail$dev_tag else ""
}

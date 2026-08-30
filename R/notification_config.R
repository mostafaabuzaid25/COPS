# R/notification_config.R — central notification configuration
# One shared source of truth for rules, groups, thresholds and scheduling.

site <- if (exists("cops_site")) cops_site() else list()
admin_email <- if (!is.null(site$admin_email) && nzchar(as.character(site$admin_email[1]))) as.character(site$admin_email[1]) else "admin@example.edu"
from_name <- if (!is.null(site$from_name) && nzchar(as.character(site$from_name[1]))) as.character(site$from_name[1]) else "COPS Cluster Operations"
from_address <- if (!is.null(site$from_address) && nzchar(as.character(site$from_address[1]))) as.character(site$from_address[1]) else "cops@example.edu"

COPS_NOTIFICATION_DEFAULTS <- list(
  enabled = TRUE,
  test_recipient = admin_email,
  branding = list(
    from_name = from_name,
    from_address = from_address
  ),
  mail = list(
    sendmail_path = "/usr/sbin/sendmail",
    dev_tag = "[COPS DEV]"
  ),
  rules = list(
    critical_alerts   = list(enabled = TRUE, immediate = TRUE),
    high_alerts       = list(enabled = TRUE, immediate = TRUE),
    warning_digest    = list(enabled = TRUE, immediate = FALSE),
    recovery_alerts   = list(enabled = TRUE, immediate = TRUE),
    sel_alerts        = list(enabled = TRUE, immediate = TRUE),
    slurm_alerts      = list(enabled = TRUE, immediate = TRUE),
    maintenance_actions = list(enabled = TRUE, immediate = TRUE),
    power_actions     = list(enabled = TRUE, immediate = TRUE),
    hardware_alerts   = list(enabled = TRUE, immediate = TRUE),
    security_alerts   = list(enabled = TRUE, immediate = TRUE),
    collection_alerts = list(enabled = TRUE, immediate = TRUE),
    audit_alerts      = list(enabled = TRUE, immediate = TRUE),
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
    timeout_s = 30,
    # Hard safety rails. Test messages bypass these limits so transport
    # diagnostics remain available to administrators.
    max_per_recipient_per_hour = 60,
    max_pending_per_recipient = 25
  )
)

COPS_NOTIFICATION_CFG <- COPS_NOTIFICATION_DEFAULTS

COPS_EMAIL_REGEX <- "^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$"

COPS_NOTIFY_SUPPRESS_LOG_TIME <- list(
  rules = 0,
  test = 0,
  outbox = 0,
  snapshot = 0
)

# Keep operational routing (which contains real email addresses) outside the
# source checkout in production. The repository path remains the development
# fallback so a clean clone works without privileged filesystem access.
cops_notification_config_path <- function() {
  configured <- trimws(Sys.getenv("COPS_NOTIFICATIONS_CONFIG", ""))
  if (nzchar(configured)) configured else file.path(getwd(), "config", "notifications.yml")
}

#' Validate a single email address with a basic RFC-style regex.
cops_email_valid <- function(x) {
  if (is.null(x) || length(x) == 0) return(FALSE)
  v <- as.character(x)[1]
  v <- trimws(v)
  if (!nzchar(v)) return(FALSE)
  grepl(COPS_EMAIL_REGEX, v)
}

cops_notify_log <- function(...) {
  if (isTRUE(getOption("cops.debug.notify"))) {
    message(paste0("[COPS][notify] ", ...))
  }
}

#' Write a notification audit entry, falling back to the legacy audit log
#' when the auth audit table is not available (e.g. in the CLI).
cops_notify_audit_log <- function(event, reason = "", result = "") {
  tryCatch({
    if (exists("cops_auth_audit_log", mode = "function")) {
      cops_auth_audit_log(event, actor = "system", reason = reason,
                          result = result)
      return(invisible(TRUE))
    }
  }, error = function(e) NULL)

  tryCatch({
    if (exists("cops_audit_log", mode = "function")) {
      cops_audit_log(action = event, reason = reason, result = result,
                     actor = "system")
      return(invisible(TRUE))
    }
  }, error = function(e) NULL)

  invisible(NULL)
}

#' Rate-limited audit log for background suppression events so the audit trail
#' is not flooded when notifications are left disabled.
cops_notify_suppress_audit <- function(event, reason = "") {
  now <- as.numeric(Sys.time())
  last <- COPS_NOTIFY_SUPPRESS_LOG_TIME[[event]] %||% 0
  if (now - last < 300) return(invisible(NULL))  # 5 minute throttle
  COPS_NOTIFY_SUPPRESS_LOG_TIME[[event]] <<- now
  cops_notify_audit_log(event, reason = reason, result = "notifications_disabled")
  invisible(NULL)
}

cops_load_notification_config <- function() {
  path <- cops_notification_config_path()
  defaults <- COPS_NOTIFICATION_DEFAULTS

  if (file.exists(path)) {
    tryCatch({
      y <- yaml::read_yaml(path)
      if (is.list(y) && length(y) > 0) {
        defaults <- cops_merge_config(defaults, y)
      }
    }, error = function(e) {
      message("[COPS][notification] failed to load ", path, ": ", conditionMessage(e))
    })
  }

  # Site/deployment values are used as fallback defaults only when the config
  # file does not already provide a value.  This preserves user edits made in
  # the Notifications UI across restarts.
  if (exists("cops_site")) {
    site <- cops_site()
    if (!is.null(site$admin_email) && nzchar(as.character(site$admin_email[1]))) {
      if (is.null(defaults$test_recipient) || !nzchar(as.character(defaults$test_recipient)[1])) {
        defaults$test_recipient <- as.character(site$admin_email)[1]
      }
      for (g in c("administrators", "operators", "hardware", "slurm", "security", "weekly_reports")) {
        existing <- defaults$groups[[g]]$recipients
        if (is.null(existing) || length(existing) == 0 ||
            all(!nzchar(as.character(unlist(existing))))) {
          defaults$groups[[g]]$recipients <- as.list(site$admin_email)
        }
      }
      if (is.null(defaults$branding$from_name) || !nzchar(as.character(defaults$branding$from_name)[1])) {
        defaults$branding$from_name <- site$from_name
      }
      if (is.null(defaults$branding$from_address) || !nzchar(as.character(defaults$branding$from_address)[1])) {
        defaults$branding$from_address <- site$from_address
      }
    }
  }

  COPS_NOTIFICATION_CFG <<- defaults
  COPS_NOTIFICATION_CFG
}

cops_save_notification_config <- function(cfg) {
  # Validate and filter recipient groups.  Malformed raw addresses are rejected
  # (dropped) and the valid remainder is saved.
  for (group in names(cfg$groups)) {
    recipients <- cfg$groups[[group]]$recipients
    if (!is.null(recipients) && length(recipients) > 0) {
      recipients <- as.character(unlist(recipients))
      recipients <- trimws(recipients)
      recipients <- recipients[nzchar(recipients)]
      valid <- vapply(recipients, cops_email_valid, logical(1))
      if (any(!valid)) {
        warning("[COPS][notification] invalid address(es) in group '", group,
                "' removed: ", paste(recipients[!valid], collapse = ", "))
      }
      cfg$groups[[group]]$recipients <- as.list(recipients[valid])
    }
  }

  test <- as.character(cfg$test_recipient)[1]
  if (is.null(test) || !nzchar(test) || !cops_email_valid(test)) {
    warning("[COPS][notification] a valid test recipient is required")
    return(FALSE)
  }
  from <- cops_or_dash(cfg$branding$from_address, "")
  if (!cops_email_valid(from)) {
    warning("[COPS][notification] a valid From address is required")
    return(FALSE)
  }
  sendmail_path <- cops_or_dash(cfg$mail$sendmail_path, "/usr/sbin/sendmail")
  if (!nzchar(sendmail_path) || !grepl("^/", sendmail_path)) {
    warning("[COPS][notification] sendmail_path must be an absolute path")
    return(FALSE)
  }

  # Do not allow a global settings edit to strand an enabled custom rule with
  # nowhere to send. This is checked again by the worker at evaluation time.
  if (isTRUE(cfg$enabled) && exists("cops_rules_list", mode = "function")) {
    enabled_rules <- tryCatch({
      rules <- cops_rules_list()
      rules[rules$enabled == 1L, , drop = FALSE]
    }, error = function(e) NULL)
    if (!is.null(enabled_rules) && nrow(enabled_rules) > 0) {
      for (group_name in unique(enabled_rules$recipient_group)) {
        group <- cfg$groups[[group_name]]
        addresses <- if (is.null(group)) character() else
          trimws(as.character(unlist(group$recipients %||% list())))
        addresses <- addresses[nzchar(addresses)]
        if (is.null(group) || !isTRUE(group$enabled) || length(addresses) == 0 ||
            !all(vapply(addresses, cops_email_valid, logical(1)))) {
          warning("[COPS][notification] enabled rules require an enabled recipient group with valid addresses: ",
                  group_name)
          return(FALSE)
        }
      }
    }
  }

  path <- cops_notification_config_path()
  tryCatch({
    dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
    yaml::write_yaml(cfg, path)
    COPS_NOTIFICATION_CFG <<- cfg
    TRUE
  }, error = function(e) {
    message("[COPS][notification] failed to save ", path, ": ", conditionMessage(e))
    FALSE
  })
}

cops_merge_config <- function(base, override) {
  if (!is.list(override) || length(override) == 0) return(base)
  res <- base
  for (nm in names(override)) {
    if (nm %in% names(res) && is.list(res[[nm]]) && is.list(override[[nm]]) && !is.null(names(override[[nm]]))) {
      res[[nm]] <- cops_merge_config(res[[nm]], override[[nm]])
    } else {
      res[[nm]] <- override[[nm]]
    }
  }
  res
}

cops_notify_enabled <- function() {
  isTRUE(COPS_NOTIFICATION_CFG$enabled)
}

cops_notify_rule <- function(name) {
  r <- COPS_NOTIFICATION_CFG$rules[[name]]
  if (is.null(r)) list(enabled = FALSE, immediate = FALSE) else r
}

cops_notify_threshold <- function(name) {
  COPS_NOTIFICATION_CFG$thresholds[[name]]
}

cops_notify_group <- function(name) {
  COPS_NOTIFICATION_CFG$groups[[name]]
}

cops_notify_from <- function() {
  domain <- cops_auth_cfg("institutional_domain") %||%
            if (exists("cops_site") && !is.null(cops_site()$institutional_domain) && nzchar(as.character(cops_site()$institutional_domain[1]))) as.character(cops_site()$institutional_domain[1]) else "example.edu"
  from_name <- as.character(COPS_NOTIFICATION_CFG$branding$from_name)[1]
  from_name <- if (!is.null(from_name)) gsub("[[:cntrl:],;<>\"]", "", from_name) else ""
  from_name <- trimws(from_name)
  from_address <- cops_sanitize_recipient(as.character(COPS_NOTIFICATION_CFG$branding$from_address)[1])
  if (!nzchar(from_name) || !nzchar(from_address) || !cops_email_valid(from_address)) {
    return(paste0("COPS <cops@", domain, ">"))
  }
  paste0(from_name, " <", from_address, ">")
}

cops_notify_dev_tag <- function() {
  if (identical(Sys.getenv("COPS_ENV"), "development")) COPS_NOTIFICATION_CFG$mail$dev_tag else ""
}

#' Parse COPS ISO timestamps without silently discarding their time component.
#' Base as.POSIXct() without an explicit format interprets strings such as
#' 2026-08-27T14:51:57-0400 as midnight, breaking durations and cooldowns.
cops_notify_parse_time <- function(x, tz = "UTC") {
  if (inherits(x, "POSIXt")) return(as.POSIXct(x, tz = tz))
  if (is.null(x) || length(x) == 0 || is.na(x[1]) || !nzchar(as.character(x[1]))) {
    return(as.POSIXct(NA, tz = tz))
  }
  value <- as.character(x[1])
  formats <- c("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%OS%z",
               "%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%d %H:%M:%S")
  for (fmt in formats) {
    parsed <- suppressWarnings(as.POSIXct(value, format = fmt, tz = tz))
    if (!is.na(parsed)) return(parsed)
  }
  as.POSIXct(NA, tz = tz)
}

#' Persistent heartbeat written by the system notification worker.
cops_notify_worker_status_path <- function() {
  name <- if (identical(Sys.getenv("COPS_ENV"), "development")) {
    "notification-worker-status-dev.rds"
  } else {
    "notification-worker-status.rds"
  }
  file.path(cops_notification_db_dir(), name)
}

cops_notify_worker_status_write <- function(status, detail = "", rules = 0L,
                                            queued = 0L, sent = 0L) {
  path <- cops_notify_worker_status_path()
  if (!dir.exists(dirname(path))) dir.create(dirname(path), recursive = TRUE, mode = "0700")
  value <- list(
    status = as.character(status)[1], detail = as.character(detail)[1],
    checked_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z"),
    rules = as.integer(rules), queued = as.integer(queued), sent = as.integer(sent)
  )
  tmp <- tempfile("notification-worker-", tmpdir = dirname(path))
  saveRDS(value, tmp)
  Sys.chmod(tmp, mode = "0600")
  if (!file.rename(tmp, path)) {
    unlink(tmp)
    return(FALSE)
  }
  TRUE
}

cops_notify_worker_status_read <- function(stale_after = 180) {
  path <- cops_notify_worker_status_path()
  value <- if (file.exists(path)) tryCatch(readRDS(path), error = function(e) NULL) else NULL
  if (is.null(value)) {
    return(list(status = "NOT RUNNING", detail = "No worker heartbeat has been recorded.",
                checked_at = NA_character_, age_seconds = Inf, healthy = FALSE))
  }
  checked <- cops_notify_parse_time(value$checked_at)
  age <- if (is.na(checked)) Inf else as.numeric(difftime(Sys.time(), checked, units = "secs"))
  value$age_seconds <- age
  value$healthy <- identical(value$status, "OK") && is.finite(age) && age <= stale_after
  if (!value$healthy && is.finite(age) && age > stale_after) {
    value$status <- "STALE"
    value$detail <- paste0("Last worker run was ", round(age / 60), " minutes ago.")
  }
  value
}

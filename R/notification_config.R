# R/notification_config.R — central notification configuration
# One shared source of truth for rules, groups, thresholds and scheduling.

site <- if (exists("cops_site")) cops_site() else list()
admin_email <- if (!is.null(site$admin_email) && nzchar(as.character(site$admin_email[1]))) as.character(site$admin_email[1]) else "admin@example.edu"
from_name <- if (!is.null(site$from_name) && nzchar(as.character(site$from_name[1]))) as.character(site$from_name[1]) else "COPS Cluster Operations"
from_address <- if (!is.null(site$from_address) && nzchar(as.character(site$from_address[1]))) as.character(site$from_address[1]) else "cops@example.edu"

COPS_NOTIFICATION_DEFAULTS <- list(
  enabled = TRUE,
  test_recipient = admin_email,
  # RCCI deployment default for rendered times — a deployment default,
  # not a product assumption; deployments override via notifications.yml.
  display_timezone = "America/New_York",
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
    slurm_alerts      = list(enabled = TRUE, immediate = TRUE),
    slurm_activity    = list(enabled = TRUE, immediate = FALSE, repeat_hours = 2),
    maintenance_actions = list(enabled = TRUE, immediate = TRUE),
    power_actions     = list(enabled = TRUE, immediate = TRUE),
    hardware_alerts   = list(enabled = TRUE, immediate = TRUE),
    security_alerts   = list(enabled = TRUE, immediate = TRUE),
    collection_alerts = list(enabled = TRUE, immediate = TRUE),
    audit_alerts      = list(enabled = TRUE, immediate = TRUE),
    workload_alerts   = list(enabled = TRUE, immediate = TRUE),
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
    collection_stale_min = 15,
    reachability_min_samples = 2
  ),
  cooldowns = list(
    open = list(seconds = 300, max_immediate = 3),
    recovery = list(seconds = 0),
    repeat_interval = list(minutes = 60)
  ),
  # User warning notices (reputation/violation email). Delivery behavior
  # only — never enables automated credit deductions or sanctions.
  user_warning_email = list(
    enabled = TRUE,
    default_mode = "manual",
    cooldown_hours = 24,
    max_per_user_per_day = 2,
    require_verified_recipient = TRUE,
    deduplicate_by_incident = TRUE,
    cc_recipients = list(),
    email_fallback_domain = ""
  ),
  # Slurm state-classification policy used by R/notification_slurm.R.
  slurm = list(
    maintenance_reason_patterns = c("maint", "firmware", "upgrade",
      "reboot", "scheduled", "planned", "reservation", "hardware replacement"),
    planned_is_activity = TRUE,
    reserved_is_activity = TRUE,
    down_requires_reason = FALSE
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
COPS_NOTIFICATION_CONFIG_STATUS <- list(ok = TRUE, error = "", path = "")
# File mtime of the last loaded routing config. Producers are separate
# processes (Shiny app, API service, notify worker) — a save only updates the
# writer's memory, so checks must refresh on file change.
COPS_NOTIFICATION_CFG_MTIME <- NA_real_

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
  if (nzchar(configured)) configured else cops_config_file("notifications.yml")
}

#' Validate a single email address with a basic RFC-style regex.
cops_email_valid <- function(x) {
  if (is.null(x) || length(x) == 0) return(FALSE)
  if (length(x) != 1L || is.na(x[1])) return(FALSE)
  v <- trimws(as.character(x)[1])
  if (!nzchar(v) || grepl("[[:cntrl:]]", as.character(x))) return(FALSE)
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

# Validation is shared by file loading and UI saves. Invalid routing must never
# silently reactivate the default recipient groups or disable flood limits.
cops_validate_notification_config <- function(cfg) {
  errors <- character()
  add <- function(message) errors <<- c(errors, message)
  boolean <- function(value) is.logical(value) && length(value) == 1L && !is.na(value)
  number <- function(value, minimum, maximum = Inf, integer = FALSE) {
    is.numeric(value) && length(value) == 1L && is.finite(value) &&
      value >= minimum && value <= maximum && (!integer || value == floor(value))
  }
  if (!is.list(cfg) || is.null(names(cfg))) return("configuration must be a mapping")
  for (section in c("branding", "mail", "rules", "groups", "delivery", "thresholds", "cooldowns")) {
    if (!is.list(cfg[[section]])) add(paste(section, "must be a mapping"))
  }
  if (length(errors)) return(errors)
  if (!boolean(cfg$enabled)) add("enabled must be true or false")
  if (!cops_email_valid(cfg$test_recipient)) add("a valid test recipient is required")
  if (!cops_email_valid(cfg$branding$from_address)) add("a valid From address is required")
  from_name <- cfg$branding$from_name
  if (!is.character(from_name) || length(from_name) != 1L || is.na(from_name) ||
      !nzchar(trimws(from_name))) add("a From name is required")
  path <- cfg$mail$sendmail_path
  if (!is.character(path) || length(path) != 1L || is.na(path) ||
      !startsWith(path, "/") || grepl("[[:cntrl:]]", path)) add("sendmail_path must be an absolute path")
  for (name in names(cfg$groups)) {
    group <- cfg$groups[[name]]
    if (!is.list(group) || !boolean(group$enabled)) {
      add(paste("invalid recipient group:", name)); next
    }
    addresses <- unlist(group$recipients, use.names = FALSE)
    if (length(addresses) && !all(vapply(as.list(addresses), cops_email_valid, logical(1)))) {
      add(paste("invalid address in recipient group:", name))
    }
  }
  for (name in names(cfg$rules)) {
    rule <- cfg$rules[[name]]
    if (!is.list(rule) || !boolean(rule$enabled)) {
      add(paste("invalid built-in feed:", name)); next
    }
    if (!is.null(rule$immediate) && !boolean(rule$immediate)) add(paste(name, "immediate must be true or false"))
    for (field in c("hour", "minute", "dow", "repeat_days", "repeat_hours", "repeat_minutes")) {
      upper <- switch(field, hour = 23, minute = 59, dow = 6,
        repeat_days = 365, repeat_hours = 23, repeat_minutes = 59)
      if (!is.null(rule[[field]]) && !number(rule[[field]], 0, upper, TRUE)) {
        add(paste(name, "has invalid", field))
      }
    }
  }
  for (field in c("max_retries", "timeout_s", "max_per_recipient_per_hour", "max_pending_per_recipient")) {
    upper <- if (field == "timeout_s") 300 else if (field == "max_retries") 100 else 100000
    if (!number(cfg$delivery[[field]], 1, upper, TRUE)) add(paste("delivery", field, "must be a positive bounded integer"))
  }
  delays <- unlist(cfg$delivery$retry_minutes, use.names = FALSE)
  if (!is.numeric(delays) || !length(delays) || any(!is.finite(delays)) ||
      any(delays < 0) || any(diff(delays) < 0)) add("retry_minutes must contain nonnegative increasing delays")
  for (name in names(cfg$thresholds)) {
    if (!number(cfg$thresholds[[name]], 0)) add(paste("invalid threshold:", name))
  }
  if (!is.null(cfg$display_timezone) &&
      (!is.character(cfg$display_timezone) || length(cfg$display_timezone) != 1L ||
       is.na(cfg$display_timezone) || !nzchar(trimws(cfg$display_timezone)))) {
    add("display_timezone must be a timezone name")
  }
  if (!is.null(cfg$slurm)) {
    if (!is.list(cfg$slurm)) {
      add("slurm must be a mapping")
    } else {
      patterns <- unlist(cfg$slurm$maintenance_reason_patterns, use.names = FALSE)
      if (!is.character(patterns) || anyNA(patterns)) {
        add("slurm maintenance_reason_patterns must be a list of strings")
      }
      for (field in c("planned_is_activity", "reserved_is_activity", "down_requires_reason")) {
        if (!is.null(cfg$slurm[[field]]) && !boolean(cfg$slurm[[field]])) {
          add(paste("slurm", field, "must be true or false"))
        }
      }
    }
  }
  if (length(errors) == 0L) {
    for (prefix in c("filesystem", "cpu_temp", "gpu_temp", "inlet_temp", "memory")) {
      names <- paste(prefix, c("warning", "high", "critical"), sep = "_")
      values <- unlist(cfg$thresholds[intersect(names, names(cfg$thresholds))])
      if (any(diff(values) < 0)) add(paste(prefix, "thresholds must increase with severity"))
    }
  }
  errors
}

# A deployment override pins all synthetic delivery paths to one mailbox,
# independently of editable routing. Reject mismatches at enqueue and dispatch.
cops_notify_test_recipient <- function() {
  pinned <- trimws(Sys.getenv("COPS_NOTIFY_TEST_RECIPIENT", ""))
  value <- if (nzchar(pinned)) pinned else COPS_NOTIFICATION_CFG$test_recipient
  if (!cops_email_valid(value)) stop("A valid authorized test recipient is required")
  trimws(as.character(value))
}

cops_notify_is_test <- function(template, test_mode = FALSE) {
  isTRUE(test_mode) || identical(test_mode, 1L) || identical(test_mode, 1) ||
    (length(template) == 1L && !is.na(template) && template %in% c("test_email", "rule_test"))
}

# SEL is part of the hardware feed. Normalize before merging defaults so a
# legacy SEL-only override keeps its delivery policy. An explicitly configured
# hardware policy takes precedence when both names exist; never schedule both.
cops_notify_normalize_feeds <- function(cfg) {
  if (!is.list(cfg) || !is.list(cfg$rules)) return(cfg)
  if ("sel_alerts" %in% names(cfg$rules)) {
    if (!"hardware_alerts" %in% names(cfg$rules)) {
      cfg$rules["hardware_alerts"] <- cfg$rules["sel_alerts"]
    }
    cfg$rules$sel_alerts <- NULL
  }
  cfg
}

cops_load_notification_config <- function() {
  path <- cops_notification_config_path()
  result <- tryCatch({
    cfg <- COPS_NOTIFICATION_DEFAULTS
    if (file.exists(path)) {
      loaded <- yaml::read_yaml(path)
      if (!is.list(loaded) || is.null(names(loaded)) || !length(loaded)) stop("configuration must be a nonempty mapping")
      cfg <- cops_merge_config(cfg, cops_notify_normalize_feeds(loaded))
    } else if (nzchar(trimws(Sys.getenv("COPS_NOTIFICATIONS_CONFIG", "")))) {
      stop("configured notification routing file is missing")
    }
    problems <- cops_validate_notification_config(cfg)
    if (length(problems)) stop(paste(problems, collapse = "; "))
    # Explicitly empty groups stay empty. Deployment defaults were already
    # applied when COPS_NOTIFICATION_DEFAULTS was constructed.
    for (name in names(cfg$groups)) {
      recipients <- trimws(as.character(unlist(cfg$groups[[name]]$recipients, use.names = FALSE)))
      cfg$groups[[name]]$recipients <- as.list(recipients[!duplicated(tolower(recipients))])
    }
    list(config = cfg, error = "")
  }, error = function(error) list(config = NULL, error = conditionMessage(error)))
  if (is.null(result$config)) {
    # Retain the last readable settings for diagnosis while stopping delivery.
    COPS_NOTIFICATION_CFG$enabled <<- FALSE
    COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = FALSE, error = result$error, path = path)
    message("[COPS][notification] delivery paused: ", result$error)
  } else {
    COPS_NOTIFICATION_CFG <<- result$config
    COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = TRUE, error = "", path = path)
  }
  COPS_NOTIFICATION_CFG_MTIME <<- suppressWarnings(as.numeric(file.mtime(path)))
  COPS_NOTIFICATION_CFG
}

#' Reload routing config if the file changed since last load. A single stat()
#' per call is cheap even in per-event loops, and it is the only way sibling
# processes (API service, worker) see UI-saved changes without a restart.
cops_notify_config_refresh <- function() {
  path <- cops_notification_config_path()
  mt <- suppressWarnings(as.numeric(file.mtime(path)))
  if (!is.finite(mt)) return(invisible(FALSE))
  if (!is.finite(COPS_NOTIFICATION_CFG_MTIME) || mt != COPS_NOTIFICATION_CFG_MTIME) {
    invisible(cops_load_notification_config())
  }
  invisible(TRUE)
}

cops_save_notification_config <- function(cfg) {
  cfg <- cops_notify_normalize_feeds(cfg)
  problems <- cops_validate_notification_config(cfg)
  if (length(problems)) {
    warning("[COPS][notification] ", paste(problems, collapse = "; "))
    return(FALSE)
  }
  for (name in names(cfg$groups)) {
    addresses <- trimws(as.character(unlist(cfg$groups[[name]]$recipients, use.names = FALSE)))
    cfg$groups[[name]]$recipients <- as.list(addresses[!duplicated(tolower(addresses))])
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
    tmp <- tempfile("notifications-", tmpdir = dirname(path))
    on.exit(unlink(tmp), add = TRUE)
    yaml::write_yaml(cfg, tmp)
    if (!Sys.chmod(tmp, mode = "0600")) stop("cannot protect routing file")
    if (!file.rename(tmp, path)) stop("cannot atomically replace routing file")
    COPS_NOTIFICATION_CFG <<- cfg
    COPS_NOTIFICATION_CONFIG_STATUS <<- list(ok = TRUE, error = "", path = path)
    COPS_NOTIFICATION_CFG_MTIME <<- suppressWarnings(as.numeric(file.mtime(path)))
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
  cops_notify_config_refresh()
  isTRUE(COPS_NOTIFICATION_CFG$enabled)
}

cops_notify_rule <- function(name) {
  cops_notify_config_refresh()
  r <- COPS_NOTIFICATION_CFG$rules[[name]]
  if (is.null(r)) list(enabled = FALSE, immediate = FALSE) else r
}

#' Repetition interval for a built-in feed in seconds. `repeat_days` /
#' `repeat_hours` / `repeat_minutes` are optional per-rule fields; a total of
#' zero keeps the feed's native behavior (immediate dispatch for event feeds,
#' the built-in clock schedule for daily_digest/weekly_report). A positive
#' total turns the feed into a scheduled digest flushed by the worker.
cops_notify_rule_interval_s <- function(rule) {
  if (!is.list(rule)) return(0)
  d <- suppressWarnings(as.integer(rule$repeat_days %||% 0L))[1]
  h <- suppressWarnings(as.integer(rule$repeat_hours %||% 0L))[1]
  m <- suppressWarnings(as.integer(rule$repeat_minutes %||% 0L))[1]
  parts <- c(d, h, m)
  parts[is.na(parts)] <- 0L
  total <- parts[1] * 86400 + parts[2] * 3600 + parts[3] * 60
  if (!is.finite(total) || total < 0) 0 else total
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
  value <- sub("([+-][0-9]{2}):([0-9]{2})$", "\\1\\2", as.character(x[1]))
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
    checked_at = cops_notify_timestamp(),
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
  value$healthy <- value$status %in% c("OK", "PAUSED") && is.finite(age) && age >= 0 && age <= stale_after
  if (!value$healthy && is.finite(age) && age > stale_after) {
    value$status <- "STALE"
    value$detail <- paste0("Last worker run was ", round(age / 60), " minutes ago.")
  }
  value
}

#' Feed/template display label — the single definition shared by the
#' digest builders (notification_email.R) and the delivery/template UI
#' (notification_ui.R).  The label map lives on the email layer
#' (COPS_NOTIFY_FEED_LABELS), which UI-only contexts never load, so the
#' lookup is guarded; unmapped names fall back to a de-underscored
#' spelling.  Defined here (not in either consumer file) so both load
#' orders resolve the same implementation.
cops_notify_feed_label <- function(nm) {
  lab <- if (exists("COPS_NOTIFY_FEED_LABELS") &&
             nm %in% names(COPS_NOTIFY_FEED_LABELS)) {
    COPS_NOTIFY_FEED_LABELS[[nm]]
  } else NULL
  cops_or_dash(lab,
    if (exists("cops_humanize_id", mode = "function")) cops_humanize_id(nm)
    else gsub("_", " ", nm, fixed = TRUE))
}

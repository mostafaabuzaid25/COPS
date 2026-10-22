# R/notification_rules.R — notification rule matcher and routing

#' Map an event to its built-in feed. Pure function of the stored event
#' fields (status/event_type/category/severity) so both live dispatch and
#' the scheduled feed digests classify events identically.
cops_notify_feed_for_event <- function(ev) {
  if (is.null(ev)) return(NULL)
  recovered <- identical(ev$status, "RECOVERED") || identical(ev$event_type, "RECOVERY")
  if (recovered) return("recovery_alerts")
  if (identical(ev$status, "LOGGED") && identical(ev$category, "SLURM")) {
    return("slurm_activity")
  }
  switch(ev$category,
    "AUTH"      = "security_alerts",
    "SECURITY"  = "security_alerts",
    "SSH"       = "hardware_alerts",
    "BMC"       = "hardware_alerts",
    "AGENT"     = "hardware_alerts",
    "SEL"       = "sel_alerts",
    "THERMAL"   = "hardware_alerts",
    "CPU"       = "hardware_alerts",
    "MEMORY"    = "hardware_alerts",
    "GPU"       = "hardware_alerts",
    "POWER"     = "power_actions",
    "STORAGE"   = "hardware_alerts",
    "SLURM"     = "slurm_alerts",
    "MAINT"     = "maintenance_actions",
    "COLLECTION"= "collection_alerts",
    "AUDIT"     = "audit_alerts",
    "WORKLOAD"  = "workload_alerts",
    "RECOVERY"  = "recovery_alerts",
    "REPORT"    = NULL,
    switch(ev$severity, CRITICAL = "critical_alerts", HIGH = "high_alerts",
           WARNING = "warning_digest", "collection_alerts")
  )
}

cops_notify_rule_match <- function(ev, con = NULL) {
  if (is.null(ev)) return(NULL)
  if (!cops_notify_enabled()) return(NULL)

  recovered <- identical(ev$status, "RECOVERED") || identical(ev$event_type, "RECOVERY")
  rule_name <- cops_notify_feed_for_event(ev)
  if (is.null(rule_name)) return(NULL)

  rule <- cops_notify_rule(rule_name)
  if (!isTRUE(rule$enabled)) return(NULL)

  # Infrastructure severity controls are real gates. Explicit action feeds
  # and recoveries keep their own policy independently of alert severity.
  if (!recovered && !ev$category %in% c("AUTH", "SECURITY", "MAINT", "POWER", "AUDIT")) {
    severity_rule <- switch(ev$severity, HIGH = "high_alerts", CRITICAL = "critical_alerts", NULL)
    if (!is.null(severity_rule) && !isTRUE(cops_notify_rule(severity_rule)$enabled)) return(NULL)
  }
  # A configured repeat interval turns the feed into a scheduled digest —
  # events are still stored but never dispatched per occurrence.
  immediate <- isTRUE(rule$immediate) && cops_notify_rule_interval_s(rule) == 0

  # Suppression check. Recovery mail always bypasses it — an open event's
  # cooldown window must never swallow the "resolved" notification — and
  # a severity escalation on the same incident must reach operators too.
  close_con <- is.null(con)
  con <- if (close_con) cops_notify_db() else con
  on.exit(if (close_con) DBI::dbDisconnect(con), add = TRUE)
  if (!recovered && !isTRUE(ev$escalated)) {
    sup <- DBI::dbGetQuery(con,
      "SELECT until FROM suppression WHERE fingerprint = ?",
      params = list(ev$fingerprint))
    if (nrow(sup) > 0) {
      until <- cops_notify_parse_time(sup$until[1])
      if (is.na(until) || until > Sys.time()) return(NULL)
    }
  }

  list(
    rule = rule_name,
    immediate = immediate,
    groups = cops_notify_recipient_groups(ev, rule_name)
  )
}

cops_notify_recipient_groups <- function(ev, rule_name) {
  # Start with groups enabled in config for this rule.
  groups <- COPS_NOTIFICATION_CFG$groups
  enabled <- list()

  if (rule_name %in% c("security_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$security$enabled))      enabled <- c(enabled, groups$security$recipients)
  } else if (rule_name %in% c("slurm_alerts", "slurm_activity")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$slurm$enabled))          enabled <- c(enabled, groups$slurm$recipients)
  } else if (rule_name %in% c("maintenance_actions")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$slurm$enabled))          enabled <- c(enabled, groups$slurm$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  } else if (rule_name %in% c("power_actions")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$hardware$enabled))       enabled <- c(enabled, groups$hardware$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  } else if (rule_name %in% c("sel_alerts", "hardware_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$hardware$enabled))       enabled <- c(enabled, groups$hardware$recipients)
  } else if (rule_name %in% c("collection_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  } else if (rule_name %in% c("audit_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$security$enabled))       enabled <- c(enabled, groups$security$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  } else if (rule_name %in% c("workload_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  } else {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  }

  # Disabled/empty routing never implicitly expands to a deployment admin.
  recipients <- trimws(as.character(unlist(enabled, use.names = FALSE)))
  recipients <- recipients[vapply(as.list(recipients), cops_email_valid, logical(1))]
  recipients[!duplicated(tolower(recipients))]
}

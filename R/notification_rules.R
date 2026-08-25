# R/notification_rules.R — notification rule matcher and routing

ksl_notify_rule_match <- function(ev) {
  if (!ksl_notify_enabled()) return(NULL)

  rule_name <- switch(ev$category,
    "AUTH"      = "security_alerts",
    "SECURITY"  = "security_alerts",
    "SSH"       = "hardware_alerts",
    "BMC"       = "hardware_alerts",
    "SEL"       = "sel_alerts",
    "THERMAL"   = "hardware_alerts",
    "CPU"       = "hardware_alerts",
    "MEMORY"    = "hardware_alerts",
    "GPU"       = "hardware_alerts",
    "POWER"     = "hardware_alerts",
    "STORAGE"   = "hardware_alerts",
    "SLURM"     = "slurm_alerts",
    "COLLECTION"= "collection_alerts",
    "RECOVERY"  = "recovery_alerts",
    "REPORT"    = NULL,
    "collection_alerts"
  )

  rule <- ksl_notify_rule(rule_name)
  if (!isTRUE(rule$enabled)) return(NULL)

  # Severity-based policy.
  immediate <- isTRUE(rule$immediate) || ev$severity %in% c("HIGH","CRITICAL")

  # Suppression check.
  con <- ksl_notify_db()
  on.exit(DBI::dbDisconnect(con), add = TRUE)
  sup <- DBI::dbGetQuery(con,
    "SELECT * FROM suppression WHERE fingerprint = ? AND (until IS NULL OR until > ?)",
    params = list(ev$fingerprint, format(Sys.time(), "%Y-%m-%dT%H:%M:%S%z")))
  if (nrow(sup) > 0) return(NULL)

  list(
    rule = rule_name,
    immediate = immediate,
    groups = ksl_notify_recipient_groups(ev, rule_name)
  )
}

ksl_notify_recipient_groups <- function(ev, rule_name) {
  # Start with groups enabled in config for this rule.
  groups <- KSL_NOTIFICATION_CFG$groups
  enabled <- list()

  if (rule_name %in% c("security_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$security$enabled))      enabled <- c(enabled, groups$security$recipients)
  } else if (rule_name %in% c("slurm_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$slurm$enabled))          enabled <- c(enabled, groups$slurm$recipients)
  } else if (rule_name %in% c("sel_alerts", "hardware_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$hardware$enabled))       enabled <- c(enabled, groups$hardware$recipients)
  } else if (rule_name %in% c("collection_alerts")) {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  } else {
    if (isTRUE(groups$administrators$enabled)) enabled <- c(enabled, groups$administrators$recipients)
    if (isTRUE(groups$operators$enabled))      enabled <- c(enabled, groups$operators$recipients)
  }

  # Development always tags and only sends to configured dev groups if any.
  if (identical(Sys.getenv("KSL_ENV"), "development")) {
    if (length(enabled) == 0) enabled <- c(ksl_site()$admin_email)
  }

  unique(as.character(unlist(enabled)))
}

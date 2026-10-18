# R/notification_templates.R — safe reusable notification templates
#
# Supports variable substitution, HTML/plain text, optional values,
# and safe escaping.  Uses {{var}} tokens.

COPS_NOTIFICATION_TEMPLATES <- list(
  access_approved = list(
    subject = "COPS Access Approved",
    text = paste(
      "Hello {{username}},",
      "",
      "Your COPS access request has been approved.",
      "",
      "Open the COPS dashboard and choose \"Sign In with CWRU CAS\" — your CWRU network ID is your COPS identity. COPS never issues a separate password.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  temporary_password = list(
    subject = "COPS Temporary Password",
    text = paste(
      "Hello {{username}},",
      "",
      "A temporary COPS password was issued for your account.",
      "",
      "Temporary password: {{temporary_password}}",
      "Expires in: {{expires_minutes}} minutes",
      "",
      "To finish password setup:",
      "1. Go to the COPS login page.",
      "2. Enter your username: {{username}}",
      "3. Sign in using the temporary password above.",
      "4. Create a new password when prompted.",
      "",
      "If you did not request this, contact a COPS administrator immediately.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  password_changed = list(
    subject = "COPS Password Changed",
    text = paste(
      "Hello {{username}},",
      "",
      "Your COPS password was changed on {{timestamp}}.",
      "",
      "If you did not perform this action, contact a COPS administrator immediately — local credential recovery is root-managed via cops-authctl.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  critical_alert = list(
    subject = "[COPS][{{severity}}] {{hostname}} — {{summary}}",
    text = paste(
      "COPS Infrastructure Alert",
      "",
      "Severity: {{severity}}",
      "Status: {{status}}",
      "",
      "Host: {{hostname}}",
      "Cluster: {{cluster}}",
      "Rack: {{rack}}",
      "Component: {{component}}",
      "",
      "First detected: {{first_seen}}",
      "Last observed: {{last_seen}}",
      "",
      "Alert: {{summary}}",
      "",
      "Details: {{details}}",
      "",
      "Previous value: {{previous_value}}",
      "Current value: {{current_value}}",
      "",
      "Recommended action: {{recommendation}}",
      "",
      "Snapshot: {{snapshot_timestamp}}",
      "",
      "Event ID: {{event_id}}",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  recovery = list(
    subject = "[COPS][RECOVERED] {{hostname}} — {{summary}}",
    text = paste(
      "COPS Recovery Notification",
      "",
      "Host: {{hostname}}",
      "",
      "Component: {{component}}",
      "",
      "Original condition: {{original_summary}}",
      "",
      "First detected: {{first_seen}}",
      "Recovered: {{resolved_at}}",
      "Duration: {{duration}}",
      "",
      "Occurrences: {{occurrence_count}}",
      "",
      "Current status: Healthy",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  sel_alert = list(
    subject = "[COPS][{{severity}}][SEL] {{hostname}} — {{component}}",
    text = paste(
      "COPS SEL Event",
      "",
      "Host: {{hostname}}",
      "BMC IP: {{bmc_ip}}",
      "Severity: {{severity}}",
      "Event timestamp: {{event_timestamp}}",
      "",
      "SEL raw event: {{sel_raw}}",
      "",
      "SEL explanation: {{sel_explanation}}",
      "",
      "Affected component: {{component}}",
      "",
      "Recommended action: {{recommendation}}",
      "",
      "Event ID: {{event_id}}",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  slurm_alert = list(
    subject = "[COPS][SLURM] {{hostname}} entered {{current_value}}",
    text = paste(
      "COPS Slurm State Change",
      "",
      "Node: {{hostname}}",
      "Cluster: {{cluster}}",
      "Partitions: {{partitions}}",
      "Previous state: {{previous_value}}",
      "Current state: {{current_value}}",
      "Drain/down reason: {{details}}",
      "Timestamp: {{first_seen}}",
      "",
      "CPU allocation: {{cpu_allocated}} / {{cpu_total}}",
      "Memory allocation: {{memory_allocated}} / {{memory_total}}",
      "",
      "Recommendation: {{recommendation}}",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  workload_policy_alert = list(
    subject = "[COPS][{{severity}}] Login-node {{policy_label}} violation — {{hostname}}",
    text = paste(
      "COPS Login-Node Workload Policy Finding",
      "",
      "Severity: {{severity}}",
      "Status: {{status}}",
      "",
      "Host: {{hostname}}",
      "Policy: {{policy_label}}",
      "Policy id: {{component}}",
      "Finding: {{finding_id}}",
      "",
      "User: {{username}}",
      "Process: {{process}}",
      "Confidence: {{confidence}}",
      "",
      "Measured: {{current_value}}",
      "Threshold: {{threshold}}",
      "",
      "CPU values are ps lifetime-average percent of one core",
      "(400 = 4 cores-equivalent sustained average).",
      "",
      "Evidence collected: {{evidence_collected_at}}",
      "First detected: {{first_seen}}",
      "Last observed: {{last_seen}}",
      "",
      "Recommended action: {{recommendation}}",
      "",
      "Incident: {{cops_url}}/?workload={{finding_id}}",
      "",
      "Event ID: {{event_id}}",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  )
)

#' Realistic synthetic payloads for the admin Templates preview tab and
#' `cops_notify_send_test(template = ...)`.  Field names match the event
#' data the delivery pipeline flattens into each template.
cops_notify_template_samples <- function() {
  now <- format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  common <- list(cops_url = "https://cops.example.edu",
                 snapshot_timestamp = now, event_id = "EV-SAMPLE-001")
  list(
    access_approved = list(username = "abc123"),
    access_pending = list(username = "abc123"),
    temporary_password = list(username = "abc123",
                              temporary_password = "sample-not-real",
                              expires_minutes = "30"),
    password_changed = list(username = "abc123", timestamp = now),
    https_ca_onboarding = list(
      username = "abc123", ca_filename = "cops-root-ca.pem",
      ca_fingerprint = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99",
      ca_expires = "2035-01-01"),
    critical_alert = c(common, list(
      severity = "CRITICAL", status = "OPEN", hostname = "comp221",
      cluster = "Pioneer", rack = "KH27", component = "CPU Temperature",
      summary = "CPU temperature above threshold",
      details = "cpu_temp_max_c 82C >= 75C for 5m",
      previous_value = "74 C", current_value = "82 C",
      recommendation = "Inspect node cooling and fan status.",
      first_seen = now, last_seen = now)),
    recovery = c(common, list(
      hostname = "comp221", component = "CPU Temperature",
      original_summary = "CPU temperature above threshold",
      first_seen = now, resolved_at = now, duration = "12m",
      occurrence_count = "3")),
    sel_alert = c(common, list(
      severity = "HIGH", hostname = "comp221", bmc_ip = "10.0.0.21",
      component = "DIMM_A1", event_timestamp = now,
      sel_raw = "DIMM_A1 | Correctable ECC | Asserted",
      sel_explanation = "Correctable memory error on DIMM_A1 — monitor for recurrence.",
      recommendation = "Schedule a memory check during the next maintenance window.")),
    slurm_alert = c(common, list(
      hostname = "comp221", cluster = "Pioneer", partitions = "cpu,batch",
      previous_value = "idle", current_value = "drain",
      details = "DRAIN: hardware investigation",
      first_seen = now, cpu_allocated = "0", cpu_total = "64",
      memory_allocated = "0", memory_total = "256G",
      recommendation = "Investigate drain reason, then resume when clear.")),
    maintenance_alert = c(common, list(
      summary = "Node drained for maintenance", hostname = "comp221",
      cluster = "Pioneer", previous_value = "idle", current_value = "drain",
      details = "Planned firmware update",
      recommendation = "No action required — maintenance window active.")),
    power_alert = c(common, list(
      summary = "Power cycle issued", hostname = "comp221",
      cluster = "Pioneer", previous_value = "on", current_value = "reset",
      details = "ipmitool chassis power reset — ok",
      recommendation = "Verify the node returns to service.")),
    audit_alert = c(common, list(
      summary = "Configuration change", event_type = "RULE_UPDATED",
      source = "admin1", hostname = "(server)", cluster = "-",
      details = "Rule RULE-0012 threshold updated",
      recommendation = "Operator-initiated change")),
    daily_digest = c(common, list(
      date = format(Sys.Date(), "%Y-%m-%d"),
      nodes_total = "412", nodes_healthy = "405", nodes_down = "7",
      new_critical = "1", new_high = "3", new_warning = "14",
      open_critical = "1", open_high = "4", open_warning = "22",
      alerts_resolved = "9",
      daily_summary = "1 critical PSU fault on comp118; 3 drained nodes pending review.")),
    weekly_digest = c(common, list(
      week_start = format(Sys.Date() - 7, "%Y-%m-%d"),
      week_end = format(Sys.Date(), "%Y-%m-%d"),
      nodes_total = "412", nodes_healthy = "405", nodes_down = "7",
      alerts_opened = "31", alerts_resolved = "28",
      open_critical = "1", open_high = "4", open_warning = "22",
      weekly_summary = "Steady state; thermal incidents up 12% week over week.",
      clusters_summary = "Pioneer: 2 open · Voyager: 3 open")),
    workload_policy_alert = c(common, list(
      severity = "HIGH", status = "OPEN",
      hostname = "login01", policy_label = "CPU hog",
      component = "login_cpu", finding_id = "WF-SAMPLE-001",
      username = "uid:1042", process = "ollama serve", confidence = "high",
      current_value = "250 % / 150 %", threshold = "150 %",
      evidence_collected_at = now, first_seen = now, last_seen = now,
      recommendation = "Ask the user to move the job to Slurm, or suppress if exempt.")))
}

cops_render_template <- function(template, data) {
  if (is.character(template) && length(template) == 1) {
    tmpl <- template
  } else if (is.list(template) && !is.null(template$text)) {
    tmpl <- template$text
  } else if (is.list(template) && !is.null(template$subject)) {
    tmpl <- template$subject
  } else {
    stop("Invalid template")
  }

  missing <- ""
  text <- tmpl

  # Find all {{keys}}
  keys <- regmatches(tmpl, gregexpr("\\{\\{([A-Za-z0-9_]+)\\}\\}", tmpl))[[1]]
  keys <- gsub("\\{\\{|\\}\\}", "", unique(keys))

  for (k in keys) {
    val <- data[[k]]
    if (is.null(val) || length(val) == 0 || is.na(val)) val <- missing
    val <- as.character(val)
    text <- gsub(paste0("\\{\\{", k, "\\}\\}"), val, text, fixed = FALSE)
  }
  text
}

cops_notification_render <- function(template, data, html = FALSE) {
  if (is.character(template) && length(template) == 1) {
    tmpl <- COPS_NOTIFICATION_TEMPLATES[[template]]
  } else {
    tmpl <- template
  }
  if (is.null(tmpl)) stop("Unknown template: ", template)

  if (is.null(data$cops_url) || !nzchar(as.character(data$cops_url)[1L])) {
    host <- tryCatch(as.character(cops_site()$fnd)[1L], error = function(e) "cops.example.edu")
    data$cops_url <- paste0("https://", host)
  }
  safe_data <- data
  if (isTRUE(html)) {
    for (nm in names(safe_data)) {
      if (is.character(safe_data[[nm]])) {
        safe_data[[nm]] <- cops_escape_html(safe_data[[nm]])
      }
    }
  }

  list(
    subject = cops_escape_subject(cops_render_template(tmpl$subject, safe_data)),
    text = cops_render_template(tmpl$text, safe_data),
    html = if (isTRUE(html) && !is.null(tmpl$html)) cops_render_template(tmpl$html, safe_data) else NULL
  )
}

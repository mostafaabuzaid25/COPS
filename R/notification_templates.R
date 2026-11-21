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
    subject = "[COPS][{{severity}}][HARDWARE] {{hostname}} — {{component}}",
    text = paste(
      "COPS Hardware Alert — SEL Event",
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
  access_pending = list(
    subject = "COPS access request pending",
    text = "Hello {{username}},\n\nYour COPS access request is pending administrator approval.\n\nCOPS Cluster Operations"),
  https_ca_onboarding = list(
    subject = "COPS HTTPS root CA",
    text = "COPS management CA onboarding for {{username}}.\n\nCOPS Cluster Operations"),
  maintenance_alert = list(
    subject = "[COPS][MAINT] {{hostname}} — {{summary}}",
    text = "Maintenance action on {{hostname}}: {{summary}}\n\nCOPS Cluster Operations"),
  power_alert = list(
    subject = "[COPS][POWER] {{hostname}} — {{summary}}",
    text = "Power action on {{hostname}}: {{summary}}\n\nCOPS Cluster Operations"),
  audit_alert = list(
    subject = "[COPS][SECURITY][AUDIT] {{summary}}",
    text = "Audit event: {{summary}}\n\nCOPS Cluster Operations"),
  daily_digest = list(
    subject = "[COPS] Daily Operations Summary — {{date}}",
    text = "COPS daily operations summary for {{date}}.\n\nCOPS Cluster Operations"),
  weekly_digest = list(
    subject = "[COPS] Weekly Operations Report — {{week_start}} to {{week_end}}",
    text = "COPS weekly operations report {{week_start}} to {{week_end}}.\n\nCOPS Cluster Operations"),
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
  ),
  agent_offline = list(
    subject = "[COPS][WARNING][AGENT] {{hostname}} — agent offline",
    text = paste(
      "COPS Agent Liveness Alert",
      "",
      "Host: {{hostname}}",
      "Asset ID: {{asset_id}}",
      "Cluster: {{cluster}}",
      "Profile: {{profile}}",
      "",
      "Last heartbeat: {{agent_last_seen}}",
      "Offline threshold: {{agent_offline_sec}}s",
      "",
      "Alert: {{summary}}",
      "",
      "Details: {{details}}",
      "",
      "Recommended action: {{recommendation}}",
      "",
      "Event ID: {{event_id}}",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  agent_recovered = list(
    subject = "[COPS][RECOVERED][AGENT] {{hostname}} — agent heartbeat resumed",
    text = paste(
      "COPS Agent Liveness Recovery",
      "",
      "Host: {{hostname}}",
      "Asset ID: {{asset_id}}",
      "Cluster: {{cluster}}",
      "Profile: {{profile}}",
      "",
      "Original condition: {{original_summary}}",
      "",
      "Last heartbeat: {{agent_last_seen}}",
      "Recovered: {{resolved_at}}",
      "Duration: {{duration}}",
      "",
      "Occurrences: {{occurrence_count}}",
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
  sample_host <- tryCatch(as.character(cops_site()$fnd)[1L],
                          error = function(e) "cops.example.edu")
  if (!nzchar(sample_host)) sample_host <- "cops.example.edu"
  common <- list(cops_url = paste0("https://", sample_host),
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
      severity = "WARNING", status = "OPEN",
      hostname = "comp221", cluster = "Pioneer", partitions = "cpu,batch",
      summary = "comp221 drained IDLE+DRAIN",
      previous_value = "IDLE", current_value = "IDLE+DRAIN",
      details = "DRAIN: hardware investigation",
      first_seen = now, cpu_allocated = "0", cpu_total = "64",
      memory_allocated = "0", memory_total = "256G",
      metadata = list(condition = "drain", tone = "warning", base = "IDLE",
                      flags = "DRAIN", raw = "IDLE+DRAIN",
                      reason_set_by = "root", reason_set_at = now),
      recommendation = "Investigate drain reason, then resume when clear.")),
    maintenance_alert = c(common, list(
      summary = "Node drained for maintenance", hostname = "comp221",
      cluster = "Pioneer", previous_value = "idle", current_value = "drain",
      details = "Planned firmware update",
      recommendation = "No action required — maintenance window active.")),
    power_alert = c(common, list(
      summary = "Power cycle issued", hostname = "comp221",
      cluster = "Pioneer", previous_value = "on", current_value = "reset",
      details = "ipmipower -h bmc -D LAN_2_0 --cycle — ok",
      recommendation = "Verify the node returns to service.")),
    audit_alert = c(common, list(
      summary = "Configuration change", event_type = "RULE_UPDATED",
      source = "admin1", hostname = "(server)", cluster = "-",
      details = "Rule RULE-0012 threshold updated",
      recommendation = "Operator-initiated change")),
    daily_digest = c(common, list(
      date = format(Sys.Date(), "%Y-%m-%d"), generated_at = now,
      nodes_total = "412", nodes_healthy = "405", nodes_down = "7",
      new_critical = "1", new_high = "3", new_warning = "14",
      open_critical = "1", open_high = "4", open_warning = "22",
      alerts_resolved = "9",
      notable_events = data.frame(
        severity = c("CRITICAL", "HIGH", "WARNING"),
        node = c("comp118", "gpu07", "login01"),
        event = c("PSU fault — node entered DOWN",
                  "GPU utilisation above threshold",
                  "high load average"),
        stringsAsFactors = FALSE),
      daily_summary = "- [CRITICAL] comp118 — PSU fault — node entered DOWN\n- [HIGH] gpu07 — GPU utilisation above threshold\n- [WARNING] login01 — high load average")),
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
      username = "uid:1042", process = "ollama serve",
      workload_class = "Ollama inference server", confidence = "high",
      current_value = "250 % / 150 %", threshold = "150 %",
      evidence_collected_at = now, first_seen = now, last_seen = now,
      recommendation = "Ask the user to move the job to Slurm, or suppress if exempt.")),
    agent_offline = c(common, list(
      severity = "WARNING", status = "OPEN",
      hostname = "comp221", cluster = "Pioneer", rack = "KH27",
      asset_id = "A-0042", agent_id = "agent-comp221", profile = "compute",
      agent_last_seen = now, agent_offline_sec = "7200",
      summary = "comp221 agent is offline",
      details = "Agent heartbeat is 2h 15m old — beyond the 7200s offline threshold.",
      previous_value = "ok", current_value = "offline",
      first_seen = now, last_seen = now,
      metadata = list(condition = "agent_offline", asset_id = "A-0042",
                      agent_id = "agent-comp221", profile = "compute",
                      last_heartbeat = now, offline_threshold_sec = 7200),
      recommendation = "Check the node and the cops-agent service — registry heartbeats stopped.")),
    agent_recovered = c(common, list(
      hostname = "comp221", cluster = "Pioneer",
      asset_id = "A-0042", agent_id = "agent-comp221", profile = "compute",
      agent_last_seen = now, agent_offline_sec = "7200",
      summary = "comp221 agent heartbeat resumed",
      original_summary = "comp221 agent is offline",
      first_seen = now, resolved_at = now, duration = "2h 15m",
      occurrence_count = "1",
      details = "Condition cleared (agent_offline). Original: comp221 agent is offline",
      recommendation = "No action required.")))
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

  text <- tmpl

  # Find all {{keys}}
  keys <- regmatches(tmpl, gregexpr("\\{\\{([A-Za-z0-9_]+)\\}\\}", tmpl))[[1]]
  keys <- gsub("\\{\\{|\\}\\}", "", unique(keys))

  # Fixed-string substitution: backslashes and \1..\9 in values are data,
  # never replacement escapes.
  for (k in keys) {
    val <- data[[k]]
    if (is.null(val) || length(val) == 0 || (length(val) == 1L && is.na(val))) val <- ""
    val <- if (is.numeric(val)) format(val, scientific = FALSE, trim = TRUE) else as.character(val)
    val <- paste(val, collapse = " ")
    text <- gsub(paste0("{{", k, "}}"), val, text, fixed = TRUE)
  }
  text
}

cops_notification_render <- function(template, data, html = FALSE) {
  builder_name <- NULL
  if (is.character(template) && length(template) == 1) {
    tmpl <- COPS_NOTIFICATION_TEMPLATES[[template]]
    builder_name <- paste0("cops_email_build_", template)
  } else {
    tmpl <- template
  }
  if (is.null(tmpl) && is.null(builder_name)) stop("Unknown template: ", template)

  if (is.null(data$cops_url) || !nzchar(as.character(data$cops_url)[1L])) {
    host <- tryCatch(as.character(cops_site()$fnd)[1L], error = function(e) "cops.example.edu")
    data$cops_url <- paste0("https://", host)
  }
  # Timestamp fields render in the display zone; raw UTC stays available
  # as <key>_utc and on the stored event itself.
  data <- cops_notify_normalize_times(data)

  # Structured-message pipeline (R/notification_email.R): one design
  # system renders both bodies; the {{var}} registry entries remain the
  # subject fallback for kinds without a builder.
  if (!is.null(builder_name) && exists(builder_name, mode = "function")) {
    msg <- get(builder_name, mode = "function")(data)
    rendered <- cops_email_render(msg)
    subject <- cops_or_dash(rendered$subject, "")
    if (!nzchar(subject)) {
      subject <- cops_render_template(
        cops_or_dash(tmpl$subject, paste0("[COPS] ", template)), data)
    }
    return(list(subject = cops_escape_subject(subject),
                text = rendered$text, html = rendered$html))
  }
  if (is.null(tmpl)) stop("Unknown template: ", template)

  # Subject and text render from RAW data — the earlier escaped-first
  # ordering produced subjects like "Fan A &amp; B".  Only the HTML body
  # renders from the escaped copy.
  safe_data <- data
  if (isTRUE(html)) {
    for (nm in names(safe_data)) {
      if (is.character(safe_data[[nm]])) {
        safe_data[[nm]] <- cops_escape_html(safe_data[[nm]])
      }
    }
  }

  list(
    subject = cops_escape_subject(cops_render_template(tmpl$subject, data)),
    text = cops_render_template(tmpl$text, data),
    html = if (isTRUE(html) && !is.null(tmpl$html)) cops_render_template(tmpl$html, safe_data) else NULL
  )
}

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
  )
)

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

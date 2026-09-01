# R/notification_templates.R — safe reusable notification templates
#
# Supports variable substitution, HTML/plain text, optional values,
# and safe escaping.  Uses {{var}} tokens.

COPS_NOTIFICATION_TEMPLATES <- list(
  access_approved = list(
    subject = "COPS Access Approved — Install HTTPS Root CA",
    text = paste(
      "Hello {{username}},",
      "",
      "Your COPS access request has been approved.",
      "",
      "The attached {{ca_filename}} is the public COPS HTTPS root CA.",
      "SHA-256 fingerprint: {{ca_fingerprint}}",
      "CA expires: {{ca_expires}}",
      "",
      "Install the attached CA in your operating system's trusted root store, then open {{cops_url}}.",
      "Go to the COPS login page, click \"First-time password setup\" and enter your username to receive a temporary password.",
      "No invitation code is needed.",
      "COPS does not request or issue a browser client certificate.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  https_ca_onboarding = list(
    subject = "COPS HTTPS Root CA — Browser Trust Setup",
    text = paste(
      "Hello {{username}},",
      "",
      "The attached {{ca_filename}} is the public root CA used to verify the COPS HTTPS server.",
      "SHA-256 fingerprint: {{ca_fingerprint}}",
      "CA expires: {{ca_expires}}",
      "",
      "Install the attached CA in your operating system's trusted root store, close and reopen your browser, then open {{cops_url}}.",
      "Sign in with your Linux username and COPS password.",
      "The root CA establishes browser trust only; it does not unlock or authorize COPS access.",
      "COPS does not request or issue a browser client certificate.",
      "",
      "If you did not request this message, contact a COPS administrator.",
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
      "If you did not perform this action, request a temporary password immediately and contact a COPS administrator.",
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
    subject = "[COPS][{{severity}}][SEL] {{hostname}} — {{sel_event}}",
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
    subject = "[COPS][SLURM] {{hostname}} entered {{current_state}}",
    text = paste(
      "COPS Slurm State Change",
      "",
      "Node: {{hostname}}",
      "Cluster: {{cluster}}",
      "Previous state: {{previous_state}}",
      "Current state: {{current_state}}",
      "Drain/down reason: {{reason}}",
      "Timestamp: {{timestamp}}",
      "",
      "CPU allocation: {{cpu_allocated}} / {{cpu_total}}",
      "Memory allocation: {{memory_allocated}}",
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

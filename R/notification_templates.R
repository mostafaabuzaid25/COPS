# R/notification_templates.R — safe reusable notification templates
#
# Supports variable substitution, HTML/plain text, optional values,
# and safe escaping.  Uses {{var}} tokens.

KSL_NOTIFICATION_TEMPLATES <- list(
  access_approved = list(
    subject = "COPS Access Approved",
    text = paste(
      "Hello {{username}},",
      "",
      "Your COPS access request has been approved.",
      "",
      "A separate email with your one-time enrollment code and authenticator setup instructions has been sent.",
      "If you do not see it, check your spam or junk folder or request another code from the COPS login page after the resend cooldown expires.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  enrollment_token = list(
    subject = "COPS Authenticator Enrollment Code",
    text = paste(
      "Hello {{username}},",
      "",
      "Your COPS access has been approved and your authenticator enrollment code is ready.",
      "",
      "Enrollment code: {{enrollment_code}}",
      "Expires in: {{expires_minutes}} minutes",
      "",
      "To set up your authenticator:",
      "1. Go to the COPS login page.",
      "2. Click \"Set up authenticator\".",
      "3. Enter your username: {{username}}",
      "4. Click \"Send Code\" and enter the code above when prompted.",
      "5. Scan the QR code using your authenticator application.",
      "6. Enter the current 6-digit authenticator code to finish enrollment.",
      "",
      "If you did not request this, contact a COPS administrator immediately.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  reset_token = list(
    subject = "COPS Authenticator Reset Code",
    text = paste(
      "Hello {{username}},",
      "",
      "A request was made to reset the authenticator associated with your COPS account.",
      "",
      "Your one-time authenticator reset code is: {{reset_code}}",
      "This code expires in {{expires_minutes}} minutes.",
      "",
      "To configure a new authenticator:",
      "1. Go to the COPS login page.",
      "2. Click \"Reset authenticator\".",
      "3. Enter your username.",
      "4. Enter the reset code above.",
      "5. Scan the new QR code using your authenticator application.",
      "6. Enter the current 6-digit authenticator code to complete the reset.",
      "",
      "If you did not request this, contact a COPS administrator immediately.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  ),
  enrollment_completed = list(
    subject = "COPS Authenticator Setup Complete",
    text = paste(
      "Hello {{username}},",
      "",
      "Your COPS authenticator was successfully enrolled on {{timestamp}}.",
      "",
      "You can now sign in to COPS using your username and authenticator code.",
      "",
      "If you did not perform this action, contact a COPS administrator immediately.",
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

ksl_escape_subject <- function(x) {
  if (is.null(x)) return("")
  x <- as.character(x)
  # Strip CR/LF to prevent header injection.
  x <- gsub("[\r\n]", "", x)
  x
}

ksl_escape_html <- function(x) {
  if (is.null(x) || length(x) == 0) return("")
  x <- as.character(x)
  x <- gsub("&", "&amp;", x, fixed = TRUE)
  x <- gsub("<", "&lt;", x, fixed = TRUE)
  x <- gsub(">", "&gt;", x, fixed = TRUE)
  x <- gsub('"', "&quot;", x, fixed = TRUE)
  x
}

ksl_render_template <- function(template, data) {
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

ksl_notification_render <- function(template, data, html = FALSE) {
  if (is.character(template) && length(template) == 1) {
    tmpl <- KSL_NOTIFICATION_TEMPLATES[[template]]
  } else {
    tmpl <- template
  }
  if (is.null(tmpl)) stop("Unknown template: ", template)

  safe_data <- data
  if (isTRUE(html)) {
    for (nm in names(safe_data)) {
      if (is.character(safe_data[[nm]])) {
        safe_data[[nm]] <- ksl_escape_html(safe_data[[nm]])
      }
    }
  }

  list(
    subject = ksl_escape_subject(ksl_render_template(tmpl$subject, safe_data)),
    text = ksl_render_template(tmpl$text, safe_data),
    html = if (isTRUE(html) && !is.null(tmpl$html)) ksl_render_template(tmpl$html, safe_data) else NULL
  )
}

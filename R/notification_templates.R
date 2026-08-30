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
      "Go to the COPS login page, click \"Request access\" and enter your username to complete authenticator setup.",
      "No invitation code is needed.",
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
  device_enrollment_token = list(
    subject = "COPS Device Enrollment Code",
    text = paste(
      "Hello {{username}},",
      "",
      "A request was made to enroll a device for COPS mutual-TLS access.",
      "",
      "Device enrollment code: {{enrollment_code}}",
      "Expires in: {{expires_minutes}} minutes",
      "",
      "Return to the trusted HTTPS COPS device-enrollment page and enter this code.",
      "The code authorizes one device certificate issuance only. It does not sign you in to COPS.",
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
  cert_access = list(
    subject = "COPS HTTPS root certificate",
    text = paste(
      "Hello {{username}},",
      "",
      "COPS requires an HTTPS connection. The attached {{crt_name}} is the COPS HTTPS root certificate. Install it in Trusted Root Certification Authorities so your browser trusts {{cops_url}}.",
      "",
      "Your public key (enter this in the COPS gate):",
      "{{public_key}}",
      "",
      "What to do:",
      "1. Save and install {{crt_name}} as a Trusted Root Certification Authority.",
      "2. Open the installed certificate and go to the Details tab.",
      "3. Find the Public key field and copy the 64-character value. It should match the value above.",
      "4. Enter that value on the COPS sign-in page and click Open COPS.",
      "",
      "Windows:",
      "  - Double-click {{crt_name}} and click Install Certificate....",
      "  - Choose Local Machine, place it in Trusted Root Certification Authorities, and finish.",
      "  - Open certlm.msc, find the COPS certificate, and read the Public key on the Details tab.",
      "",
      "macOS:",
      "  - Double-click {{crt_name}} and add it to the System keychain, then set it to Always Trust.",
      "  - Open the certificate Details and read the Public key.",
      "",
      "Linux:",
      "  - sudo cp {{crt_name}} /usr/local/share/ca-certificates/cops-root-ca.crt && sudo update-ca-certificates",
      "  - openssl x509 -in {{crt_name}} -pubkey -noout | openssl dgst -sha256",
      "",
      "When this root certificate expires, the gate will lock again. A new public key will be required to unlock it.",
      "",
      "If you did not request this, ignore the attachment and contact a COPS administrator.",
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

# R/zzz_brand_email.R — brand HTML email templates
#
# This file loads per-template body fragments from www/brand/email/ and
# wraps them in the shared COPS brand wrapper.  It then attaches the
# resulting html field to COPS_NOTIFICATION_TEMPLATES so
# cops_notification_render(..., html = TRUE) returns branded HTML.

cops_email_html_wrap <- function(body_html, max_width = 680L,
                                 preheader = "COPS operational notification") {
  wrapper_path <- file.path(Sys.getenv("COPS_APP_DIR", "/opt/COPS"), "www", "brand", "email", "cops-email-wrapper.html")
  if (!file.exists(wrapper_path)) {
    warning("Brand email wrapper not found: ", wrapper_path)
    return(body_html)
  }
  wrapper <- paste(readLines(wrapper_path, warn = FALSE), collapse = "\n")
  preheader <- gsub("[\r\n]+", " ", as.character(preheader)[1])
  if (exists("cops_escape_html", mode = "function")) {
    preheader <- cops_escape_html(preheader)
  } else {
    preheader <- gsub("&", "&amp;", preheader, fixed = TRUE)
    preheader <- gsub("<", "&lt;", preheader, fixed = TRUE)
    preheader <- gsub(">", "&gt;", preheader, fixed = TRUE)
  }
  wrapper <- gsub("{{max_width}}", as.character(max(560L, as.integer(max_width)[1])), wrapper, fixed = TRUE)
  wrapper <- gsub("{{preheader}}", preheader, wrapper, fixed = TRUE)
  host <- tryCatch(as.character(cops_site()$fnd)[1L], error = function(e) "cops.example.edu")
  wrapper <- gsub("{{cops_url}}", paste0("https://", host), wrapper, fixed = TRUE)
  gsub("{{body}}", body_html, wrapper, fixed = TRUE)
}

cops_email_template_body <- function(name) {
  path <- file.path(Sys.getenv("COPS_APP_DIR", "/opt/COPS"), "www", "brand", "email", paste0(name, ".html"))
  if (!file.exists(path)) {
    warning("Brand email body not found: ", path)
    return(NULL)
  }
  paste(readLines(path, warn = FALSE), collapse = "\n")
}

# Existing templates that should receive a branded html version.
COPS_BRAND_EMAIL_TEMPLATES <- c(
  "access_approved", "access_pending", "temporary_password",
  "password_changed", "critical_alert", "recovery",
  "sel_alert", "slurm_alert", "maintenance_alert",
  "power_alert", "audit_alert", "daily_digest", "weekly_digest"
)

if (exists("COPS_NOTIFICATION_TEMPLATES")) {
  COPS_BRAND_EMAIL_PREHEADERS <- c(
    access_approved = "Your COPS access request was approved",
    access_pending = "Your COPS access request is pending review",
    temporary_password = "A temporary COPS password was issued",
    password_changed = "Your COPS password was changed",
    critical_alert = "COPS infrastructure alert",
    recovery = "A COPS incident has recovered",
    sel_alert = "COPS hardware event log alert",
    slurm_alert = "A node changed Slurm state",
    maintenance_alert = "COPS maintenance action",
    power_alert = "COPS power control action",
    audit_alert = "COPS audit event",
    daily_digest = "COPS daily digest",
    weekly_digest = "COPS weekly digest"
  )
  for (name in COPS_BRAND_EMAIL_TEMPLATES) {
    file_name <- gsub("_", "-", name)
    body <- cops_email_template_body(file_name)
    if (!is.null(body)) {
      if (is.null(COPS_NOTIFICATION_TEMPLATES[[name]])) {
        COPS_NOTIFICATION_TEMPLATES[[name]] <- list()
      }
      COPS_NOTIFICATION_TEMPLATES[[name]]$html <- cops_email_html_wrap(
        body, preheader = cops_or_dash(COPS_BRAND_EMAIL_PREHEADERS[[name]],
                                     "COPS operational notification"))
    }
  }

  # Fallback text and subjects for new digest / pending templates.
  if (is.null(COPS_NOTIFICATION_TEMPLATES[["access_pending"]]$subject)) {
    COPS_NOTIFICATION_TEMPLATES[["access_pending"]]$subject <- "COPS access request pending"
    COPS_NOTIFICATION_TEMPLATES[["access_pending"]]$text <- paste(
      "Hello {{username}},",
      "",
      "Your COPS access request has been received and is pending administrator approval.",
      "",
      "You will receive another email once your request has been reviewed.",
      "If you were not expecting this, no action is needed.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  }

  if (is.null(COPS_NOTIFICATION_TEMPLATES[["daily_digest"]]$subject)) {
    COPS_NOTIFICATION_TEMPLATES[["daily_digest"]]$subject <- "COPS Daily Digest"
    COPS_NOTIFICATION_TEMPLATES[["daily_digest"]]$text <- paste(
      "COPS Daily Digest — {{generated_at}}",
      "",
      "Total nodes: {{nodes_total}}",
      "Healthy: {{nodes_healthy}}",
      "Down / critical: {{nodes_down}}",
      "Open alerts: {{alerts_count}}",
      "",
      "Notable events: {{daily_summary}}",
      "",
      "Open {{cops_url}} for full details.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  }

  if (is.null(COPS_NOTIFICATION_TEMPLATES[["weekly_digest"]]$subject)) {
    COPS_NOTIFICATION_TEMPLATES[["weekly_digest"]]$subject <- "COPS Weekly Digest"
    COPS_NOTIFICATION_TEMPLATES[["weekly_digest"]]$text <- paste(
      "COPS Weekly Digest — {{week_start}} to {{week_end}}",
      "",
      "Total nodes: {{nodes_total}}",
      "Healthy: {{nodes_healthy}}",
      "Down / critical: {{nodes_down}}",
      "Alerts opened: {{alerts_opened}}",
      "Alerts resolved: {{alerts_resolved}}",
      "",
      "Highlights: {{weekly_summary}}",
      "Clusters: {{clusters_summary}}",
      "",
      "Open {{cops_url}} for full details.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  }

  if (is.null(COPS_NOTIFICATION_TEMPLATES[["maintenance_alert"]]$subject)) {
    COPS_NOTIFICATION_TEMPLATES[["maintenance_alert"]]$subject <- "COPS Maintenance: {{summary}}"
    COPS_NOTIFICATION_TEMPLATES[["maintenance_alert"]]$text <- paste(
      "Maintenance action: {{summary}}",
      "",
      "Hostname: {{hostname}}",
      "Cluster: {{cluster}}",
      "Previous state: {{previous_value}}",
      "Target state: {{current_value}}",
      "Reason: {{details}}",
      "",
      "Recommendation: {{recommendation}}",
      "",
      "Timestamp: {{snapshot_timestamp}}",
      "",
      "Open {{cops_url}} for full details.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  }

  if (is.null(COPS_NOTIFICATION_TEMPLATES[["power_alert"]]$subject)) {
    COPS_NOTIFICATION_TEMPLATES[["power_alert"]]$subject <- "COPS Power: {{summary}}"
    COPS_NOTIFICATION_TEMPLATES[["power_alert"]]$text <- paste(
      "Power control action: {{summary}}",
      "",
      "Hostname: {{hostname}}",
      "Cluster: {{cluster}}",
      "Previous state: {{previous_value}}",
      "Target state: {{current_value}}",
      "Output: {{details}}",
      "",
      "Recommendation: {{recommendation}}",
      "",
      "Timestamp: {{snapshot_timestamp}}",
      "",
      "Open {{cops_url}} for full details.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  }

  if (is.null(COPS_NOTIFICATION_TEMPLATES[["audit_alert"]]$subject)) {
    COPS_NOTIFICATION_TEMPLATES[["audit_alert"]]$subject <- "COPS Audit: {{summary}}"
    COPS_NOTIFICATION_TEMPLATES[["audit_alert"]]$text <- paste(
      "Audit event: {{summary}}",
      "",
      "Action: {{event_type}}",
      "Actor: {{source}}",
      "Target: {{hostname}}",
      "Cluster: {{cluster}}",
      "Result: {{details}}",
      "Reason: {{recommendation}}",
      "",
      "Timestamp: {{snapshot_timestamp}}",
      "",
      "Open {{cops_url}} for full details.",
      "",
      "COPS Cluster Operations",
      sep = "\n"
    )
  }
}
